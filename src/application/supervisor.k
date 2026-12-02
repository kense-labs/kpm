// Worker lifecycle, restart and schedule decisions, and daemon-owned state.

import std;
import os;
import dictionary;
import shared.text;
import shared.argv;
import shared.json;
import domain.catalog;
import domain.restart;
import domain.schedule;
import infrastructure.config.repository;
import infrastructure.posix.paths;
import infrastructure.posix.ffi;
import infrastructure.posix.process;
import infrastructure.logs.store;
import infrastructure.logs.websocket;

namespace kpm;

struct Worker {
    prog: i64 = -1,
    spec: Program = Program {},
    num: i64 = 0,
    name: Str = Str {},
    proc_id: i64 = -1,
    os_pid: i64 = 0,
    exit_drain_until: i64 = 0,
    launch_fd: i32 = -1,
    launch_seen: bool = false,
    launch_expires: i64 = 0,
    launch_error: i32 = 0,
    pre_task: i64 = -1,
    health_task: i64 = -1,
    state: i64 = ST_STOPPED,
    started_ns: i64 = 0,
    stop_req_ns: i64 = 0,
    restarts: i64 = 0,
    last_exit: i64 = 0,
    healthy: bool = false,
    stop_intent: bool = false,
    paused: bool = false,
    restart_hold: bool = false,
    posted_start: bool = false,
    start_failures: i64 = 0,
    restart_history: RestartHistory = RestartHistory {},
    log: WorkerLog = WorkerLog {},
    next_health_ns: i64 = 0,
    next_run_ns: i64 = 0,
    cron_minute: i64 = -1,
    cron_second: i64 = -1,
    removed: bool = false,
}

let JOB_HOOK: i64 = 0;
let JOB_PRE_START: i64 = 1;
let JOB_HEALTH: i64 = 2;
let JOB_LIMIT: i64 = 64;

struct Job {
    proc: i64 = -1,
    report: i32 = -1,
    os_pid: i64 = 0,
    deadline: i64 = 0,
    kind: i64 = 0,
    timed_out: bool = false,
}

let LOG_REPLY_LIMIT: i64 = 2097152;

var workers: Worker[>..<] = [];
var workers_by_program: i64[>..<] = [];
var next_worker: i64[>..<] = [];
var worker_index: dictionary<u64, i64> = dictionary<u64, i64> {};
var worker_process_index: dictionary<i64, i64> = dictionary<i64, i64> {};
var job_process_index: dictionary<i64, i64> = dictionary<i64, i64> {};
var track_process_events = false;
var jobs: Job[>..<] = [];
var want_run: bool = true;
var shutting_down: bool = false;
var next_program_id: i64 = 1;
var text_collection_at: i64 = 2097152;
var last_error: u8[>..] = [];

fn set_err(msg: u8[:]) { buf_set(last_error, msg); }

fn engine_reset() {
    for i in workers.len {
        if workers[i].proc_id > 0 {
            proc_kill(workers[i].proc_id, 9);
            proc_wait(workers[i].proc_id);
            proc_close(workers[i].proc_id);
            workers[i].proc_id = -1;
        }
        kpm_close_fd(workers[i].launch_fd);
    }
    for i in jobs.len {
        if jobs[i].proc > 0 {
            proc_kill(jobs[i].proc, 9);
            proc_wait(jobs[i].proc);
            proc_close(jobs[i].proc);
        }
        kpm_close_fd(jobs[i].report);
    }
    jobs.clear();
    clear(job_process_index);
    workers.clear();
    rebuild_worker_index();
    reset_log_storage();
    close_log_subs();
    programs.clear();
    hooks.clear();
    text_reset();
    last_error.clear();
    let logged = kpm_log_submitted();
    let flush_until = clock_ns() + 1000000000;
    while kpm_log_processed() < logged && clock_ns() < flush_until { sleep_ms(10); }
    shutting_down = false;
    want_run = true;
    next_program_id = 1;
    text_collection_at = 2097152;
}

fn blank_worker() -> Worker { return Worker {}; }

fn assign_log_path(wi: i64) {
    configure_worker_log(workers[wi].log, workers[wi].name, workers[wi].spec.stdout_logfile);
}

