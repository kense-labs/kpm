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

let AUTOSTART_BATCH: i64 = 8;
let AUTOSTART_IN_FLIGHT: i64 = 3 * AUTOSTART_BATCH;
let AUTOSTART_TIMEOUT_NS: i64 = 15000000000;

struct AutostartProgram {
    rank: i64 = -1,
    head: i64 = -1,
    cursor: i64 = -1,
    dependents: i64 = -1,
    unsettled_dependencies: i64 = 0,
    dependency_deadline: i64 = 0,
    deadline: i64 = 0,
    done: bool = false,
}

struct AutostartEdge {
    program: i64,
    next: i64,
}

root struct ProcessAction {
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
    steps: AutostartProgram[>..<] = [],
    next_worker: i64[>..<] = [],
    edges: AutostartEdge[>..<] = [],
    waiting: i64[>..<] = [],
    ready: i64[>..<] = [],
    active: i64[>..<] = [],
    failed_rank: i64 = -1,
    failure: u8[..384] = [],
}

fn clear_autostart(plan: ProcessAction&) {
    plan.steps = [];
    plan.next_worker = [];
    plan.edges = [];
    plan.waiting = [];
    plan.ready = [];
    plan.active = [];
    plan.failed_rank = -1;
    plan.failure.clear();
}

fn prepare_autostart(plan: ProcessAction&, order: i64[:]) {
    plan.steps.resize(programs.len, AutostartProgram {});
    plan.next_worker.resize(workers.len, -1);
    for rank in order.len {
        let pi = order[rank];
        plan.steps[pi].rank = rank;
        let count = programs[pi].ndeps;
        plan.steps[pi].unsettled_dependencies = count;
        if count == 0 { heap_push(plan.ready, pi) { a, b => program_before(a, b) }; }
        let names = str_get(programs[pi].deps_nul);
        var start = 0;
        for d in count {
            var end = start;
            while end < names.len && names[end] != 0 { end += 1; }
            // order_programs validated the names and included the prerequisite closure.
            let dep = find_program(names[start..end]);
            let edge = plan.edges.len;
            plan.edges.push(AutostartEdge { program: pi, next: plan.steps[dep].dependents });
            plan.steps[dep].dependents = edge;
            start = end + 1;
        }
    }
    // serve has already materialized the workers. The control loop defers
    // config edits while this action owns the launch plan.
    for reverse in workers.len {
        let wi = workers.len - 1 - reverse;
        let pi = workers[wi].prog;
        if workers[wi].removed || pi < 0 || plan.steps[pi].rank < 0 { continue; }
        plan.next_worker[wi] = plan.steps[pi].head;
        plan.steps[pi].head = wi;
        plan.steps[pi].cursor = wi;
    }
}

