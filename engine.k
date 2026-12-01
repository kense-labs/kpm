// Child processes: spawn, logs, health, autorestart, and ordered start/stop.

import std;
import os;
import json;
import .util;
import .model;

namespace kpm;

struct Worker {
    prog: i64 = -1,
    num: i64 = 0,
    name: Str = Str {},
    proc_id: i64 = -1,
    state: i64 = 0,
    started_ns: i64 = 0,
    stop_req_ns: i64 = 0,
    restarts: i64 = 0,
    last_exit: i64 = 0,
    healthy: bool = false,
    stop_intent: bool = false,
    posted_start: bool = false,
    flap_ns: i64[8] = [0; 8],
    flap_n: i64 = 0,
    logmem: Str = Str {},
    log_path: Str = Str {},
    next_health_ns: i64 = 0,
    next_run_ns: i64 = 0,
    removed: bool = false,
}

var workers: Worker[>..<] = [];
var want_run: bool = true;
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
    }
    workers.clear();
    programs.clear();
    hooks.clear();
    text_reset();
    last_error.clear();
}

fn blank_worker() -> Worker { return Worker {}; }

fn run_argv_timeout(argv: u8[:], cwd: u8[:], envb: u8[:], stdin_data: u8[:], timeout_ms: i64) -> i32 {
    let id = proc_spawn_ex(argv, cwd, envb, true, stdin_data, false, false);
    if id <= 0 { return -1; }
    let start = clock_ns();
    var limit = timeout_ms;
    if limit <= 0 { limit = 5000; }
    loop {
        let mask = proc_poll(id, 20);
        if (mask & 4) != 0 { break; }
        if is_cancelled() || clock_ns() - start >= limit * 1000000 {
            proc_kill(id, 15);
            sleep_ms(30);
            proc_kill(id, 9);
            break;
        }
    }
    let st = proc_wait(id);
    proc_close(id);
    return st;
}

fn run_line(line: u8[:], cwd_path: u8[:], stdin_data: u8[:], timeout_ms: i64) -> i32 {
    if line.len == 0 { return 0; }
    var argv: u8[>..] = [];
    if !command_argv(line, argv) { return -1; }
    var envb: u8[>..] = [];
    return run_argv_timeout(argv, cwd_path, envb, stdin_data, timeout_ms);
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
    program_cwd(pi, cwd);
    for hi in hooks.len {
        if !hook_wants(hi, event, str_get(programs[pi].name)) { continue; }
        let st = run_line(str_get(hooks[hi].command), cwd, payload, hooks[hi].timeout_ms);
        if st != 0 { dlog(str("event hook exit ", st, " for ", event)); }
    }
}

fn assign_log_path(wi: i64) {
    let pi = workers[wi].prog;
    var path: u8[>..] = [];
    if programs[pi].stdout_logfile.n > 0 {
        resolve_path(str_get(programs[pi].stdout_logfile), path);
    } else {
        var dir: u8[>..] = [];
        resolve_path(cfg_log_dir, dir);
        var base: u8[>..] = [];
        base.append(str_get(workers[wi].name));
        base.append(".log");
        path_join(path, dir, base);
    }
    str_set(workers[wi].log_path, path);
}

fn trim_log(wi: i64) {
    if workers[wi].logmem.n <= 65536 { return; }
    let all = str_get(workers[wi].logmem);
    let start = all.len - 32768;
    var keep: u8[>..] = [];
    keep.append(all[start..]);
    str_set(workers[wi].logmem, keep);
}

fn rotate_file(path: u8[:]) {
    let sz = stat_size(path, true);
    if sz < 1048576 { return; }
    var rotated: u8[>..] = [];
    rotated.append(path);
    rotated.append(".1");
    delete_file(rotated);
    rename_file(path, rotated);
}