fn start_job(line: u8[:], cwd: u8[:], user: u8[:], envb: u8[:],
             input: u8[:], timeout_ms: i64, kind: i64) -> i64 {
    var slot = -1;
    for i in jobs.len {
        if jobs[i].proc <= 0 { slot = i; break; }
    }
    if slot < 0 && jobs.len < JOB_LIMIT {
        slot = jobs.len;
        jobs.push(Job {});
    }
    if slot < 0 { return -1; }
    var argv: u8[>..] = [];
    if !command_argv(line, argv) { return -1; }
    let id, report = spawn_managed(argv, cwd, user, envb, input);
    if id <= 0 { return -1; }
    let limit = if timeout_ms > 0 { timeout_ms } else { 5000 };
    jobs[slot] = Job { proc: id, report: report, deadline: clock_ns() + limit * 1000000, kind: kind };
    if track_process_events { insert(job_process_index, id, slot); }
    return id;
}

fn has_job_capacity() -> bool {
    if jobs.len < JOB_LIMIT { return true; }
    for i in jobs.len { if jobs[i].proc <= 0 { return true; } }
    return false;
}

fn start_worker_job(wi: i64, line: u8[:], timeout_ms: i64, kind: i64) -> i64 {
    var envb: u8[>..] = [];
    var cwd: u8[>..] = [];
    build_env(wi, envb);
    resolve_path(str_get(workers[wi].spec.cwd), cwd);
    return start_job(line, cwd, str_get(workers[wi].spec.user_name), envb, "", timeout_ms, kind);
}

fn start_worker_hook(wi: i64, hook: Str) {
    if hook.n > 0 && start_worker_job(wi, str_get(hook), 5000, JOB_HOOK) <= 0 {
        dlog(str("cannot queue hook for ", str_get(workers[wi].name)));
    }
}

fn program_cwd(pi: i64, out: u8[>..]&) { resolve_path(str_get(programs[pi].cwd), out); }

fn hook_wants(hi: i64, event: u8[:], program: u8[:]) -> bool {
    if hooks[hi].command.n == 0 { return false; }
    if hooks[hi].events_n > 0 && !cstr_has(str_get(hooks[hi].events_nul), hooks[hi].events_n, event) { return false; }
    if hooks[hi].programs_n > 0 && !cstr_has(str_get(hooks[hi].programs_nul), hooks[hi].programs_n, program) { return false; }
    return true;
}

fn fire_event(event: u8[:], pi: i64, wi: i64, code: i64) {
    if pi < 0 || pi >= programs.len { return; }
    var payload: u8[>..] = [];
    payload.append("{\"event\":");
    json_string(payload, event);
    payload.append(",\"program\":");
    json_string(payload, str_get(programs[pi].name));
    payload.append(",\"process\":");
    if wi >= 0 && wi < workers.len { json_string(payload, str_get(workers[wi].name)); }
    else { payload.append("\"\""); }
    payload.append(",\"exit\":");
    payload.append(str(code));
    payload.push('}');
    var cwd: u8[>..] = [];
    if wi >= 0 && wi < workers.len { resolve_path(str_get(workers[wi].spec.cwd), cwd); }
    else { program_cwd(pi, cwd); }
    for hi in hooks.len {
        if !hook_wants(hi, event, str_get(programs[pi].name)) { continue; }
        if start_job(str_get(hooks[hi].command), cwd, "", "", payload, hooks[hi].timeout_ms, JOB_HOOK) <= 0 {
            dlog(str("cannot queue event hook for ", event));
        }
    }
}

fn note_log(wi: i64, chunk: u8[:], stdout: bool) {
    record_log(workers[wi].log, workers[wi].name, workers[wi].spec.stdout_logfile, chunk);
    if stdout { fanout_log(workers[wi].spec.id, chunk); }
}

fn drain(wi: i64) -> bool {
    if workers[wi].proc_id <= 0 { return true; }
    var buf: u8[>..] = [];
    var empty_out = false;
    var empty_err = false;
    for nread in 8 {
        buf.clear();
        let n = proc_read_out(workers[wi].proc_id, buf, 8192);
        if n <= 0 { empty_out = true; break; }
        note_log(wi, buf, true);
    }
    for nread in 8 {
        buf.clear();
        let n = proc_read_err(workers[wi].proc_id, buf, 8192);
        if n <= 0 { empty_err = true; break; }
        note_log(wi, buf, false);
    }
    return empty_out && empty_err;
}

