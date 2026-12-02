// Drive the control loop and dispatch JSON commands and operation replies.

import std;
import os;
import json;
import net;
import shared.text;
import shared.json;
import domain.catalog;
import application.supervisor;
import application.lifecycle;
import application.configuration;
import adapters.control.endpoint;
import adapters.control.http;
import adapters.control.program_json;
import infrastructure.config.repository;
import infrastructure.config.supervisor_ini;
import infrastructure.logs.websocket;
import infrastructure.ota;
import infrastructure.posix.paths;
import infrastructure.posix.ffi;

namespace kpm;

var unix_listener: i64 = -1;
let CONTROL_CLIENT_LIMIT: i64 = 64;
let CONTROL_TIMEOUT_NS: i64 = 5000000000;
let SUPERVISION_TICK_NS: i64 = 10000000;

struct ControlPeer {
    sock: i64 = -1,
    rx: u64 = 0,
    tx: u64 = 0,
    line_end: i64 = -1,
    expires: i64 = 0,
    http: bool = false,
    deferred: bool = false,
    log_barrier: i64 = -1,
    websocket_program: i64 = -1,
}

var peers: ControlPeer[>..<] = [];
var ota_peer: i64 = -1;
var ota_operation_id: i64 = 0;
var action_peer: i64 = -1;
var action_id: i64 = 0;
var action_saved: bool = false;
var next_action_id: i64 = 1;
var action: ProcessAction = ProcessAction {};
var stopping: i64[>..<] = [];
var starting: i64[>..<] = [];
struct ActionResult { id: i64 = 0, ok: bool = false, detail: u8[..384] = [] }
var action_results: ActionResult[32] = [ActionResult {}; 32];
let LOOP_BOUNDS_MS: i64[8] = [10, 20, 40, 80, 160, 250, 500, 1000];
var loop_counts: i64[9] = [0; 9];
var loop_samples: i64 = 0;
var loop_last_ns: i64 = 0;
var loop_max_ms: i64 = 0;

fn sample_loop_delay() {
    let now = clock_ns();
    if loop_last_ns > 0 {
        let elapsed = (now - loop_last_ns + 999999) / 1000000;
        var bucket = 0;
        while bucket < LOOP_BOUNDS_MS.len && elapsed > LOOP_BOUNDS_MS[bucket] { bucket += 1; }
        loop_counts[bucket] += 1;
        loop_samples += 1;
        loop_max_ms = max(loop_max_ms, elapsed);
    }
    loop_last_ns = now;
}

fn loop_delay_p99() -> i64 {
    if loop_samples == 0 { return 0; }
    let percentile = loop_samples - loop_samples / 100;
    var count = 0;
    for i in LOOP_BOUNDS_MS.len {
        count += loop_counts[i];
        if count >= percentile { return LOOP_BOUNDS_MS[i]; }
    }
    return loop_max_ms;
}

fn reply_err(out: u8[>..]&, msg: u8[:]) {
    out.clear();
    out.append("{\"ok\":false,\"error\":");
    json_string(out, msg);
    out.append("}\n");
}

fn reply_ok(out: u8[>..]&) {
    out.clear();
    out.append("{\"ok\":true}\n");
}

fn reply_msg(out: u8[>..]&, msg: u8[:]) {
    out.clear();
    out.append("{\"ok\":true,\"message\":");
    json_string(out, msg);
    out.append("}\n");
}

fn drop_staged(staged: i64) {
    if staged >= 0 && staged == programs.len - 1 { programs.pop(); }
}

fn append_workers(out: u8[>..]&, target: u8[:]) {
    out.append("\"workers\":[");
    let program = if target.len == 0 { -1 } else { find_program(target) };
    var first = true;
    for wi in workers.len {
        if !worker_matches(wi, target, program) { continue; }
        if !first { out.push(','); }
        first = false;
        out.append("{\"name\":");
        json_string(out, str_get(workers[wi].name));
        out.append(",\"program\":");
        if workers[wi].prog >= 0 && workers[wi].prog < programs.len {
            json_string(out, str_get(programs[workers[wi].prog].name));
        } else { out.append("\"\""); }
        out.append(",\"state\":");
        json_string(out, state_name(workers[wi].state));
        out.append(",\"restarts\":");
        out.append(str(workers[wi].restarts));
        out.append(",\"exit\":");
        out.append(str(workers[wi].last_exit));
        out.append(",\"healthy\":");
        if workers[wi].healthy { out.append("true"); } else { out.append("false"); }
        out.append(",\"num\":");
        out.append(str(workers[wi].num));
        out.append(",\"user\":");
        json_string(out, str_get(workers[wi].spec.user_name));
        out.append(",\"program_id\":");
        out.append(str(workers[wi].spec.id));
        out.append(",\"config_version\":");
        out.append(str(workers[wi].spec.version));
        out.append(",\"desired_version\":");
        out.append(str(programs[workers[wi].prog].version));
        out.append(",\"paused\":");
        if workers[wi].paused { out.append("true"); } else { out.append("false"); }
        out.append(",\"log_write_errors\":");
        out.append(str(workers[wi].log.errors));
        out.append(",\"pid\":");
        out.append(str(workers[wi].os_pid));
        out.push('}');
    }
    out.push(']');
}

