// Plan and advance start, stop, restart, remove, and shutdown operations.

import std;
import os;
import shared.text;
import domain.catalog;
import application.supervisor;
import application.configuration;
import infrastructure.config.repository;
import infrastructure.posix.ffi;

namespace kpm;

struct ProcessAction {
    worker: i64 = -1,
    stop_at: i64 = -1,
    start_at: i64 = 0,
    scan: i64 = 0,
    step_deadline: i64 = 0,
    deadline: i64 = 0,
    issued: bool = false,
    remove: bool = false,
    shutdown: bool = false,
    autostart: bool = false,
    restart: bool = false,
    first_failure: u8[..384] = [],
}

fn prepare_action(action: ProcessAction&, stopping: i64[>..<]&, starting: i64[>..<]&,
                  cmd: u8[:], target: u8[:], cascade: bool, err: u8[>..]&) -> bool {
    action = ProcessAction {};
    stopping.clear();
    starting.clear();
    err.clear();
    var seeds: i64[>..<] = [];
    if cmd == "autostart" {
        action.autostart = true;
        for pi in programs.len {
            if !programs[pi].removed && programs[pi].autostart { seeds.push(pi); }
        }
        return order_programs(seeds, false, starting, err);
    }
    if !resolve_target(target, seeds, err) { return false; }
    action.worker = worker_target(target);
    if cmd == "start" { return order_programs(seeds, false, starting, err); }

    if action.worker >= 0 {
        if cmd == "remove" {
            err.append("remove requires a program or group; use stop for an individual process");
            return false;
        }
        stopping.push(workers[action.worker].prog);
    } else if !order_programs(seeds, true, stopping, err) { return false; }

    if cmd == "restart" {
        action.restart = true;
        for wi in workers.len { workers[wi].restart_hold = false; }
        if action.worker >= 0 {
            let wi = action.worker;
            let pi = workers[wi].prog;
            if workers[wi].num >= programs[pi].numprocs ||
               workers[wi].spec.numprocs != programs[pi].numprocs ||
               !str_eq_str(workers[wi].spec.process_name, programs[pi].process_name) ||
               !str_eq_str(workers[wi].spec.group, programs[pi].group) {
                err.append("restart the program to apply its pending instance layout");
                return false;
            }
        }
        var selected: bool[>..<] = [];
        selected.resize(programs.len, false);
        for pi in seeds { selected[pi] = true; }
        if action.worker < 0 {
            for wi in workers.len {
                if workers[wi].removed { continue; }
                let pi = workers[wi].prog;
                var explicit = false;
                for seed in seeds { if seed == pi { explicit = true; break; } }
                let intended = !workers[wi].paused &&
                    (workers[wi].proc_id > 0 || workers[wi].pre_task > 0 || workers[wi].state == ST_BACKOFF);
                if intended { selected[pi] = true; }
                if !explicit && !intended {
                    for downstream in stopping {
                        if downstream == pi { workers[wi].restart_hold = true; break; }
                    }
                }
            }
        }
        var restart: i64[>..<] = [];
        for pi in stopping {
            if selected[pi] { restart.push(pi); }
        }
        stopping.clear();
        for pi in restart { stopping.push(pi); }
        if !order_programs(restart, false, starting, err) { return false; }
    } else if cmd == "remove" {
        if stopping.len > seeds.len && !cascade {
            err.append("target has dependents; pass --cascade to remove them");
            return false;
        }
        for pi in stopping { programs[pi].removed = true; }
        if !save_config() {
            for pi in stopping { programs[pi].removed = false; }
            err.append("cannot save config");
            return false;
        }
        action.remove = true;
    } else if cmd == "shutdown" {
        action.shutdown = true;
        shutting_down = true;
        action.deadline = clock_ns() + cfg_shutdown * 1000000000;
        cancel_ota();
    }
    action.stop_at = stopping.len - 1;
    return true;
}

fn action_takes_worker(action: ProcessAction&, pi: i64, wi: i64) -> bool {
    if workers[wi].removed || workers[wi].prog != pi { return false; }
    if action.restart && workers[wi].restart_hold { return false; }
    if action.worker < 0 || workers[action.worker].prog != pi { return true; }
    return wi == action.worker;
}

fn reset_action_step(action: ProcessAction&) {
    action.issued = false;
    action.step_deadline = 0;
    action.scan = 0;
}

fn stop_action_step(action: ProcessAction&, pi: i64, now: i64, err: u8[>..]&) -> i64 {
    if !action.issued {
        var seconds: i64 = 2;
        for wi in workers.len {
            if !action_takes_worker(action, pi, wi) { continue; }
            seconds = max(seconds, workers[wi].spec.stopsecs + 2);
            request_stop(wi);
        }
        action.step_deadline = now + seconds * 1000000000;
        if action.shutdown { action.step_deadline = min(action.deadline, action.step_deadline); }
        action.issued = true;
    }
    var pending = false;
    for wi in workers.len {
        if !action_takes_worker(action, pi, wi) || workers[wi].proc_id <= 0 { continue; }
        pending = true;
        if now >= action.step_deadline { proc_kill(workers[wi].proc_id, 9); }
    }
    if !pending { return 1; }
    if now < action.step_deadline { return 0; }
    if action.remove { err.append("configuration saved; "); }
    err.append(str("processes still stopping for ", str_get(programs[pi].name)));
    return -1;
}