fn schedule_restart(wi: i64, code: i64) {
    let pi = workers[wi].prog;
    workers[wi].last_exit = code;
    workers[wi].healthy = false;
    if shutting_down || workers[wi].paused {
        workers[wi].state = ST_STOPPED;
        return;
    }
    if workers[wi].spec.every_secs > 0 {
        workers[wi].state = ST_EXITED;
        workers[wi].next_run_ns = clock_ns() + workers[wi].spec.every_secs * 1000000000;
        fire_event("EXITED", pi, wi, code);
        return;
    }
    var codes = workers[wi].spec.exitcodes[..workers[wi].spec.nexit];
    if !restart_wanted(workers[wi].spec.autorestart, code, codes) {
        workers[wi].state = ST_EXITED;
        fire_event("EXITED", pi, wi, code);
        return;
    }
    workers[wi].restarts += 1;
    if workers[wi].state == ST_STARTING { workers[wi].start_failures += 1; }
    let limit = workers[wi].spec.retry_limit;
    let window = cfg_flap_window * 1000000000;
    if record_restart_attempt(workers[wi].restart_history, clock_ns(), window, cfg_flap_threshold) ||
       (limit > 0 && workers[wi].start_failures >= limit) {
        workers[wi].state = ST_FATAL;
        fire_event("FATAL", pi, wi, code);
        dlog(str(str_get(workers[wi].name), " stopped after repeated exits"));
        return;
    }
    let wait = restart_backoff_ms(workers[wi].spec.backoff_ms, workers[wi].restarts);
    workers[wi].state = ST_BACKOFF;
    workers[wi].started_ns = clock_ns() + wait * 1000000;
    lifecycle_trace("backoff-armed", str_get(workers[wi].name));
    fire_event("BACKOFF", pi, wi, code);
}

fn on_exit(wi: i64) {
    if workers[wi].proc_id <= 0 { return; }
    if workers[wi].exit_drain_until == 0 {
        lifecycle_trace("exit-observed", str_get(workers[wi].name));
        kpm_kill_group(workers[wi].os_pid, 9);
        workers[wi].exit_drain_until = clock_ns() + 500000000;
    }
    if !drain(wi) {
        if clock_ns() < workers[wi].exit_drain_until { return; }
        workers[wi].log.errors += 1;
    }
    lifecycle_trace("drained", str_get(workers[wi].name));
    let id = workers[wi].proc_id;
    let code = proc_wait(id) as i64;
    proc_close(id);
    if track_process_events { remove(worker_process_index, id); }
    workers[wi].proc_id = -1;
    workers[wi].os_pid = 0;
    workers[wi].exit_drain_until = 0;
    kpm_close_fd(workers[wi].launch_fd);
    workers[wi].launch_fd = -1;
    if workers[wi].health_task > 0 { proc_kill(workers[wi].health_task, 9); }
    workers[wi].health_task = -1;
    workers[wi].last_exit = code;
    let pi = workers[wi].prog;
    if workers[wi].stop_intent {
        workers[wi].stop_intent = false;
        workers[wi].state = ST_STOPPED;
        workers[wi].healthy = false;
        start_worker_hook(wi, workers[wi].spec.post_stop);
        fire_event("STOPPED", pi, wi, code);
        return;
    }
    if workers[wi].launch_error != 0 { return; }
    schedule_restart(wi, code);
}

fn build_argv(wi: i64, argv: u8[>..]&) -> bool {
    if workers[wi].spec.command.n == 0 { return false; }
    argv.clear();
    append_cstr(argv, str_get(workers[wi].spec.command));
    argv.append(str_get(workers[wi].spec.args_nul));
    finish_argv(argv);
    return true;
}

fn build_env(wi: i64, envb: u8[>..]&) {
    envb.clear();
    envb.append(str_get(workers[wi].spec.env_nul));
    envb.append("KPM_PROGRAM=");
    envb.append(str_get(workers[wi].spec.name));
    envb.push(0);
    envb.append("KPM_PROCESS_NAME=");
    envb.append(str_get(workers[wi].name));
    envb.push(0);
    envb.append("KPM_PROCESS_NUM=");
    envb.append(str(workers[wi].num));
    envb.push(0);
    envb.append("KPM_PROCESS_TOTAL=");
    envb.append(str(workers[wi].spec.numprocs));
    envb.push(0);
}