fn finish_bool(ok: bool, out: u8[>..]&) {
    if ok { reply_ok(out); }
    else if last_error.len > 0 { reply_err(out, last_error); }
    else { reply_err(out, "failed"); }
}

fn start_control_action(cmd: u8[:], target: u8[:], cascade: bool, peer: i64,
                        asynchronous: bool, out: u8[>..]&) {
    var err: u8[>..] = [];
    if !prepare_action(action, stopping, starting, cmd, target, cascade, err) {
        reply_err(out, err);
        return;
    }
    action_id = next_action_id;
    next_action_id += 1;
    action_saved = action.remove;
    action_peer = if asynchronous { -1 } else { peer };
    if asynchronous { reply_pending(out, action_id); }
    else if peer >= 0 {
        peers[peer].expires = clock_ns() + 65000000000;
    }
}

fn reply_pending(out: u8[>..]&, id: i64) {
    out.append("{\"ok\":true,\"operation\":");
    out.append(str(id));
    out.append(",\"state\":\"pending\"}\n");
}

fn record_operation(id: i64, ok: bool, detail: u8[:]) {
    let slot = id % action_results.len;
    if action_results[slot].id > id { return; }
    action_results[slot] = ActionResult { id: id, ok: ok };
    action_results[slot].detail.append(detail[..min(detail.len, 384)]);
}

fn finish_control_action(ok: bool, detail: u8[:]) {
    record_operation(action_id, ok, detail);
    var compact = action.remove;
    for wi in workers.len { if workers[wi].removed && workers[wi].proc_id <= 0 { compact = true; break; } }
    if compact { compact_config(); }
    if action_peer >= 0 {
        var response: u8[>..] = [];
        if action_saved && !ok {
            response.append("{\"ok\":false,\"saved\":true,\"error\":");
            json_string(response, detail);
            response.append("}\n");
        } else if ok { reply_ok(response); }
        else { reply_err(response, detail); }
        if !queue_peer_reply(action_peer, response) { close_peer(action_peer); }
    } else if !ok { dlog(detail); }
    if action.shutdown { want_run = false; }
    action_id = 0;
    action_peer = -1;
    action_saved = false;
}

fn pump_process_action() {
    if action_id <= 0 { return; }
    var err: u8[>..] = [];
    let result = advance_action(action, stopping, starting, err);
    if result != 0 { finish_control_action(result > 0, err); }
}

fn operation_reply(target: u8[:], out: u8[>..]&) {
    var id = next_action_id - 1;
    if target.len > 0 {
        let requested, ok = parse_i64(target);
        if !ok { reply_err(out, "invalid operation id"); return; }
        id = requested;
    }
    if id <= 0 { reply_err(out, "unknown operation"); return; }
    if id == action_id || id == ota_operation_id {
        reply_pending(out, id);
        return;
    }
    out.append("{\"ok\":true,\"operation\":");
    out.append(str(id));
    let slot = id % action_results.len;
    if action_results[slot].id != id { reply_err(out, "unknown operation"); return; }
    if action_results[slot].ok { out.append(",\"state\":\"succeeded\"}\n"); }
    else {
        out.append(",\"state\":\"failed\",\"error\":");
        json_string(out, action_results[slot].detail);
        out.append("}\n");
    }
}

