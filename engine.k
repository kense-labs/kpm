// Child processes: spawn, logs, health, autorestart, and ordered start/stop.

import std;
import os;
import json;
import net;
import dictionary;
import .util;
import .model;
import .cron;
import .native;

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
    state: i64 = 0,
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
    flap_ns: i64[64] = [0; 64],
    flap_n: i64 = 0,
    log_slot: i64 = -1,
    log_used: i64 = 0,
    log_next: i64 = 0,
    log_errors: i64 = 0,
    log_path: Str = Str {},
    next_health_ns: i64 = 0,
    next_run_ns: i64 = 0,
    cron_minute: i64 = -1,
    cron_second: i64 = -1,
    removed: bool = false,
}

struct LogSub {
    sock: i64 = -1,
    prog: i64 = -1,
    recv: u64 = 0,
    send: u64 = 0,
    blocked_ns: i64 = 0,
    closing: bool = false,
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

let LOG_RING_SIZE: i64 = 32768;
let LOG_REPLY_LIMIT: i64 = 2097152;
let LOG_SUB_LIMIT: i64 = 128;
let LOG_SEND_LIMIT: i64 = 262144;
struct LogRing { bytes: u8[32768] = [0; 32768] }

var workers: Worker[>..<] = [];
var workers_by_program: i64[>..<] = [];
var next_worker: i64[>..<] = [];
var worker_index: dictionary<u64, i64> = dictionary<u64, i64> {};
var log_subs: LogSub[>..<] = [];
var log_rings: LogRing[>..<] = [];
var free_log_slots: i64[>..<] = [];
var jobs: Job[>..<] = [];
var want_run: bool = true;
var shutting_down: bool = false;
var next_program_id: i64 = 1;
var dropped_log_subs: i64 = 0;
var text_collection_at: i64 = 2097152;
var last_error: u8[>..] = [];

fn set_err(msg: u8[:]) { buf_set(last_error, msg); }

fn dlog(msg: u8[:]) {
    write_stderr("kpm: ");
    write_stderr(msg);
    if msg.len == 0 || msg[msg.len - 1] != '\n' { write_stderr("\n"); }
    flush_stderr();
    if root_dir.len == 0 { return; }
    var path: u8[>..] = [];
    path_join(path, root_dir, "kpm.log");
    var line: u8[>..] = [];
    line.append(str(time_ns()));
    line.push(' ');
    line.append(msg);
    if line.len == 0 || line[line.len - 1] != '\n' { line.push('\n'); }
    append_file(path, line);
}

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
    workers.clear();
    rebuild_worker_index();
    log_rings.clear();
    free_log_slots.clear();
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

fn spawn_managed(argv: u8[:], cwd: u8[:], user: u8[:], envb: u8[:], input: u8[:]) -> i64, i32 {
    var helper: u8[>..] = [];
    if !helper_path("kpm-runas", helper) {
        if user.len > 0 { return -1, -1; }
        return proc_spawn_ex(argv, cwd, envb, true, input, true, true), -1;
    }
    let pipe = kpm_exec_pipe();
    if pipe < 0 { return -1, -1; }
    let reader = (pipe >> 32) as i32;
    let writer = (pipe & 4294967295) as i32;
    defer kpm_close_fd(writer);
    var envfd: i32 = -1;
    defer kpm_close_fd(envfd);
    if user.len > 0 {
        var path: u8[>..] = [];
        run_path(".env.XXXXXXXX", path);
        envfd = kpm_launch_env(path, envb);
        if envfd < 0 { kpm_close_fd(reader); return -1, -1; }
    }
    var wrapped: u8[>..] = [];
    append_cstr(wrapped, helper);
    append_cstr(wrapped, "--launch");
    append_cstr(wrapped, str(writer));
    append_cstr(wrapped, str(envfd));
    append_cstr(wrapped, user);
    append_cstr(wrapped, cwd);
    append_cstr(wrapped, "--");
    wrapped.append(argv);
    let env_data = if envfd < 0 { envb } else { "" };
    let id = proc_spawn_ex(wrapped, "", env_data, envfd < 0, input, true, true);
    if id <= 0 { kpm_close_fd(reader); return -1, -1; }
    return id, reader;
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

fn assign_log_path(wi: i64) {
    var path: u8[>..] = [];
    if workers[wi].spec.stdout_logfile.n > 0 {
        resolve_path(str_get(workers[wi].spec.stdout_logfile), path);
    } else {
        var dir: u8[>..] = [];
        resolve_path(cfg_log_dir, dir);
        var base: u8[>..] = [];
        base.append(str_get(workers[wi].name));
        base.append(".log");
        path_join(path, dir, base);
    }
    if !str_eq(workers[wi].log_path, path) {
        if workers[wi].log_slot >= 0 {
            free_log_slots.push(workers[wi].log_slot);
            workers[wi].log_slot = -1;
            workers[wi].log_used = 0;
            workers[wi].log_next = 0;
        }
        mkdir_parent(path);
        str_set(workers[wi].log_path, path);
    }
}

fn buffer_log(wi: i64, chunk: u8[:]) {
    if workers[wi].log_slot < 0 {
        if free_log_slots.len > 0 { workers[wi].log_slot = free_log_slots.pop(); }
        else {
            workers[wi].log_slot = log_rings.len;
            log_rings.push(LogRing {});
        }
    }
    let slot = workers[wi].log_slot;
    let start = max(0, chunk.len - LOG_RING_SIZE);
    var next = workers[wi].log_next;
    var i = start;
    while i < chunk.len {
        log_rings[slot].bytes[next] = chunk[i];
        next = (next + 1) % LOG_RING_SIZE;
        i += 1;
    }
    workers[wi].log_next = next;
    workers[wi].log_used = min(LOG_RING_SIZE, workers[wi].log_used + chunk.len);
}

fn note_log(wi: i64, chunk: u8[:], stdout: bool) {
    if chunk.len == 0 { return; }
    buffer_log(wi, chunk);
    if workers[wi].log_path.n == 0 { assign_log_path(wi); }
    let path = str_get(workers[wi].log_path);
    if !kpm_log_enqueue(path, chunk) {
        workers[wi].log_errors += 1;
        if workers[wi].log_errors == 1 { dlog(str("log queue rejected output for ", path)); }
    }
    if stdout { fanout_log(wi, chunk); }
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

fn flapping(wi: i64) -> bool {
    let now = clock_ns();
    let window = cfg_flap_window * 1000000000;
    let size = workers[wi].flap_ns.len;
    let slot = workers[wi].flap_n % size;
    workers[wi].flap_ns[slot] = now;
    workers[wi].flap_n += 1;
    var n = 0;
    var i = 0;
    while i < size {
        let t = workers[wi].flap_ns[i];
        if t != 0 && now - t <= window { n += 1; }
        i += 1;
    }
    return cfg_flap_threshold > 0 && n >= cfg_flap_threshold;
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
    if flapping(wi) || (limit > 0 && workers[wi].start_failures >= limit) {
        workers[wi].state = ST_FATAL;
        fire_event("FATAL", pi, wi, code);
        dlog(str(str_get(workers[wi].name), " stopped after repeated exits"));
        return;
    }
    var mult: i64 = 1;
    var s: i64 = 1;
    while s < workers[wi].restarts && s < 5 { mult *= 2; s += 1; }
    var wait = workers[wi].spec.backoff_ms * mult;
    if wait > 30000 { wait = 30000; }
    if wait < 0 { wait = 0; }
    workers[wi].state = ST_BACKOFF;
    workers[wi].started_ns = clock_ns() + wait * 1000000;
    fire_event("BACKOFF", pi, wi, code);
}

fn on_exit(wi: i64) {
    if workers[wi].proc_id <= 0 { return; }
    if workers[wi].exit_drain_until == 0 {
        kpm_kill_group(workers[wi].os_pid, 9);
        workers[wi].exit_drain_until = clock_ns() + 500000000;
    }
    if !drain(wi) {
        if clock_ns() < workers[wi].exit_drain_until { return; }
        workers[wi].log_errors += 1;
    }
    let code = proc_wait(workers[wi].proc_id) as i64;
    proc_close(workers[wi].proc_id);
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

fn ensure_workers(pi: i64) {
    if programs[pi].id == 0 {
        programs[pi].id = next_program_id;
        next_program_id += 1;
    }
    var have = 0;
    for i in workers.len {
        if !workers[i].removed && workers[i].prog == pi { have += 1; }
    }
    let want = programs[pi].numprocs;
    let before = workers.len;
    while have < want {
        workers.push(blank_worker());
        let wi = workers.len - 1;
        workers[wi].prog = pi;
        workers[wi].num = have;
        copy_program(workers[wi].spec, programs[pi]);
        render_proc_name(pi, have, want, workers[wi].name);
        assign_log_path(wi);
        have += 1;
    }
    if workers.len != before { rebuild_worker_index(); }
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
            if workers[wi].log_slot >= 0 {
                free_log_slots.push(workers[wi].log_slot);
                workers[wi].log_slot = -1;
            }
            continue;
        }
        if workers[wi].spec.version != programs[pi].version {
            changed = true;
            apply_worker_spec(wi, pi);
            render_proc_name(pi, workers[wi].num, want, workers[wi].name);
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
    let id, fd = spawn_managed(argv, cwd, user, envb, "");
    if id <= 0 {
        fail_launch(wi, if user.len > 0 { 'U' } else { 'X' });
        return false;
    }
    workers[wi].proc_id = id;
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
        workers[wi].flap_n = 0;
        for i in workers[wi].flap_ns.len { workers[wi].flap_ns[i] = 0; }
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

fn poll_jobs(now: i64) {
    for i in jobs.len {
        let id = jobs[i].proc;
        if id <= 0 { continue; }
        if jobs[i].report >= 0 && jobs[i].os_pid == 0 {
            let record = kpm_exec_event(jobs[i].report);
            if record > 0 && (record & 255) == 'R' { jobs[i].os_pid = record >> 8; }
        }
        let mask = proc_poll(id, 0);
        if (mask & 3) != 0 { discard_job_output(id); }
        if (mask & 4) != 0 {
            kpm_kill_group(jobs[i].os_pid, 9);
            let code = proc_wait(id);
            proc_close(id);
            let kind = jobs[i].kind;
            kpm_close_fd(jobs[i].report);
            jobs[i] = Job {};
            finish_job(id, kind, code);
        } else if now >= jobs[i].deadline && !jobs[i].timed_out {
            jobs[i].timed_out = true;
            proc_kill(id, 9);
        }
    }
}

fn tick() {
    let now = clock_ns();
    poll_jobs(now);
    for wi in workers.len {
        if workers[wi].removed { continue; }
        let pi = workers[wi].prog;
        if pi < 0 || pi >= programs.len { continue; }
        if workers[wi].proc_id > 0 {
            advance_launch(wi, now);
            let mask = proc_poll(workers[wi].proc_id, 0);
            if (mask & 1) != 0 || (mask & 2) != 0 { drain(wi); }
            if (mask & 4) != 0 { on_exit(wi); continue; }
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
    workers_by_program.clear();
    next_worker.clear();
    workers_by_program.resize(programs.len, -1);
    next_worker.resize(workers.len, -1);
    for wi in workers.len {
        let pi = workers[wi].prog;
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

fn compact_config() {
    var next: Program[>..<] = [];
    var map: i64[>..<] = [];
    for i in programs.len {
        if programs[i].removed {
            var live = false;
            for wi in workers.len {
                if workers[wi].prog == i && workers[wi].proc_id > 0 { live = true; break; }
            }
            if !live { map.push(-1); continue; }
        }
        map.push(next.len);
        next.push(blank_program());
        copy_program(next[next.len - 1], programs[i]);
    }
    for wi in workers.len {
        if workers[wi].removed || workers[wi].prog < 0 || workers[wi].prog >= map.len || map[workers[wi].prog] < 0 {
            workers[wi].removed = true;
        } else {
            workers[wi].prog = map[workers[wi].prog];
        }
    }
    programs.clear();
    for i in next.len {
        programs.push(blank_program());
        copy_program(programs[programs.len - 1], next[i]);
    }
    var kept: Worker[>..<] = [];
    for wi in workers.len {
        if workers[wi].removed && workers[wi].proc_id <= 0 {
            if workers[wi].log_slot >= 0 { free_log_slots.push(workers[wi].log_slot); }
            continue;
        }
        kept.push(workers[wi]);
    }
    workers.clear();
    for i in kept.len { workers.push(kept[i]); }
    rebuild_program_index();
    rebuild_worker_index();
    prune_log_subs();
}

fn relocate_text(value: Str&, packed: u8[>..]&, moved: dictionary<u64, i64>&) {
    if value.n == 0 { return; }
    let key = ((value.at as u64) << 32) | (value.n as u64);
    let hit = dict_probe(moved, key);
    if hit >= 0 {
        value.at = moved.slots[hit].val;
        return;
    }
    let original = str_get(value);
    value.at = packed.len;
    packed.append(original);
    insert(moved, key, value.at);
}

fn relocate_program(p: Program&, packed: u8[>..]&, moved: dictionary<u64, i64>&) {
    relocate_text(p.name, packed, moved);
    relocate_text(p.command, packed, moved);
    relocate_text(p.args_nul, packed, moved);
    relocate_text(p.cwd, packed, moved);
    relocate_text(p.env_nul, packed, moved);
    relocate_text(p.process_name, packed, moved);
    relocate_text(p.group, packed, moved);
    relocate_text(p.deps_nul, packed, moved);
    relocate_text(p.pre_start, packed, moved);
    relocate_text(p.post_start, packed, moved);
    relocate_text(p.post_stop, packed, moved);
    relocate_text(p.health_cmd, packed, moved);
    relocate_text(p.stdout_logfile, packed, moved);
    relocate_text(p.user_name, packed, moved);
    relocate_text(p.cron, packed, moved);
}

fn collect_config_text() {
    if text.len < text_collection_at { return; }
    var packed: u8[>..] = [];
    var moved: dictionary<u64, i64> = dictionary<u64, i64> {};
    for pi in programs.len { relocate_program(programs[pi], packed, moved); }
    for hi in hooks.len {
        relocate_text(hooks[hi].command, packed, moved);
        relocate_text(hooks[hi].events_nul, packed, moved);
        relocate_text(hooks[hi].programs_nul, packed, moved);
    }
    for wi in workers.len {
        relocate_program(workers[wi].spec, packed, moved);
        relocate_text(workers[wi].name, packed, moved);
        relocate_text(workers[wi].log_path, packed, moved);
    }
    text.clear();
    text.append(packed);
    text_collection_at = max(2097152, packed.len * 2 + 1048576);
    trim_memory();
}

// Count line boundaries from the end, then read only the bytes selected.
fn read_file_tail(fd: i32, wanted: i64&, end_of_log: bool&, limit: i64, out: u8[>..]&) -> bool {
    out.clear();
    if fd < 0 { return false; }
    let end = kpm_file_size(fd);
    if end <= 0 { return end == 0; }
    let lower = max(0, end - limit);
    var bytes: u8[8192] = [0; 8192];
    var start = end;
    while wanted > 0 && start > lower {
        let offset = max(lower, start - bytes.len);
        let size = start - offset;
        if kpm_read_at(fd, offset, bytes[..size]) != size { return false; }
        var i = size;
        start = offset;
        while i > 0 {
            i -= 1;
            let last = end_of_log;
            end_of_log = false;
            if bytes[i] != '\n' || last { continue; }
            wanted -= 1;
            if wanted == 0 { start = offset + i + 1; break; }
        }
    }
    while start < end {
        let n = kpm_read_at(fd, start, bytes[..min(bytes.len, end - start)]);
        if n <= 0 { out.clear(); return false; }
        out.append(bytes[..n]);
        start += n;
    }
    return true;
}

fn read_worker_tail(wi: i64, tail: i64, limit: i64, out: u8[>..]&) -> bool {
    out.clear();
    var current: u8[>..] = [];
    let path = str_get(workers[wi].log_path);
    let files = kpm_log_snapshot(path);
    if files < 0 { return false; }
    let current_fd = ((files >> 32) - 1) as i32;
    let older_fd = ((files & 4294967295) - 1) as i32;
    defer kpm_close_fd(current_fd);
    defer kpm_close_fd(older_fd);
    var wanted = if tail > 0 { tail } else { 100 };
    var end_of_log = true;
    let on_disk = read_file_tail(current_fd, wanted, end_of_log, limit, current);
    if wanted > 0 && current.len < limit {
        var rotated: u8[>..] = [];
        if read_file_tail(older_fd, wanted, end_of_log, limit - current.len, rotated) {
            out.append(rotated);
        }
    }
    out.append(current);
    if on_disk || out.len > 0 || workers[wi].log_used == 0 { return true; }
    let slot = workers[wi].log_slot;
    let end = workers[wi].log_next;
    let used = min(limit, workers[wi].log_used);
    var raw: u8[>..] = [];
    if used > end { raw.append(log_rings[slot].bytes[LOG_RING_SIZE - (used - end)..]); }
    raw.append(log_rings[slot].bytes[max(0, end - used)..end]);
    tail_text(raw, tail, out);
    return true;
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
        if !read_worker_tail(wi, tail, budget, piece) {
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

fn helper_path(name: u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if name == "kpm-runas" {
        if env("KPM_RUNAS", out) && file_exists(out) { return true; }
        out.clear();
    }
    if name == "kpm-detach" {
        if env("KPM_DETACH", out) && file_exists(out) { return true; }
        out.clear();
    }
    var exe: u8[>..] = [];
    if !resource_dir(exe) { return false; }
    path_join(out, exe, name);
    return file_exists(out);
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

fn log_subscribe(sock: i64, prog: i64) {
    var slot = -1;
    for i in log_subs.len {
        if log_subs[i].sock <= 0 { slot = i; break; }
    }
    if slot < 0 && log_subs.len < LOG_SUB_LIMIT {
        slot = log_subs.len;
        log_subs.push(LogSub {});
    }
    if slot < 0 {
        dropped_log_subs += 1;
        net::close(sock);
        return;
    }
    let i = slot;
    log_subs[i].sock = sock;
    log_subs[i].prog = programs[prog].id;
    log_subs[i].recv = kpm_buffer_new();
    log_subs[i].send = kpm_buffer_new();
    if log_subs[i].recv == 0 || log_subs[i].send == 0 { close_log_sub(i); }
}

fn close_log_sub(i: i64) {
    if log_subs[i].sock > 0 { net::close(log_subs[i].sock); }
    kpm_buffer_free(log_subs[i].recv);
    kpm_buffer_free(log_subs[i].send);
    log_subs[i] = LogSub {};
}

fn close_log_subs() {
    for i in log_subs.len { close_log_sub(i); }
    log_subs.clear();
}

fn prune_log_subs() {
    for i in log_subs.len {
        if log_subs[i].sock <= 0 { continue; }
        var found = false;
        for pi in programs.len {
            if !programs[pi].removed && programs[pi].id == log_subs[i].prog { found = true; break; }
        }
        if !found { close_log_sub(i); }
    }
}

fn ws_queue(i: i64, opcode: u8, payload: u8[:]) -> bool {
    if payload.len > 65535 { return false; }
    var frame: u8[>..] = [];
    frame.push(0x80 | opcode);
    if payload.len < 126 {
        frame.push(payload.len as u8);
    } else {
        frame.push(126);
        frame.push(((payload.len >> 8) & 255) as u8);
        frame.push((payload.len & 255) as u8);
    }
    frame.append(payload);
    return kpm_buffer_append(log_subs[i].send, frame, LOG_SEND_LIMIT);
}

fn ws_control(i: i64) -> bool {
    let buf = log_subs[i].recv;
    var bytes: u8[131] = [0; 131];
    for frames in 8 {
        let n = kpm_buffer_copy(buf, 0, bytes);
        if n < 2 { return true; }
        let kind = bytes[0];
        let size = (bytes[1] & 127) as i64;
        if (bytes[1] & 128) == 0 || size > 125 || (kind != 0x88 && kind != 0x89 && kind != 0x8a) {
            return false;
        }
        if n < size + 6 { return true; }
        for b in size { bytes[6 + b] = bytes[6 + b] ^ bytes[2 + b % 4]; }
        if kind == 0x88 {
            log_subs[i].closing = true;
            return ws_queue(i, 8, bytes[6..6 + size]);
        }
        if kind == 0x89 && !ws_queue(i, 10, bytes[6..6 + size]) { return false; }
        kpm_buffer_consume(buf, size + 6);
    }
    return true;
}

fn pump_log_subs() {
    let now = clock_ns();
    for i in log_subs.len {
        let sock = log_subs[i].sock;
        if sock <= 0 { continue; }
        if !log_subs[i].closing {
            var incoming: u8[>..] = [];
            let n = net::read_some(sock, incoming, 1024);
            if n == 0 || n == -1 ||
               (n > 0 && !kpm_buffer_append(log_subs[i].recv, incoming, 8192)) ||
               !ws_control(i) {
                close_log_sub(i);
                continue;
            }
        }
        var bytes: u8[16384] = [0; 16384];
        let queued = kpm_buffer_copy(log_subs[i].send, 0, bytes);
        if queued == 0 {
            log_subs[i].blocked_ns = 0;
            if log_subs[i].closing { close_log_sub(i); }
            continue;
        }
        let n = net::write_some(sock, bytes[..queued]);
        if n < 0 { close_log_sub(i); }
        else if n > 0 {
            kpm_buffer_consume(log_subs[i].send, n);
            log_subs[i].blocked_ns = 0;
        } else if log_subs[i].blocked_ns == 0 { log_subs[i].blocked_ns = now; }
        else if now - log_subs[i].blocked_ns >= 5000000000 {
            dropped_log_subs += 1;
            close_log_sub(i);
        }
    }
}

fn fanout_log(wi: i64, chunk: u8[:]) {
    if chunk.len == 0 || wi < 0 || wi >= workers.len { return; }
    let program = workers[wi].spec.id;
    for i in log_subs.len {
        if log_subs[i].sock <= 0 || log_subs[i].closing || log_subs[i].prog != program { continue; }
        if !ws_queue(i, 2, chunk) {
            dropped_log_subs += 1;
            close_log_sub(i);
        }
    }
}

let OTA_LIMIT: i64 = 67108864;
var ota_proc: i64 = -1;
var ota_path: u8[>..] = [];
var ota_stderr: u8[>..] = [];
var ota_deadline: i64 = 0;
var ota_cancelled: bool = false;

fn start_ota(url: u8[:]) -> bool {
    if ota_proc > 0 { set_err("another OTA download is running"); return false; }
    if !ota_allowed(url) { set_err("rejected url"); return false; }
    var tmp: u8[>..] = [];
    run_path(".ota.part.XXXXXXXX", tmp);
    tmp.push(0);
    if !kpm_reserve_temp(tmp) { set_err("cannot create an OTA temporary file"); return false; }
    buf_set(ota_path, tmp[..tmp.len - 1]);
    var argv: u8[>..] = [];
    append_cstr(argv, "/usr/bin/curl");
    append_cstr(argv, "--disable");
    append_cstr(argv, "-fsS");
    append_cstr(argv, "--globoff");
    append_cstr(argv, "--proto");
    append_cstr(argv, "=https");
    append_cstr(argv, "--max-time");
    append_cstr(argv, "20");
    append_cstr(argv, "--max-filesize");
    append_cstr(argv, str(OTA_LIMIT));
    var ca: u8[>..] = [];
    if env("KPM_OTA_CA", ca) && file_exists(ca) {
        append_cstr(argv, "--cacert");
        append_cstr(argv, ca);
    }
    append_cstr(argv, "-o");
    append_cstr(argv, ota_path);
    append_cstr(argv, "--");
    append_cstr(argv, url);
    finish_argv(argv);
    ota_proc = proc_spawn_ex(argv, "", "", true, "", true, true);
    if ota_proc <= 0 {
        delete_file(ota_path);
        ota_path.clear();
        set_err("cannot start OTA download");
        return false;
    }
    ota_stderr.clear();
    ota_deadline = clock_ns() + 25000000000;
    ota_cancelled = false;
    return true;
}

// Zero means the download is still running.
fn poll_ota() -> i64 {
    if ota_proc <= 0 { return -1; }
    var chunk: u8[>..] = [];
    for i in 4 {
        chunk.clear();
        if proc_read_out(ota_proc, chunk, 4096) <= 0 { break; }
    }
    for i in 4 {
        chunk.clear();
        if proc_read_err(ota_proc, chunk, 4096) <= 0 { break; }
        if ota_stderr.len < 180 { ota_stderr.append(chunk[..min(chunk.len, 180 - ota_stderr.len)]); }
    }
    if (proc_poll(ota_proc, 0) & 4) == 0 {
        if !ota_cancelled && (clock_ns() >= ota_deadline || stat_size(ota_path, true) > OTA_LIMIT) {
            ota_cancelled = true;
            proc_kill(ota_proc, 9);
        }
        return 0;
    }
    let result = proc_wait(ota_proc);
    proc_close(ota_proc);
    ota_proc = -1;
    let size = stat_size(ota_path, true);
    var dest: u8[>..] = [];
    run_path("ota.fetch", dest);
    let ok = result == 0 && !ota_cancelled && size >= 0 && size <= OTA_LIMIT && rename_file(ota_path, dest);
    if !ok {
        delete_file(ota_path);
        if ota_stderr.len > 0 { set_err(str("ota fetch failed: ", trim(ota_stderr))); }
        else { set_err("ota fetch failed"); }
    }
    ota_path.clear();
    ota_stderr.clear();
    return if ok { 1 } else { -1 };
}

fn cancel_ota() {
    if ota_proc <= 0 { return; }
    ota_cancelled = true;
    proc_kill(ota_proc, 9);
    delete_file(ota_path);
}