fn ensure_workers(pi: i64, building_initial_index: bool = false) {
    if programs[pi].id == 0 {
        programs[pi].id = next_program_id;
        next_program_id += 1;
    }
    var have = 0;
    if !building_initial_index {
        for i in workers.len {
            if !workers[i].removed && workers[i].prog == pi { have += 1; }
        }
    }
    let want = programs[pi].numprocs;
    let before = workers.len;
    while have < want {
        workers.push(blank_worker());
        let wi = workers.len - 1;
        workers[wi].prog = pi;
        workers[wi].num = have;
        copy_program(workers[wi].spec, programs[pi]);
        render_proc_name(programs[pi], have, want, workers[wi].name);
        assign_log_path(wi);
        have += 1;
    }
    if !building_initial_index && workers.len != before { rebuild_worker_index(); }
}

fn reconcile_workers(pi: i64) {
    for wi in workers.len {
        if !workers[wi].removed && workers[wi].prog == pi &&
           (workers[wi].proc_id > 0 || workers[wi].pre_task > 0) { return; }
    }
    let want = programs[pi].numprocs;
    var changed = false;
    for wi in workers.len {
        if workers[wi].removed || workers[wi].prog != pi { continue; }
        if workers[wi].num >= want {
            workers[wi].removed = true;
            changed = true;
            release_log(workers[wi].log);
            continue;
        }
        if workers[wi].spec.version != programs[pi].version {
            changed = true;
            apply_worker_spec(wi, pi);
            render_proc_name(programs[pi], workers[wi].num, want, workers[wi].name);
            assign_log_path(wi);
        }
    }
    ensure_workers(pi);
    if changed { rebuild_worker_index(); }
}

fn apply_worker_spec(wi: i64, pi: i64) {
    if workers[wi].spec.every_secs != programs[pi].every_secs { workers[wi].next_run_ns = 0; }
    copy_program(workers[wi].spec, programs[pi]);
}

fn materialize_stopped() {
    if workers.len == 0 {
        for pi in programs.len {
            if !programs[pi].removed { ensure_workers(pi, true); }
        }
        rebuild_worker_index();
        return;
    }
    for pi in programs.len {
        if !programs[pi].removed { reconcile_workers(pi); }
    }
}

// Schedule interval programs that autostart did not launch.
fn arm_intervals() {
    let now = clock_ns();
    for wi in workers.len {
        if workers[wi].removed || programs[workers[wi].prog].removed || workers[wi].spec.every_secs <= 0 { continue; }
        if workers[wi].proc_id > 0 || workers[wi].paused || workers[wi].next_run_ns != 0 { continue; }
        if workers[wi].state != ST_STOPPED && workers[wi].state != ST_EXITED { continue; }
        workers[wi].next_run_ns = now + workers[wi].spec.every_secs * 1000000000;
    }
}

fn name_taken(name: u8[:], self_wi: i64) -> bool {
    let found = find_worker(name);
    return found >= 0 && found != self_wi;
}

fn program_up(pi: i64) -> bool {
    if pi < 0 || pi >= workers_by_program.len { return false; }
    var i = workers_by_program[pi];
    var any = false;
    while i >= 0 {
        any = true;
        let s = workers[i].state;
        // STARTING has not yet survived startsecs, so it does not satisfy depends_on.
        if s != ST_RUNNING && s != ST_HEALTHY { return false; }
        i = next_worker[i];
    }
    return any;
}

fn program_starting(pi: i64) -> bool {
    if pi < 0 || pi >= workers_by_program.len { return false; }
    var i = workers_by_program[pi];
    while i >= 0 {
        if workers[i].state == ST_STARTING { return true; }
        i = next_worker[i];
    }
    return false;
}

fn deps_ready_spec(spec: Program&) -> bool {
    var d = 0;
    while d < spec.ndeps {
        var nm: u8[>..] = [];
        if !nth_cstr(str_get(spec.deps_nul), d, nm) { return false; }
        let di = find_program(nm);
        if di < 0 || !program_up(di) { return false; }
        d += 1;
    }
    return true;
}

fn deps_ready(pi: i64) -> bool { return deps_ready_spec(programs[pi]); }

fn deps_pending(pi: i64) -> bool {
    var d = 0;
    while d < programs[pi].ndeps {
        var nm: u8[>..] = [];
        if !nth_cstr(str_get(programs[pi].deps_nul), d, nm) { return false; }
        let di = find_program(nm);
        if di >= 0 && !program_up(di) && program_starting(di) { return true; }
        d += 1;
    }
    return false;
}

fn dependency_wait_ns(pi: i64) -> i64 {
    var max_secs: i64 = 1;
    var d = 0;
    while d < programs[pi].ndeps {
        var nm: u8[>..] = [];
        if !nth_cstr(str_get(programs[pi].deps_nul), d, nm) { break; }
        let di = find_program(nm);
        if di >= 0 {
            let s = programs[di].startsecs + 12;
            if s > max_secs { max_secs = s; }
        }
        d += 1;
    }
    return max_secs * 1000000000;
}