fn handle_request(line: u8[:], out: u8[>..]&, peer: i64, roster: u8[>..]&) {
    out.clear();
    var cmd: u8[>..] = [];
    var token: u8[>..] = [];
    var target: u8[>..] = [];
    var source: u8[>..] = [];
    var tail: i64 = 100;
    var cascade = false;
    var replace = false;
    var patch = false;
    var asynchronous = false;
    var program_start = -1;
    var program_end = -1;
    var scratch: u8[>..] = [];
    var r = json::reader(line);
    json::each_member(r) { key =>
        if key == "cmd" { read_buf(r, cmd, scratch); }
        else if key == "token" { read_buf(r, token, scratch); }
        else if key == "target" { read_buf(r, target, scratch); }
        else if key == "source" { read_buf(r, source, scratch); }
        else if key == "tail" { tail = json::read_int(r); }
        else if key == "cascade" { cascade = json::read_bool(r); }
        else if key == "replace" { replace = json::read_bool(r); }
        else if key == "patch" { patch = json::read_bool(r); }
        else if key == "async" { asynchronous = json::read_bool(r); }
        else if key == "program" {
            if program_start >= 0 { json::fail(r, "duplicate program field"); }
            else {
                program_start = r.pos;
                json::skip(r);
                program_end = r.pos;
            }
        } else { json::skip(r); }
    };
    if !json::finish(r) {
        let msg = json::message(r);
        reply_err(out, msg);
        return;
    }
    if cmd == "hello" { reply_msg(out, instance_id); return; }
    if cfg_token.len > 0 && cfg_token[..] != token[..] {
        reply_err(out, "unauthorized");
        return;
    }
    let lifecycle = cmd == "start" || cmd == "stop" || cmd == "restart" || cmd == "remove";
    let edit = cmd == "add" || cmd == "update" || cmd == "import" || cmd == "reload";
    if shutting_down && (lifecycle || edit || cmd == "ota" || cmd == "shutdown") {
        reply_err(out, "daemon is shutting down");
        return;
    }
    if action_id > 0 && (lifecycle || edit) {
        peers[peer].deferred = true;
        peers[peer].expires = clock_ns() + 65000000000;
        return;
    }
    if lifecycle || edit || cmd == "shutdown" { roster.clear(); }
    if lifecycle {
        start_control_action(cmd, target, cascade, peer, asynchronous, out);
        return;
    }
    if cmd == "shutdown" {
        if action_id > 0 { finish_control_action(false, "operation interrupted by shutdown"); }
        start_control_action(cmd, "all", false, peer, asynchronous, out);
        return;
    }
    if cmd == "operation" { operation_reply(target, out); return; }
    var staged = -1;
    let arena_mark = text.len;
    if program_start >= 0 && (cmd == "add" || cmd == "update") {
        let dest = if cmd == "update" { find_program(target) } else { -1 };
        if cmd == "update" && dest < 0 {
            reply_err(out, str("unknown program ", target));
            return;
        }
        programs.push(blank_program());
        staged = programs.len - 1;
        if dest >= 0 && patch { copy_program(programs[staged], programs[dest]); }
        var spec = json::reader(line[program_start..program_end]);
        fill_program(spec, staged, dest >= 0 && patch);
        if !json::finish(spec) {
            let msg = json::message(spec);
            drop_staged(staged);
            text.resize(arena_mark);
            reply_err(out, msg);
            return;
        }
    }
    if cmd == "list" || cmd == "info" {
        if cmd == "list" || target.len == 0 {
            if roster.len == 0 {
                roster.append("{\"ok\":true,");
                append_workers(roster, "");
                roster.append("}\n");
            }
            out.append(roster);
        } else {
            var seeds: i64[>..<] = [];
            var err: u8[>..] = [];
            if !resolve_target(target, seeds, err) {
                reply_err(out, err);
                return;
            }
            out.append("{\"ok\":true,");
            append_workers(out, target);
            out.append("}\n");
        }
        return;
    }
    if cmd == "status" {
        drop_staged(staged);
        out.append("{\"ok\":true,\"pid\":");
        out.append(str(getpid()));
        out.append(",\"port\":");
        out.append(str(listen_port));
        out.append(",\"programs\":");
        out.append(str(count_live_programs()));
        out.append(",\"workers\":");
        var n = 0;
        for wi in workers.len { if worker_matches(wi, "", -1) { n += 1; } }
        out.append(str(n));
        out.append(",\"version\":");
        json_string(out, VERSION);
        out.append(",\"dropped_log_subscribers\":");
        out.append(str(dropped_log_subs));
        var log_stats: i64[3] = [0; 3];
        kpm_log_stats(log_stats);
        out.append(",\"log_disk_errors\":");
        out.append(str(log_stats[0]));
        out.append(",\"log_queue_high_water_bytes\":");
        out.append(str(log_stats[1]));
        out.append(",\"log_queue_rejected_bytes\":");
        out.append(str(log_stats[2]));
        out.append(",\"process_events\":");
        if track_process_events && kpm_proc_events_fd() >= 0 { out.append("true"); }
        else { out.append("false"); }
        out.append(",\"operation\":");
        out.append(str(action_id));
        out.append(",\"ota_operation\":");
        out.append(str(ota_operation_id));
        out.append(",\"tick_delay_p99_ms\":");
        out.append(str(loop_delay_p99()));
        out.append(",\"tick_delay_max_ms\":");
        out.append(str(loop_max_ms));
        out.append("}\n");
        return;
    }
    if cmd == "logs" {
        if target.len == 0 { reply_err(out, "missing log target"); return; }
        if peers[peer].log_barrier < 0 { peers[peer].log_barrier = kpm_log_submitted(); }
        if kpm_log_processed() < peers[peer].log_barrier {
            peers[peer].deferred = true;
            return;
        }
        var body: u8[>..] = [];
        if !collect_logs(target, tail, body, last_error) {
            reply_err(out, last_error);
            return;
        }
        out.append("{\"ok\":true,\"text\":");
        json_log_string(out, body);
        out.append("}\n");
        return;
    }
    if cmd == "add" {
        if staged < 0 { reply_err(out, "missing program"); return; }
        if !validate_programs(last_error) {
            let msg = last_error[..];
            var err: u8[>..] = [];
            err.append(msg);
            drop_staged(staged);
            text.resize(arena_mark);
            reply_err(out, err);
            return;
        }
        if !save_config() {
            drop_staged(staged);
            text.resize(arena_mark);
            reply_err(out, "cannot save config");
            return;
        }
        ensure_workers(staged);
        arm_intervals();
        if programs[staged].autostart {
            start_control_action("start", str_get(programs[staged].name), false, peer, asynchronous, out);
            if action_id > 0 { action_saved = true; }
            return;
        }
        reply_ok(out);
        return;
    }
    if cmd == "update" {
        if staged < 0 { reply_err(out, "missing program"); return; }
        let dest = find_program(target);
        if dest < 0 || dest == staged {
            drop_staged(staged);
            text.resize(arena_mark);
            reply_err(out, str("unknown program ", target));
            return;
        }
        var backup = blank_program();
        copy_program(backup, programs[dest]);
        copy_program(programs[dest], programs[staged]);
        programs[dest].name = backup.name;
        programs[dest].id = backup.id;
        programs[dest].version = backup.version + 1;
        // Hide the staged copy before the duplicate-name check. It still
        // carries the same name as dest.
        programs[staged].removed = true;
        if !validate_programs(last_error) {
            copy_program(programs[dest], backup);
            var err: u8[>..] = [];
            err.append(last_error);
            drop_staged(staged);
            text.resize(arena_mark);
            reply_err(out, err);
            return;
        }
        if !save_config() {
            copy_program(programs[dest], backup);
            drop_staged(staged);
            text.resize(arena_mark);
            reply_err(out, "cannot save config");
            return;
        }
        drop_staged(staged);
        reply_msg(out, "saved; restart to apply");
        return;
    }
    if cmd == "import" {
        var previous: Program[>..<] = [];
        for pi in programs.len { previous.push(programs[pi]); }
        var err: u8[>..] = [];
        let n = import_ini_text(source, replace, err);
        if n < 0 || !save_config() {
            programs.clear();
            for pi in previous.len { programs.push(previous[pi]); }
            text.resize(arena_mark);
            if err.len == 0 { err.append("cannot save config"); }
            reply_err(out, err);
            return;
        }
        materialize_stopped();
        arm_intervals();
        reply_msg(out, str("imported ", n, " programs; restart existing programs to apply"));
        return;
    }
    if cmd == "reload" {
        if any_live() { reply_err(out, "busy"); return; }
        var err: u8[>..] = [];
        if reload_config(err) { reply_ok(out); }
        else { reply_err(out, err); }
        return;
    }
    if cmd == "ota" {
        if !start_ota(target, last_error) {
            reply_err(out, last_error);
            return;
        }
        ota_operation_id = next_action_id;
        next_action_id += 1;
        if asynchronous { reply_pending(out, ota_operation_id); }
        else {
            ota_peer = peer;
            peers[peer].expires = clock_ns() + 30000000000;
        }
        return;
    }
    drop_staged(staged);
    reply_err(out, "unknown command");
}