fn start_action_step(action: ProcessAction&, pi: i64, now: i64, err: u8[>..]&) -> i64 {
    if !action.issued {
        if !deps_ready(pi) {
            if action.step_deadline == 0 { action.step_deadline = now + dependency_wait_ns(pi); }
            if deps_pending(pi) && now < action.step_deadline { return 0; }
            err.append(str("dependency of ", str_get(programs[pi].name), " is not running"));
            return -1;
        }
        if action.worker < 0 || workers[action.worker].prog != pi { reconcile_workers(pi); }
        else if action.restart && workers[action.worker].spec.version != programs[pi].version {
            apply_worker_spec(action.worker, pi);
            assign_log_path(action.worker);
        }
        action.issued = true;
        action.step_deadline = now + 15000000000;
    }
    var launched: i64 = 0;
    while action.scan < workers.len && launched < 8 {
        let wi = action.scan;
        if action_takes_worker(action, pi, wi) && workers[wi].spec.pre_start.n > 0 &&
           workers[wi].proc_id <= 0 && workers[wi].pre_task <= 0 && !has_job_capacity() {
            if now >= action.step_deadline {
                err.append(str("job queue did not free space for ", str_get(programs[pi].name)));
                return -1;
            }
            return 0;
        }
        action.scan += 1;
        if !action_takes_worker(action, pi, wi) { continue; }
        launched += 1;
        if !launch(wi, true) {
            err.append(last_error);
            return -1;
        }
    }
    if action.scan < workers.len { return 0; }
    var pending = false;
    for wi in workers.len {
        if !action_takes_worker(action, pi, wi) { continue; }
        if workers[wi].launch_error != 0 {
            err.append(str(launch_reason(workers[wi].launch_error), " for ", str_get(workers[wi].name)));
            return -1;
        }
        if workers[wi].pre_task > 0 || workers[wi].launch_fd >= 0 { pending = true; }
    }
    if !pending { return 1; }
    if now < action.step_deadline { return 0; }
    err.append(str("process launch did not finish for ", str_get(programs[pi].name)));
    return -1;
}

fn outstanding_jobs() -> bool {
    for i in jobs.len { if jobs[i].proc > 0 { return true; } }
    return ota_proc > 0 || kpm_log_processed() < kpm_log_submitted();
}

fn force_shutdown() {
    for wi in workers.len {
        if workers[wi].proc_id > 0 || workers[wi].pre_task > 0 { request_stop(wi); }
        if workers[wi].proc_id > 0 { proc_kill(workers[wi].proc_id, 9); }
    }
    for i in jobs.len {
        if jobs[i].proc > 0 { proc_kill(jobs[i].proc, 9); }
    }
    cancel_ota();
}

// Returns zero while outstanding, one on completion, and -1 on failure.
fn advance_action(action: ProcessAction&, stopping: i64[:], starting: i64[:], err: u8[>..]&) -> i64 {
    return advance_action_at(action, stopping, starting, clock_ns(), err);
}

fn advance_action_at(action: ProcessAction&, stopping: i64[:], starting: i64[:], now: i64, err: u8[>..]&) -> i64 {
    if action.shutdown && now >= action.deadline && (any_live() || outstanding_jobs()) {
        force_shutdown();
        err.append("shutdown deadline reached; forced termination of remaining processes");
        return -1;
    }
    for steps in 16 {
        if action.stop_at >= 0 {
            let outcome = stop_action_step(action, stopping[action.stop_at], now, err);
            if outcome <= 0 {
                if outcome < 0 && action.shutdown { force_shutdown(); }
                return outcome;
            }
            action.stop_at -= 1;
            reset_action_step(action);
            continue;
        }
        if action.start_at < starting.len {
            let outcome = start_action_step(action, starting[action.start_at], now, err);
            if outcome == 0 || (outcome < 0 && !action.autostart) { return outcome; }
            if outcome < 0 {
                if action.first_failure.len == 0 { action.first_failure.append(err[..min(384, err.len)]); }
                err.clear();
            }
            action.start_at += 1;
            reset_action_step(action);
            continue;
        }
        if action.shutdown && (any_live() || outstanding_jobs()) { return 0; }
        if action.first_failure.len > 0 { err.append(action.first_failure); return -1; }
        return 1;
    }
    return 0;
}

fn run_action(cmd: u8[:], target: u8[:], cascade: bool = false) -> bool {
    var state = ProcessAction {};
    var stop: i64[>..<] = [];
    var start: i64[>..<] = [];
    var err: u8[>..] = [];
    if !prepare_action(state, stop, start, cmd, target, cascade, err) {
        set_err(err);
        return false;
    }
    loop {
        tick();
        let status = advance_action(state, stop, start, err);
        if status != 0 {
            if state.remove { compact_config(); }
            set_err(err);
            return status > 0;
        }
        sleep_ms(10);
    }
}

fn do_start_target(target: u8[:]) -> bool { return run_action("start", target); }
fn do_stop_target(target: u8[:]) -> bool { return run_action("stop", target); }
fn do_remove_target(target: u8[:], cascade: bool = false) -> bool { return run_action("remove", target, cascade); }