fn launch_reason(code: i32) -> const u8[:] {
    if code == 'U' { return "cannot switch user"; }
    if code == 'D' { return "cannot enter working directory"; }
    if code == 'X' { return "cannot execute command"; }
    if code == 'E' { return "cannot set child environment"; }
    if code == 'P' { return "pre_start failed"; }
    return "cannot confirm process execution";
}

fn mark_running(wi: i64) {
    workers[wi].state = ST_RUNNING;
    workers[wi].start_failures = 0;
    lifecycle_trace("ready", str_get(workers[wi].name));
    fire_event("RUNNING", workers[wi].prog, wi, 0);
    if !workers[wi].posted_start {
        workers[wi].posted_start = true;
        start_worker_hook(wi, workers[wi].spec.post_start);
    }
}

fn fail_launch(wi: i64, code: i32) {
    workers[wi].launch_error = code;
    workers[wi].state = ST_FATAL;
    workers[wi].healthy = false;
    workers[wi].last_exit = if code == 'U' || code == 'E' { 126 } else { 127 };
    set_err(str(launch_reason(code), " for ", str_get(workers[wi].name)));
    fire_event("FATAL", workers[wi].prog, wi, workers[wi].last_exit);
}

fn spawn_worker(wi: i64) -> bool {
    var argv: u8[>..] = [];
    var envb: u8[>..] = [];
    var cwd: u8[>..] = [];
    if !build_argv(wi, argv) { fail_launch(wi, 'X'); return false; }
    build_env(wi, envb);
    resolve_path(str_get(workers[wi].spec.cwd), cwd);
    let user = str_get(workers[wi].spec.user_name);
    lifecycle_trace("spawn-start", str_get(workers[wi].name));
    let id, fd = spawn_managed(argv, cwd, user, envb, "");
    lifecycle_trace("spawn-return", str_get(workers[wi].name));
    if id <= 0 {
        fail_launch(wi, if user.len > 0 { 'U' } else { 'X' });
        return false;
    }
    workers[wi].proc_id = id;
    if track_process_events { insert(worker_process_index, id, wi); }
    workers[wi].os_pid = 0;
    workers[wi].launch_fd = fd;
    workers[wi].launch_seen = false;
    workers[wi].launch_expires = clock_ns() + 5000000000;
    workers[wi].started_ns = 0;
    workers[wi].next_health_ns = 0;
    workers[wi].healthy = false;
    workers[wi].state = ST_STARTING;
    fire_event("STARTING", workers[wi].prog, wi, 0);
    if fd < 0 {
        workers[wi].started_ns = clock_ns();
        lifecycle_trace("exec-confirmed", str_get(workers[wi].name));
        if workers[wi].spec.startsecs <= 0 { mark_running(wi); }
    }
    return true;
}

fn advance_launch(wi: i64, now: i64) {
    let fd = workers[wi].launch_fd;
    if fd < 0 { return; }
    for n in 3 {
        let record = kpm_exec_event(fd);
        let event = if record > 0 { (record & 255) as i32 } else { record as i32 };
        if event == 'R' {
            workers[wi].os_pid = record >> 8;
            workers[wi].launch_seen = true;
            continue;
        }
        if event == -1 && now < workers[wi].launch_expires { return; }
        kpm_close_fd(fd);
        workers[wi].launch_fd = -1;
        if workers[wi].stop_intent { return; }
        if event == 0 && workers[wi].launch_seen {
            workers[wi].started_ns = now;
            lifecycle_trace("exec-confirmed", str_get(workers[wi].name));
            if workers[wi].spec.startsecs <= 0 { mark_running(wi); }
        } else {
            fail_launch(wi, event);
            if event < 0 { proc_kill(workers[wi].proc_id, 9); }
        }
        return;
    }
}