fn close_peer(i: i64) {
    if ota_peer == i { ota_peer = -1; }
    if action_peer == i { action_peer = -1; }
    if peers[i].sock > 0 { net::close(peers[i].sock); }
    kpm_buffer_free(peers[i].rx);
    kpm_buffer_free(peers[i].tx);
    peers[i] = ControlPeer {};
}

fn queue_peer_reply(i: i64, response: u8[:]) -> bool {
    peers[i].tx = kpm_buffer_new();
    peers[i].expires = clock_ns() + CONTROL_TIMEOUT_NS;
    if response.len > MAX_REPLY_LINE {
        var err: u8[>..] = [];
        reply_err(err, "response exceeds the control reply limit");
        return kpm_buffer_append(peers[i].tx, err, MAX_REPLY_LINE);
    }
    return kpm_buffer_append(peers[i].tx, response, MAX_REPLY_LINE);
}

fn pump_ota_reply() {
    if ota_proc <= 0 { return; }
    let outcome = poll_ota(last_error);
    if outcome == 0 { return; }
    record_operation(ota_operation_id, outcome > 0, if outcome > 0 { "" } else { last_error[..] });
    ota_operation_id = 0;
    if ota_peer < 0 { return; }
    let peer = ota_peer;
    ota_peer = -1;
    var response: u8[>..] = [];
    finish_bool(outcome > 0, response);
    if !queue_peer_reply(peer, response) { close_peer(peer); }
}