fn prepare_action(action: ProcessAction&, stopping: i64[>..<]&, starting: i64[>..<]&,
                  cmd: u8[:], target: u8[:], cascade: bool, err: u8[>..]&) -> bool {
    action.worker = -1;
    action.stop_at = -1;
    action.start_at = 0;
    action.deadline = 0;
    action.remove = false;
    action.shutdown = false;
    action.autostart = false;
    action.restart = false;
    reset_action_step(action);
    clear_autostart(action);
    stopping.clear();
    starting.clear();
    err.clear();
    var seeds: i64[>..<] = [];
    if cmd == "autostart" {
        action.autostart = true;
        for pi in programs.len {
            if !programs[pi].removed && programs[pi].autostart { seeds.push(pi); }
        }
        if !order_programs(seeds, false, starting, err) { return false; }
        prepare_autostart(action, starting);
        return true;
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

fn finish_autostart_program(plan: ProcessAction&, pi: i64, detail: u8[:]) {
    plan.steps[pi].done = true;
    let rank = plan.steps[pi].rank;
    if detail.len > 0 && (plan.failed_rank < 0 || rank < plan.failed_rank) {
        plan.failed_rank = rank;
        plan.failure.clear();
        plan.failure.append(detail[..min(384, detail.len)]);
    }
    var edge = plan.steps[pi].dependents;
    // Settled launch attempts make a dependent discoverable. Its actual
    // readiness is checked below and again at first admission.
    while edge >= 0 {
        let child = plan.edges[edge].program;
        plan.steps[child].unsettled_dependencies -= 1;
        if plan.steps[child].unsettled_dependencies == 0 { plan.waiting.push(child); }
        edge = plan.edges[edge].next;
    }
}

fn remove_autostart_slot(slots: i64[>..<]&, at: i64) {
    let last = slots.pop();
    if at < slots.len { slots[at] = last; }
}

fn autostart_pending(wi: i64) -> bool {
    return workers[wi].launch_fd >= 0 || workers[wi].pre_task > 0;
}

fn autostart_needs_job(wi: i64) -> bool {
    return workers[wi].spec.pre_start.n > 0 && workers[wi].proc_id <= 0 && workers[wi].pre_task <= 0;
}

fn advance_autostart(plan: ProcessAction&, now: i64, err: u8[>..]&) -> i64 {
    var current = 0;
    while current < plan.active.len {
        let pi = plan.active[current];
        if plan.steps[pi].done { remove_autostart_slot(plan.active, current); continue; }
        let remaining = plan.steps[pi].cursor;
        var pending = remaining >= 0;
        var wi = plan.steps[pi].head;
        var failure: i32 = 0;
        while wi >= 0 {
            if workers[wi].launch_error != 0 { failure = workers[wi].launch_error; break; }
            pending = pending || autostart_pending(wi);
            wi = plan.next_worker[wi];
        }
        if failure == 0 && pending && now < plan.steps[pi].deadline { current += 1; continue; }
        remove_autostart_slot(plan.active, current);
        if failure != 0 {
            finish_autostart_program(plan, pi, str(launch_reason(failure), " for ", str_get(workers[wi].name)));
        } else if remaining >= 0 && autostart_needs_job(remaining) && !has_job_capacity() {
            finish_autostart_program(plan, pi, str("job queue did not free space for ", str_get(programs[pi].name)));
        } else if pending {
            finish_autostart_program(plan, pi, str("process launch did not finish for ", str_get(programs[pi].name)));
        } else {
            finish_autostart_program(plan, pi, "");
        }
    }

    current = 0;
    while current < plan.waiting.len {
        let pi = plan.waiting[current];
        let ready = deps_ready(pi);
        if !ready {
            if plan.steps[pi].dependency_deadline == 0 {
                plan.steps[pi].dependency_deadline = now + dependency_wait_ns(pi);
            }
            if now < plan.steps[pi].dependency_deadline && deps_pending(pi) { current += 1; continue; }
        }
        remove_autostart_slot(plan.waiting, current);
        if ready { heap_push(plan.ready, pi) { a, b => program_before(a, b) }; }
        else { finish_autostart_program(plan, pi, str("dependency of ", str_get(programs[pi].name), " is not running")); }
    }

    if plan.ready.len > 0 {
        // Count once per launch pass so confirmations from the periodic
        // supervisor, failed steps, or event wakeups all share the same cap.
        var in_flight = 0;
        for wi in workers.len { if autostart_pending(wi) { in_flight += 1; } }
        var launched = 0;
        var inspected = 0;
        var deferred: i64[>..<] = [];
        while plan.ready.len > 0 && launched < AUTOSTART_BATCH && in_flight < AUTOSTART_IN_FLIGHT &&
              inspected < AUTOSTART_IN_FLIGHT {
            inspected += 1;
            let pi = heap_pop(plan.ready) { a, b => program_before(a, b) };
            if plan.steps[pi].done { continue; }
            if plan.steps[pi].deadline == 0 {
                if !deps_ready(pi) { plan.waiting.push(pi); continue; }
                plan.steps[pi].deadline = now + AUTOSTART_TIMEOUT_NS;
                plan.active.push(pi);
            }
            var wi = plan.steps[pi].cursor;
            while wi >= 0 && launched < AUTOSTART_BATCH && in_flight < AUTOSTART_IN_FLIGHT {
                if autostart_needs_job(wi) && !has_job_capacity() { break; }
                let was_pending = autostart_pending(wi);
                if !launch(wi, true) {
                    finish_autostart_program(plan, pi, last_error);
                    break;
                }
                if !was_pending && autostart_pending(wi) { in_flight += 1; }
                launched += 1;
                wi = plan.next_worker[wi];
                plan.steps[pi].cursor = wi;
            }
            if wi >= 0 && !plan.steps[pi].done { deferred.push(pi); }
        }
        for pi in deferred { heap_push(plan.ready, pi) { a, b => program_before(a, b) }; }
    }

    if plan.active.len > 0 || plan.ready.len > 0 || plan.waiting.len > 0 { return 0; }
    let failed = plan.failed_rank >= 0;
    if failed { err.append(plan.failure); }
    clear_autostart(plan);
    return if failed { -1 } else { 1 };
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
    if action.autostart { return advance_autostart(action, now, err); }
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
            if outcome <= 0 { return outcome; }
            action.start_at += 1;
            reset_action_step(action);
            continue;
        }
        if action.shutdown && (any_live() || outstanding_jobs()) { return 0; }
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