fn launch(wi: i64, reset: bool) -> bool {
    if shutting_down { set_err("daemon is shutting down"); return false; }
    if workers[wi].proc_id > 0 || workers[wi].pre_task > 0 { return true; }
    if reset {
        workers[wi].restarts = 0;
        workers[wi].start_failures = 0;
        workers[wi].restart_history = RestartHistory {};
        workers[wi].stop_intent = false;
        workers[wi].paused = false;
    }
    workers[wi].posted_start = false;
    workers[wi].launch_error = 0;
    if name_taken(str_get(workers[wi].name), wi) {
        set_err(str("duplicate process name ", str_get(workers[wi].name)));
        workers[wi].state = ST_FATAL;
        return false;
    }
    var cwd: u8[>..] = [];
    resolve_path(str_get(workers[wi].spec.cwd), cwd);
    if cwd.len > 0 && !is_dir(cwd) { fail_launch(wi, 'D'); return false; }
    let hook = workers[wi].spec.pre_start;
    if hook.n == 0 { return spawn_worker(wi); }
    let task = start_worker_job(wi, str_get(hook), 5000, JOB_PRE_START);
    if task <= 0 { fail_launch(wi, 'P'); return false; }
    workers[wi].pre_task = task;
    workers[wi].state = ST_STARTING;
    return true;
}

fn request_stop(wi: i64) {
    workers[wi].stop_intent = true;
    workers[wi].paused = true;
    // A manual stop holds an every_secs program until the next explicit start.
    workers[wi].next_run_ns = 0;
    if workers[wi].pre_task > 0 { proc_kill(workers[wi].pre_task, 9); }
    workers[wi].pre_task = -1;
    if workers[wi].health_task > 0 { proc_kill(workers[wi].health_task, 9); }
    workers[wi].health_task = -1;
    if workers[wi].proc_id <= 0 {
        workers[wi].state = ST_STOPPED;
        workers[wi].stop_intent = false;
        workers[wi].healthy = false;
        return;
    }
    if workers[wi].state == ST_STOPPING { return; }
    workers[wi].state = ST_STOPPING;
    workers[wi].stop_req_ns = clock_ns();
    proc_kill(workers[wi].proc_id, 15);
}

fn discard_job_output(id: i64) {
    var ignored: u8[>..] = [];
    for n in 4 {
        ignored.clear();
        if proc_read_out(id, ignored, 8192) <= 0 { break; }
    }
    for n in 4 {
        ignored.clear();
        if proc_read_err(id, ignored, 8192) <= 0 { break; }
    }
}

fn finish_job(id: i64, kind: i64, code: i32) {
    if kind == JOB_HOOK {
        if code != 0 { dlog(str("hook exited with ", code)); }
        return;
    }
    for wi in workers.len {
        if workers[wi].removed { continue; }
        if kind == JOB_PRE_START && workers[wi].pre_task == id {
            workers[wi].pre_task = -1;
            if workers[wi].paused || shutting_down { return; }
            if code == 0 { spawn_worker(wi); }
            else {
                workers[wi].launch_error = 'P';
                schedule_restart(wi, code);
            }
            return;
        }
        if kind == JOB_HEALTH && workers[wi].health_task == id {
            workers[wi].health_task = -1;
            if workers[wi].state != ST_RUNNING && workers[wi].state != ST_HEALTHY { return; }
            let before = workers[wi].state;
            workers[wi].healthy = code == 0;
            workers[wi].state = if code == 0 { ST_HEALTHY } else { ST_RUNNING };
            if before != ST_HEALTHY && code == 0 { fire_event("HEALTHY", workers[wi].prog, wi, 0); }
            return;
        }
    }
}

fn read_job_report(i: i64) {
    if jobs[i].report < 0 || jobs[i].os_pid != 0 { return; }
    let record = kpm_exec_event(jobs[i].report);
    if record > 0 && (record & 255) == 'R' { jobs[i].os_pid = record >> 8; }
}

fn update_job_events(i: i64, mask: i32) -> bool {
    if mask <= 0 { return false; }
    let id = jobs[i].proc;
    if (mask & 3) != 0 { discard_job_output(id); }
    if (mask & 4) == 0 { return false; }
    kpm_kill_group(jobs[i].os_pid, 9);
    let code = proc_wait(id);
    proc_close(id);
    if track_process_events { remove(job_process_index, id); }
    let kind = jobs[i].kind;
    kpm_close_fd(jobs[i].report);
    jobs[i] = Job {};
    finish_job(id, kind, code);
    return true;
}

fn poll_jobs(now: i64, poll_children: bool) {
    for i in jobs.len {
        let id = jobs[i].proc;
        if id <= 0 { continue; }
        read_job_report(i);
        if poll_children && update_job_events(i, proc_poll(id, 0)) { continue; }
        if now >= jobs[i].deadline && !jobs[i].timed_out {
            jobs[i].timed_out = true;
            proc_kill(id, 9);
        }
    }
}