fn accept_peers(listener: i64) {
    for n in 8 {
        let sock = net::accept(listener, 0);
        if sock <= 0 { break; }
        var slot = -1;
        for i in peers.len {
            if peers[i].sock <= 0 { slot = i; break; }
        }
        if slot < 0 && peers.len < CONTROL_CLIENT_LIMIT {
            slot = peers.len;
            peers.push(ControlPeer {});
        }
        if slot < 0 { net::close(sock); continue; }
        // A slow receiver must never block the supervision loop.
        if !kpm_set_nonblock(sock) { net::close(sock); continue; }
        let rx = kpm_buffer_new();
        if rx == 0 { net::close(sock); continue; }
        peers[slot].sock = sock;
        peers[slot].rx = rx;
        peers[slot].expires = clock_ns() + CONTROL_TIMEOUT_NS;
    }
}

fn read_peer(i: i64, roster: u8[>..]&) -> bool {
    let sock = peers[i].sock;
    let rx = peers[i].rx;
    if peers[i].deferred {
        if peers[i].log_barrier >= 0 {
            if kpm_log_processed() < peers[i].log_barrier { return true; }
        } else if action_id > 0 { return true; }
        peers[i].deferred = false;
    } else {
        var incoming: u8[>..] = [];
        let before = kpm_buffer_size(rx);
        let n = net::read_some(sock, incoming, 8192);
        if n == -2 { return true; }
        if n <= 0 || !kpm_buffer_append(rx, incoming, MAX_CONTROL_LINE) { return false; }
        if peers[i].line_end < 0 {
            for at in incoming.len {
                if incoming[at] == '\n' { peers[i].line_end = before + at; break; }
            }
            if peers[i].line_end < 0 { return true; }
            var method: u8[4] = [0; 4];
            peers[i].http = kpm_buffer_copy(rx, 0, method) == 4 && method[..] == "GET ";
        }
    }
    let size = kpm_buffer_size(rx);
    if peers[i].http && size > HTTP_HEADER_LIMIT { return false; }
    var request: u8[>..] = [];
    request.resize(size, 0);
    if kpm_buffer_copy(rx, 0, request[..]) != size { return false; }
    if peers[i].http && !blank_headers(request) { return true; }
    var end = peers[i].line_end;
    if end > 0 && request[end - 1] == '\r' { end -= 1; }
    if end == 0 { return false; }
    var response: u8[>..] = [];
    if peers[i].http {
        peers[i].websocket_program = handle_http(request[..end], request[peers[i].line_end + 1..], response);
    } else { handle_request(request[..end], response, i, roster); }
    if peers[i].deferred { return true; }
    kpm_buffer_free(rx);
    peers[i].rx = 0;
    return response.len == 0 || queue_peer_reply(i, response);
}