fn note_log(wi: i64, chunk: u8[:]) {
    if chunk.len == 0 { return; }
    str_append(workers[wi].logmem, chunk);
    trim_log(wi);
    if workers[wi].log_path.n == 0 { assign_log_path(wi); }
    let path = str_get(workers[wi].log_path);
    mkdir_parent(path);
    rotate_file(path);
    append_file(path, chunk);
}

fn drain(wi: i64) {
    if workers[wi].proc_id <= 0 { return; }
    var buf: u8[>..] = [];
    loop {
        let start = buf.len;
        let n = proc_read_out(workers[wi].proc_id, buf, 8192);
        if n <= 0 { break; }
        note_log(wi, buf[start..]);
    }
    loop {
        let start = buf.len;
        let n = proc_read_err(workers[wi].proc_id, buf, 8192);
        if n <= 0 { break; }
        note_log(wi, buf[start..]);
    }
}

fn flapping(wi: i64) -> bool {
    let now = clock_ns();
    let window = cfg_flap_window * 1000000000;
    let slot = workers[wi].flap_n % 8;
    workers[wi].flap_ns[slot] = now;
    workers[wi].flap_n += 1;
    var n = 0;
    var i = 0;
    while i < 8 {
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
    if programs[pi].every_secs > 0 {
        workers[wi].state = ST_EXITED;
        workers[wi].next_run_ns = clock_ns() + programs[pi].every_secs * 1000000000;
        fire_event("EXITED", pi, wi, code);
        return;
    }
    var codes = programs[pi].exitcodes[..programs[pi].nexit];
    if !restart_wanted(programs[pi].autorestart, code, codes) {
        workers[wi].state = ST_EXITED;
        fire_event("EXITED", pi, wi, code);
        return;
    }
    workers[wi].restarts += 1;
    if flapping(wi) || (programs[pi].retry_limit > 0 && workers[wi].restarts >= programs[pi].retry_limit) {
        workers[wi].state = ST_FATAL;
        fire_event("FATAL", pi, wi, code);
        dlog(str(str_get(workers[wi].name), " stopped after repeated exits"));
        return;
    }
    var mult: i64 = 1;
    var s: i64 = 1;
    while s < workers[wi].restarts && s < 5 { mult *= 2; s += 1; }
    var wait = programs[pi].backoff_ms * mult;
    if wait > 30000 { wait = 30000; }
    if wait < 0 { wait = 0; }
    workers[wi].state = ST_BACKOFF;
    workers[wi].started_ns = clock_ns() + wait * 1000000;
    fire_event("BACKOFF", pi, wi, code);
}

fn on_exit(wi: i64) {
    if workers[wi].proc_id <= 0 { return; }
    drain(wi);
    let code = proc_wait(workers[wi].proc_id) as i64;
    proc_close(workers[wi].proc_id);
    workers[wi].proc_id = -1;
    workers[wi].last_exit = code;
    let pi = workers[wi].prog;
    if workers[wi].stop_intent {
        workers[wi].stop_intent = false;
        workers[wi].state = ST_STOPPED;
        workers[wi].healthy = false;
        var cwd: u8[>..] = [];
        program_cwd(pi, cwd);
        if programs[pi].post_stop.n > 0 { run_line(str_get(programs[pi].post_stop), cwd, "", 5000); }
        fire_event("STOPPED", pi, wi, code);
        return;
    }
    schedule_restart(wi, code);
}

fn build_argv(wi: i64, argv: u8[>..]&) -> bool {
    let pi = workers[wi].prog;
    if programs[pi].command.n == 0 { return false; }
    argv.clear();
    append_cstr(argv, str_get(programs[pi].command));
    argv.append(str_get(programs[pi].args_nul));
    finish_argv(argv);
    return true;
}

fn build_env(wi: i64, envb: u8[>..]&) {
    let pi = workers[wi].prog;
    envb.clear();
    envb.append(str_get(programs[pi].env_nul));
    envb.append("KPM_PROGRAM=");
    envb.append(str_get(programs[pi].name));
    envb.push(0);
    envb.append("KPM_PROCESS_NAME=");
    envb.append(str_get(workers[wi].name));
    envb.push(0);
    envb.append("KPM_PROCESS_NUM=");
    envb.append(str(workers[wi].num));
    envb.push(0);
    envb.append("KPM_PROCESS_TOTAL=");
    envb.append(str(programs[pi].numprocs));
    envb.push(0);
}

fn ensure_workers(pi: i64) {
    var have = 0;
    for i in workers.len {
        if !workers[i].removed && workers[i].prog == pi { have += 1; }
    }
    let want = programs[pi].numprocs;
    while have < want {
        workers.push(blank_worker());
        let wi = workers.len - 1;
        workers[wi].prog = pi;
        workers[wi].num = have;
        render_proc_name(pi, have, want, workers[wi].name);
        assign_log_path(wi);
        have += 1;
    }
}

fn name_taken(name: u8[:], self_wi: i64) -> bool {
    for i in workers.len {
        if i == self_wi || workers[i].removed { continue; }
        if str_eq(workers[i].name, name) { return true; }
    }
    return false;
}

fn program_up(pi: i64) -> bool {
    var any = false;
    for i in workers.len {
        if workers[i].removed || workers[i].prog != pi { continue; }
        any = true;
        let s = workers[i].state;
        // STARTING has not yet survived startsecs, so it does not satisfy depends_on.
        if s != ST_RUNNING && s != ST_HEALTHY { return false; }
    }
    return any;
}

fn program_starting(pi: i64) -> bool {
    for i in workers.len {
        if workers[i].removed || workers[i].prog != pi { continue; }
        if workers[i].state == ST_STARTING { return true; }
    }
    return false;
}

fn deps_ready(pi: i64) -> bool {
    var d = 0;
    while d < programs[pi].ndeps {
        var nm: u8[>..] = [];
        if !nth_cstr(str_get(programs[pi].deps_nul), d, nm) { return false; }
        let di = find_program(nm);
        if di < 0 || !program_up(di) { return false; }
        d += 1;
    }
    return true;
}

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

fn await_deps(pi: i64) -> bool {
    if programs[pi].ndeps == 0 || deps_ready(pi) { return true; }
    var max_secs: i64 = 1;
    var d = 0;
    while d < programs[pi].ndeps {
        var nm: u8[>..] = [];
        if !nth_cstr(str_get(programs[pi].deps_nul), d, nm) { return false; }
        let di = find_program(nm);
        if di >= 0 {
            let s = programs[di].startsecs + 2;
            if s > max_secs { max_secs = s; }
        }
        d += 1;
    }
    let deadline = clock_ns() + max_secs * 1000000000;
    loop {
        if deps_ready(pi) { return true; }
        if !deps_pending(pi) { return false; }
        if clock_ns() >= deadline { return false; }
        tick();
        sleep_ms(20);
    }
}

fn launch(wi: i64, reset: bool) -> bool {
    let pi = workers[wi].prog;
    let s = workers[wi].state;
    if workers[wi].proc_id > 0 && (s == ST_STARTING || s == ST_RUNNING || s == ST_HEALTHY || s == ST_STOPPING) {
        return true;
    }
    if reset {
        workers[wi].restarts = 0;
        workers[wi].flap_n = 0;
        var z = 0;
        while z < 8 { workers[wi].flap_ns[z] = 0; z += 1; }
        workers[wi].stop_intent = false;
        workers[wi].posted_start = false;
    }
    if name_taken(str_get(workers[wi].name), wi) {
        set_err(str("duplicate process name ", str_get(workers[wi].name)));
        workers[wi].state = ST_FATAL;
        return false;
    }
    var cwd: u8[>..] = [];
    program_cwd(pi, cwd);
    if programs[pi].pre_start.n > 0 {
        let code = run_line(str_get(programs[pi].pre_start), cwd, "", 5000);
        if code != 0 {
            set_err(str("pre_start failed for ", str_get(workers[wi].name)));
            schedule_restart(wi, code);
            return false;
        }
    }
    var argv: u8[>..] = [];
    var envb: u8[>..] = [];
    if !build_argv(wi, argv) {
        set_err(str("missing command for ", str_get(workers[wi].name)));
        workers[wi].state = ST_FATAL;
        return false;
    }
    build_env(wi, envb);
    let id = proc_spawn_ex(argv, cwd, envb, true, "", true, true);
    if id <= 0 {
        set_err(str("spawn failed for ", str_get(workers[wi].name)));
        workers[wi].state = ST_FATAL;
        fire_event("FATAL", pi, wi, -1);
        return false;
    }
    workers[wi].proc_id = id;
    workers[wi].started_ns = clock_ns();
    workers[wi].healthy = false;
    workers[wi].state = ST_STARTING;
    fire_event("STARTING", pi, wi, 0);
    let mask = proc_poll(id, 50);
    drain(wi);
    if (mask & 4) != 0 {
        on_exit(wi);
        return true;
    }
    if programs[pi].startsecs <= 0 {
        workers[wi].state = ST_RUNNING;
        fire_event("RUNNING", pi, wi, 0);
        if !workers[wi].posted_start && programs[pi].post_start.n > 0 {
            workers[wi].posted_start = true;
            run_line(str_get(programs[pi].post_start), cwd, "", 5000);
        } else { workers[wi].posted_start = true; }
    }
    return true;
}

fn launch_program(pi: i64, reset: bool) -> bool {
    if pi < 0 || pi >= programs.len || programs[pi].removed {
        set_err("program is gone");
        return false;
    }
    if !await_deps(pi) {
        set_err(str("dependency of ", str_get(programs[pi].name), " is not running"));
        return false;
    }
    ensure_workers(pi);
    var ok = true;
    for wi in workers.len {
        if workers[wi].removed || workers[wi].prog != pi { continue; }
        if !launch(wi, reset) { ok = false; }
    }
    return ok;
}

fn request_stop(wi: i64) {
    workers[wi].stop_intent = true;
    if workers[wi].proc_id <= 0 {
        workers[wi].state = ST_STOPPED;
        workers[wi].stop_intent = false;
        workers[wi].healthy = false;
        return;
    }
    workers[wi].state = ST_STOPPING;
    workers[wi].stop_req_ns = clock_ns();
    proc_kill(workers[wi].proc_id, 15);
}

fn tick() {
    let now = clock_ns();
    for wi in workers.len {
        if workers[wi].removed { continue; }
        let pi = workers[wi].prog;
        if pi < 0 || pi >= programs.len { continue; }
        if workers[wi].proc_id > 0 {
            let mask = proc_poll(workers[wi].proc_id, 0);
            if (mask & 1) != 0 || (mask & 2) != 0 { drain(wi); }
            if (mask & 4) != 0 { on_exit(wi); continue; }
            if workers[wi].state == ST_STOPPING {
                let limit = programs[pi].stopsecs;
                if now - workers[wi].stop_req_ns >= limit * 1000000000 { proc_kill(workers[wi].proc_id, 9); }
            } else if workers[wi].state == ST_STARTING {
                if now - workers[wi].started_ns >= programs[pi].startsecs * 1000000000 && deps_ready(pi) {
                    workers[wi].state = ST_RUNNING;
                    fire_event("RUNNING", pi, wi, 0);
                    if !workers[wi].posted_start {
                        workers[wi].posted_start = true;
                        if programs[pi].post_start.n > 0 {
                            var cwd: u8[>..] = [];
                            program_cwd(pi, cwd);
                            run_line(str_get(programs[pi].post_start), cwd, "", 5000);
                        }
                    }
                }
            } else if (workers[wi].state == ST_RUNNING || workers[wi].state == ST_HEALTHY) && programs[pi].health_cmd.n > 0 && now >= workers[wi].next_health_ns {
                var every = programs[pi].health_every;
                if every < 1 { every = 1; }
                workers[wi].next_health_ns = now + every * 1000000000;
                var cwd: u8[>..] = [];
                program_cwd(pi, cwd);
                let code = run_line(str_get(programs[pi].health_cmd), cwd, "", 1000);
                if code == 0 {
                    let was = workers[wi].state;
                    workers[wi].state = ST_HEALTHY;
                    workers[wi].healthy = true;
                    if was != ST_HEALTHY { fire_event("HEALTHY", pi, wi, 0); }
                } else {
                    workers[wi].healthy = false;
                    if workers[wi].state == ST_HEALTHY { workers[wi].state = ST_RUNNING; }
                }
            }
        } else if workers[wi].state == ST_BACKOFF && now >= workers[wi].started_ns {
            if deps_ready(pi) { launch(wi, false); }
        } else if programs[pi].every_secs > 0 && (workers[wi].state == ST_STOPPED || workers[wi].state == ST_EXITED) && workers[wi].next_run_ns > 0 && now >= workers[wi].next_run_ns {
            if deps_ready(pi) { launch(wi, false); }
        }
    }
}

fn settle(ms: i64) {
    let start = clock_ns();
    while clock_ns() - start < ms * 1000000 {
        tick();
        sleep_ms(20);
    }
}

fn wait_program(pi: i64) {
    let start = clock_ns();
    var limit = programs[pi].stopsecs + 2;
    if limit < 1 { limit = 1; }
    loop {
        tick();
        var pending = false;
        for wi in workers.len {
            if workers[wi].removed || workers[wi].prog != pi { continue; }
            if workers[wi].proc_id > 0 { pending = true; }
        }
        if !pending { return; }
        if clock_ns() - start >= limit * 1000000000 {
            for wi in workers.len {
                if !workers[wi].removed && workers[wi].prog == pi && workers[wi].proc_id > 0 {
                    proc_kill(workers[wi].proc_id, 9);
                }
            }
            tick();
            return;
        }
        sleep_ms(20);
    }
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
    for i in workers.len {
        if !workers[i].removed && str_eq(workers[i].name, target) {
            seeds.clear();
            seeds.push(workers[i].prog);
            return true;
        }
    }
    err.append(str("unknown program ", target));
    return false;
}

fn do_start_target(target: u8[:]) -> bool {
    last_error.clear();
    var seeds: i64[>..<] = [];
    if !resolve_target(target, seeds, last_error) { return false; }
    var order: i64[>..<] = [];
    if !order_programs(seeds, false, order, last_error) { return false; }
    for n in order.len {
        if !launch_program(order[n], true) { return false; }
    }
    settle(200);
    return true;
}

fn do_start_autostart() -> bool {
    last_error.clear();
    var seeds: i64[>..<] = [];
    for i in programs.len {
        if !programs[i].removed && programs[i].autostart { seeds.push(i); }
    }
    if seeds.len == 0 { return true; }
    var order: i64[>..<] = [];
    if !order_programs(seeds, false, order, last_error) { return false; }
    var ok = true;
    for n in order.len {
        if !launch_program(order[n], true) { ok = false; }
    }
    settle(200);
    return ok;
}

fn do_stop_target(target: u8[:]) -> bool {
    last_error.clear();
    var seeds: i64[>..<] = [];
    if !resolve_target(target, seeds, last_error) { return false; }
    var order: i64[>..<] = [];
    if !order_programs(seeds, true, order, last_error) { return false; }
    var i = order.len;
    while i > 0 {
        i -= 1;
        let pi = order[i];
        ensure_workers(pi);
        for wi in workers.len {
            if !workers[wi].removed && workers[wi].prog == pi { request_stop(wi); }
        }
        wait_program(pi);
    }
    return true;
}

fn do_restart_target(target: u8[:]) -> bool {
    last_error.clear();
    var seeds: i64[>..<] = [];
    if !resolve_target(target, seeds, last_error) { return false; }
    var order: i64[>..<] = [];
    if !order_programs(seeds, true, order, last_error) { return false; }
    var i = order.len;
    while i > 0 {
        i -= 1;
        let pi = order[i];
        for wi in workers.len {
            if !workers[wi].removed && workers[wi].prog == pi { request_stop(wi); }
        }
        wait_program(pi);
    }
    for n in order.len {
        if !launch_program(order[n], true) { return false; }
    }
    settle(200);
    return true;
}

fn copy_worker(dst: Worker&, src: Worker&) {
    dst.prog = src.prog;
    dst.num = src.num;
    dst.name = src.name;
    dst.proc_id = src.proc_id;
    dst.state = src.state;
    dst.started_ns = src.started_ns;
    dst.stop_req_ns = src.stop_req_ns;
    dst.restarts = src.restarts;
    dst.last_exit = src.last_exit;
    dst.healthy = src.healthy;
    dst.stop_intent = src.stop_intent;
    dst.posted_start = src.posted_start;
    var z = 0;
    while z < 8 { dst.flap_ns[z] = src.flap_ns[z]; z += 1; }
    dst.flap_n = src.flap_n;
    dst.logmem = src.logmem;
    dst.log_path = src.log_path;
    dst.next_health_ns = src.next_health_ns;
    dst.next_run_ns = src.next_run_ns;
    dst.removed = src.removed;
}

fn compact_config() {
    var next: Program[>..<] = [];
    var map: i64[>..<] = [];
    for i in programs.len {
        if programs[i].removed { map.push(-1); continue; }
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
        if workers[wi].removed && workers[wi].proc_id <= 0 { continue; }
        kept.push(blank_worker());
        copy_worker(kept[kept.len - 1], workers[wi]);
    }
    workers.clear();
    for i in kept.len {
        workers.push(blank_worker());
        copy_worker(workers[workers.len - 1], kept[i]);
    }
}

fn do_remove_target(target: u8[:]) -> bool {
    if !do_stop_target(target) { return false; }
    var seeds: i64[>..<] = [];
    if !resolve_target(target, seeds, last_error) { return false; }
    var order: i64[>..<] = [];
    if !order_programs(seeds, true, order, last_error) { return false; }
    for n in order.len { programs[order[n]].removed = true; }
    for wi in workers.len {
        var gone = false;
        for n in order.len { if workers[wi].prog == order[n] { gone = true; } }
        if gone { workers[wi].removed = true; }
    }
    compact_config();
    if !save_config() {
        set_err("cannot save config");
        return false;
    }
    return true;
}

fn read_worker_text(wi: i64, out: u8[>..]&) {
    out.clear();
    if workers[wi].logmem.n > 0 { out.append(str_get(workers[wi].logmem)); return; }
    if workers[wi].log_path.n > 0 { read_file(str_get(workers[wi].log_path), out); }
}

fn any_live() -> bool {
    for i in workers.len {
        if workers[i].proc_id > 0 { return true; }
    }
    return false;
}

fn collect_logs(target: u8[:], tail: i64, out: u8[>..]&, err: u8[>..]&) -> bool {
    err.clear();
    out.clear();
    var matched = false;
    let as_prog = find_program(target);
    for wi in workers.len {
        if workers[wi].removed { continue; }
        var take = false;
        if str_eq(workers[wi].name, target) { take = true; }
        if as_prog >= 0 && workers[wi].prog == as_prog { take = true; }
        if !take { continue; }
        matched = true;
        var raw: u8[>..] = [];
        read_worker_text(wi, raw);
        var piece: u8[>..] = [];
        tail_text(raw, tail, piece);
        if out.len > 0 { out.append("\n"); }
        out.append("== ");
        out.append(str_get(workers[wi].name));
        out.append(" ==\n");
        out.append(piece);
    }
    if !matched {
        err.append(str("unknown program ", target));
        return false;
    }
    return true;
}