fn update_worker_events(wi: i64, mask: i32) -> bool {
    if mask <= 0 { return false; }
    if (mask & 3) != 0 { drain(wi); }
    if (mask & 4) == 0 { return false; }
    on_exit(wi);
    return true;
}

fn advance_launch_event(wi: i64, now: i64, mask: i32 = 0) {
    let had_report = workers[wi].launch_fd >= 0;
    advance_launch(wi, now);
    // As in the periodic pass, reconcile an already exited child before
    // admitting a downstream program after its exec confirmation.
    var observed = mask;
    if had_report && workers[wi].launch_fd < 0 && (mask & 4) == 0 {
        let polled = proc_poll(workers[wi].proc_id, 0);
        if polled > 0 { observed |= polled; }
    }
    update_worker_events(wi, observed);
}

fn consume_process_events(now: i64) -> i32 {
    var events: i64[512] = [0; 512];
    let count = kpm_proc_events(events);
    if count <= 0 { return count; }
    for i in count as i64 {
        let id = events[i * 2];
        let mask = events[i * 2 + 1] as i32;
        let worker = dict_probe(worker_process_index, id);
        if worker >= 0 {
            let wi = worker_process_index.slots[worker].val;
            if wi >= workers.len || workers[wi].proc_id != id || workers[wi].removed { continue; }
            advance_launch_event(wi, now, mask);
            continue;
        }
        let job = dict_probe(job_process_index, id);
        if job >= 0 {
            let j = job_process_index.slots[job].val;
            if j >= jobs.len || jobs[j].proc != id { continue; }
            read_job_report(j);
            update_job_events(j, mask);
        }
    }
    return count;
}

fn tick(poll_children: bool = true) {
    let now = clock_ns();
    poll_jobs(now, poll_children);
    for wi in workers.len {
        if workers[wi].removed { continue; }
        let pi = workers[wi].prog;
        if pi < 0 || pi >= programs.len { continue; }
        if workers[wi].proc_id > 0 {
            if poll_children {
                advance_launch(wi, now);
                if update_worker_events(wi, proc_poll(workers[wi].proc_id, 0)) { continue; }
            } else {
                if workers[wi].launch_fd >= 0 { advance_launch_event(wi, now); }
                if workers[wi].proc_id <= 0 { continue; }
                if workers[wi].exit_drain_until > 0 {
                    on_exit(wi);
                    continue;
                }
            }
            if workers[wi].state == ST_STOPPING {
                let limit = workers[wi].spec.stopsecs;
                if now - workers[wi].stop_req_ns >= limit * 1000000000 { proc_kill(workers[wi].proc_id, 9); }
            } else if workers[wi].state == ST_STARTING {
                if !shutting_down && workers[wi].started_ns > 0 &&
                   now - workers[wi].started_ns >= workers[wi].spec.startsecs * 1000000000 &&
                   deps_ready_spec(workers[wi].spec) {
                    mark_running(wi);
                }
            } else if !shutting_down && (workers[wi].state == ST_RUNNING || workers[wi].state == ST_HEALTHY) &&
                      workers[wi].health_task <= 0 && workers[wi].spec.health_cmd.n > 0 && now >= workers[wi].next_health_ns {
                var every = workers[wi].spec.health_every;
                if every < 1 { every = 1; }
                workers[wi].next_health_ns = now + every * 1000000000;
                workers[wi].health_task = start_worker_job(wi, str_get(workers[wi].spec.health_cmd), 1000, JOB_HEALTH);
            }
        } else if !shutting_down && !workers[wi].paused && workers[wi].state == ST_BACKOFF && now >= workers[wi].started_ns {
            if deps_ready_spec(workers[wi].spec) { launch(wi, false); }
        } else if !shutting_down && !workers[wi].paused && workers[wi].spec.every_secs > 0 && (workers[wi].state == ST_STOPPED || workers[wi].state == ST_EXITED) && workers[wi].next_run_ns > 0 && now >= workers[wi].next_run_ns {
            if deps_ready_spec(workers[wi].spec) { launch(wi, false); }
        }
    }
    if !shutting_down { cron_tick(); }
}