fn write_peer(i: i64) -> bool {
    var bytes: u8[32768] = [0; 32768];
    let buf = peers[i].tx;
    let send = kpm_buffer_copy(buf, 0, bytes);
    if send == 0 { return false; }
    let n = net::write_some(peers[i].sock, bytes[..send]);
    if n < 0 { return false; }
    if n == 0 { return true; }
    kpm_buffer_consume(buf, n);
    if kpm_buffer_size(buf) > 0 { return true; }
    if peers[i].websocket_program >= 0 {
        for pi in programs.len {
            if !programs[pi].removed && programs[pi].id == peers[i].websocket_program {
                let sock = peers[i].sock;
                peers[i].sock = -1;
                log_subscribe(sock, programs[pi].id);
                break;
            }
        }
    }
    return false;
}

fn pump_control(listener: i64, supervision_due: bool, event_progress: bool, roster: u8[>..]&) {
    if want_run {
        if unix_listener > 0 { accept_peers(unix_listener); }
        accept_peers(listener);
    }
    if supervision_due || event_progress {
        pump_ota_reply();
        pump_process_action();
    }
    let now = clock_ns();
    for i in peers.len {
        if peers[i].sock <= 0 { continue; }
        if now >= peers[i].expires {
            close_peer(i);
            continue;
        }
        if peers[i].rx != 0 && want_run && !read_peer(i, roster) {
            close_peer(i);
            continue;
        }
        if peers[i].tx != 0 && !write_peer(i) { close_peer(i); }
    }
    pump_log_subs();
}

root struct LaunchWait {
    indices: i64[>..<] = [],
    fds: i64[>..<] = [],
    ready: i64[>..<] = [],
    process_ready: bool = false,
}

fn advance_ready_launches(waiting: LaunchWait&, now: i64) -> bool {
    var progressed = false;
    for i in waiting.ready.len {
        if waiting.ready[i] == 0 { continue; }
        let wi = waiting.indices[i];
        if wi >= workers.len || workers[wi].proc_id <= 0 ||
            workers[wi].launch_fd != waiting.fds[i] as i32 { continue; }
        advance_launch_event(wi, now);
        progressed = true;
    }
    return progressed;
}

fn wait_control(listener: i64, process_fd: i32, deadline: i64, waiting: LaunchWait&) {
    waiting.indices.clear();
    waiting.fds.clear();
    waiting.ready.clear();
    waiting.process_ready = false;
    var readable: i64[2 + CONTROL_CLIENT_LIMIT + LOG_SUB_LIMIT] = [0; 2 + CONTROL_CLIENT_LIMIT + LOG_SUB_LIMIT];
    var writable: i64[CONTROL_CLIENT_LIMIT + LOG_SUB_LIMIT] = [0; CONTROL_CLIENT_LIMIT + LOG_SUB_LIMIT];
    var reads = 0;
    var writes = 0;
    readable[reads] = listener;
    reads += 1;
    if unix_listener > 0 {
        readable[reads] = unix_listener;
        reads += 1;
    }
    for i in peers.len {
        if peers[i].sock <= 0 { continue; }
        if peers[i].rx != 0 && !peers[i].deferred {
            readable[reads] = peers[i].sock;
            reads += 1;
        }
        if peers[i].tx != 0 {
            writable[writes] = peers[i].sock;
            writes += 1;
        }
    }
    for i in log_subs.len {
        if log_subs[i].sock <= 0 { continue; }
        if !log_subs[i].closing {
            readable[reads] = log_subs[i].sock;
            reads += 1;
        }
        if kpm_buffer_size(log_subs[i].send) > 0 {
            writable[writes] = log_subs[i].sock;
            writes += 1;
        }
    }
    if action_id > 0 && !shutting_down {
        for wi in workers.len {
            if workers[wi].proc_id > 0 && workers[wi].launch_fd >= 0 {
                waiting.indices.push(wi);
                waiting.fds.push(workers[wi].launch_fd);
                waiting.ready.push(0);
            }
        }
    }
    let remaining = deadline - clock_ns();
    if remaining <= 0 {
        // An overdue maintenance pass must still give the nonblocking
        // process queue a chance to report output and exits next iteration.
        waiting.process_ready = process_fd >= 0;
        return;
    }
    let timeout_ms = (remaining + 999999) / 1000000;
    let ready = kpm_wait_control(readable[..reads], writable[..writes], waiting.fds[..],
                                 waiting.ready[..], process_fd, timeout_ms as i32);
    if ready < 0 {
        sleep_ms(timeout_ms);
    }
    waiting.process_ready = process_fd >= 0 && ready != 0;
}