fn rebuild_worker_index() {
    clear(worker_index);
    if track_process_events { clear(worker_process_index); }
    workers_by_program.clear();
    next_worker.clear();
    workers_by_program.resize(programs.len, -1);
    next_worker.resize(workers.len, -1);
    for wi in workers.len {
        let pi = workers[wi].prog;
        if track_process_events && !workers[wi].removed && workers[wi].proc_id > 0 {
            insert(worker_process_index, workers[wi].proc_id, wi);
        }
        if workers[wi].removed || pi < 0 || pi >= programs.len || programs[pi].removed { continue; }
        insert(worker_index, hash(str_get(workers[wi].name)), wi);
        next_worker[wi] = workers_by_program[pi];
        workers_by_program[pi] = wi;
    }
}

fn find_worker(target: u8[:]) -> i64 {
    let hit = dict_probe(worker_index, hash(target));
    if hit >= 0 {
        let wi = worker_index.slots[hit].val;
        if wi < workers.len && !workers[wi].removed && !programs[workers[wi].prog].removed &&
           str_eq(workers[wi].name, target) { return wi; }
    }
    for wi in workers.len {
        if !workers[wi].removed && !programs[workers[wi].prog].removed && str_eq(workers[wi].name, target) {
            return wi;
        }
    }
    return -1;
}

fn worker_matches(wi: i64, target: u8[:], program: i64) -> bool {
    if workers[wi].removed { return false; }
    let pi = workers[wi].prog;
    if pi < 0 || pi >= programs.len || programs[pi].removed { return false; }
    if target.len == 0 || target == "all" { return true; }
    if target.len > 1 && target[0] == '@' { return str_eq(programs[pi].group, target[1..]); }
    if program >= 0 { return pi == program; }
    return str_eq(workers[wi].name, target);
}

fn worker_target(target: u8[:]) -> i64 {
    if target.len == 0 || target == "all" || target[0] == '@' || find_program(target) >= 0 { return -1; }
    return find_worker(target);
}

fn resolve_target(target: u8[:], seeds: i64[>..<]&, err: u8[>..]&) -> bool {
    err.clear();
    let code = collect_seeds(target, seeds);
    if code == 1 { return true; }
    if code == -1 { err.append("missing target"); return false; }
    if code == -2 {
        err.append(str("unknown group ", target));
        return false;
    }
    let wi = find_worker(target);
    if wi >= 0 {
        seeds.clear();
        seeds.push(workers[wi].prog);
        return true;
    }
    err.append(str("unknown program ", target));
    return false;
}

fn any_live() -> bool {
    for i in workers.len {
        if workers[i].proc_id > 0 || workers[i].pre_task > 0 { return true; }
    }
    return false;
}

fn collect_logs(target: u8[:], tail: i64, out: u8[>..]&, err: u8[>..]&) -> bool {
    err.clear();
    out.clear();
    var matched = false;
    let as_prog = find_program(target);
    for wi in workers.len {
        if !worker_matches(wi, target, as_prog) { continue; }
        matched = true;
        if out.len > 0 { out.append("\n"); }
        out.append("== ");
        out.append(str_get(workers[wi].name));
        out.append(" ==\n");
        if out.len >= LOG_REPLY_LIMIT { out.append("[log reply limit reached]\n"); break; }
        var piece: u8[>..] = [];
        let budget = LOG_REPLY_LIMIT - out.len;
        if !read_worker_tail(workers[wi].log, tail, budget, piece) {
            err.append("log rotation is in progress; retry the query");
            return false;
        }
        out.append(piece);
        if piece.len == budget { out.append("\n[log reply limit reached]\n"); break; }
    }
    if !matched {
        err.append(str("unknown program ", target));
        return false;
    }
    return true;
}

fn cron_tick() {
    let now = time_ns() / 1000000000;
    var budget: i64 = 8;
    for wi in workers.len {
        if workers[wi].removed || workers[wi].spec.cron.n == 0 || workers[wi].paused ||
           workers[wi].proc_id > 0 || workers[wi].pre_task > 0 ||
           workers[wi].state == ST_FATAL || workers[wi].state == ST_BACKOFF { continue; }
        let pi = workers[wi].prog;
        if programs[pi].removed { continue; }
        let spec = workers[wi].spec.cron_spec;
        let by_second = spec.nfields == 6;
        let last = if by_second { workers[wi].cron_second } else { workers[wi].cron_minute };
        let bucket = if by_second { now } else { now / 60 };
        if last >= bucket || !cron_match(spec, now) || !deps_ready_spec(workers[wi].spec) { continue; }
        if by_second { workers[wi].cron_second = bucket; }
        else { workers[wi].cron_minute = bucket; }
        launch(wi, false);
        budget -= 1;
        if budget == 0 { break; }
    }
}