fn open_unix_listener() -> i64 {
    var path: u8[>..] = [];
    run_path("k.sock", path);
    let listener = kpm_listen_unix(path);
    if listener <= 0 { dlog("could not open the Unix control socket"); }
    return listener;
}

fn close_unix_listener() {
    if unix_listener <= 0 { return; }
    net::close(unix_listener);
    unix_listener = -1;
    var path: u8[>..] = [];
    run_path("k.sock", path);
    delete_file(path);
}

fn serve() -> i64 {
    if !chdir(root_dir) {
        write_stderr("kpm: cannot enter the root directory\n");
        return 1;
    }
    var run: u8[>..] = [];
    path_join(run, root_dir, "run");
    if !mkdir_p(run) {
        write_stderr("kpm: cannot create the run directory\n");
        return 1;
    }
    var logs: u8[>..] = [];
    resolve_path(cfg_log_dir, logs);
    if logs.len > 0 && !mkdir_p(logs) {
        write_stderr("kpm: cannot create the log directory\n");
        return 1;
    }
    if !loopback_host(cfg_host) && cfg_token.len == 0 {
        write_stderr("kpm: a token is required for non-loopback control\n");
        return 1;
    }
    let listener = net::listen_tcp(cfg_host, cfg_port as i32);
    if listener <= 0 || !kpm_set_nonblock(listener) {
        if listener > 0 { net::close(listener); }
        write_stderr("kpm: cannot listen\n");
        return 1;
    }
    listen_port = net::local_port(listener);
    if !publish_instance() {
        clear_run_files();
        net::close(listener);
        write_stderr("kpm: cannot publish the daemon endpoint\n");
        return 1;
    }
    unix_listener = open_unix_listener();
    var msg: u8[>..] = [];
    msg.append("listening on ");
    msg.append(cfg_host);
    msg.push(':');
    msg.append(str(listen_port));
    dlog(msg);
    write_stdout("kpm: ");
    write_stdout(msg);
    write_stdout("\n");
    flush_stdout();
    install_cancel_handlers();
    var process_poll: u8[>..] = [];
    track_process_events = !(env("KPM_PROCESS_POLL", process_poll) && process_poll[..] == "1") &&
                           kpm_proc_events_fd() >= 0;
    defer kpm_proc_events_close();
    materialize_stopped();
    lifecycle_trace("workers-materialized");
    arm_intervals();
    var initial: u8[>..] = [];
    start_control_action("autostart", "", false, -1, false, initial);
    lifecycle_trace("plan-built");
    if initial.len > 0 { dlog(initial); }
    var next_tick = 0;
    var waiting = LaunchWait {};
    // Serialize the full roster once between worker polls or edits.
    var roster: u8[>..] = [];
    while want_run {
        if is_cancelled() && !shutting_down {
            roster.clear();
            if action_id > 0 { finish_control_action(false, "operation interrupted by shutdown"); }
            initial.clear();
            start_control_action("shutdown", "all", false, -1, false, initial);
            if initial.len > 0 { dlog(initial); want_run = false; }
        }
        let now = clock_ns();
        var process_fd: i32 = if track_process_events { kpm_proc_events_fd() } else { -1 };
        var resumed = false;
        if waiting.process_ready && process_fd >= 0 {
            let events = consume_process_events(now);
            if events < 0 {
                process_fd = -1;
                next_tick = 0;
            } else if events > 0 {
                roster.clear();
                resumed = true;
            }
        }
        let supervision_due = now >= next_tick;
        if supervision_due {
            roster.clear();
            sample_loop_delay();
            tick(process_fd < 0);
            next_tick = now + SUPERVISION_TICK_NS;
        } else if !shutting_down && advance_ready_launches(waiting, now) {
            roster.clear();
            resumed = true;
        }
        pump_control(listener, supervision_due, resumed, roster);
        if action_id == 0 { collect_config_text(); }
        if want_run { wait_control(listener, process_fd, next_tick, waiting); }
    }
    for i in peers.len { close_peer(i); }
    peers.clear();
    cancel_ota();
    if ota_proc > 0 { poll_ota(last_error); }
    if !shutting_down { force_shutdown(); }
    close_log_subs();
    close_unix_listener();
    net::close(listener);
    clear_run_files();
    return 0;
}
