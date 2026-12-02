// Newline-delimited JSON over TCP. One request, one response, then the socket closes.

import std;
import os;
import json;
import net;
import .util;
import .model;
import .engine;
import .sha1;
import .native;
import .actions;

namespace kpm;

let VERSION: const u8[:] = "0.1.0";
let MAX_CONTROL_LINE: i64 = 1048576;
let MAX_REPLY_LINE: i64 = 16777216;
var unix_listener: i64 = -1;
var instance_id: u8[>..] = [];
let CONTROL_CLIENT_LIMIT: i64 = 64;
let CONTROL_TIMEOUT_NS: i64 = 5000000000;
let HTTP_HEADER_LIMIT: i64 = 65536;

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
    let program = find_program(target);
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
        out.append(str(workers[wi].log_errors));
        out.append(",\"pid\":");
        out.append(str(workers[wi].os_pid));
        out.push('}');
    }
    out.push(']');
}

fn count_live_programs() -> i64 {
    var n = 0;
    for i in programs.len { if !programs[i].removed { n += 1; } }
    return n;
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

fn reload_config(err: u8[>..]&) -> bool {
    var body: u8[>..] = [];
    if !read_config_file(body, err) { return false; }
    if cfg_source_loaded && cfg_source[..] == body[..] { return true; }
    var previous: Program[>..<] = [];
    var previous_hooks: Hook[>..<] = [];
    for pi in programs.len { previous.push(programs[pi]); }
    for hi in hooks.len { previous_hooks.push(hooks[hi]); }
    var host: u8[>..] = [];
    var token: u8[>..] = [];
    var log_dir: u8[>..] = [];
    var source: u8[>..] = [];
    host.append(cfg_host);
    token.append(cfg_token);
    log_dir.append(cfg_log_dir);
    source.append(cfg_source);
    let source_loaded = cfg_source_loaded;
    let port = cfg_port;
    let bound_port = listen_port;
    let shutdown = cfg_shutdown;
    let flap_window = cfg_flap_window;
    let flap_threshold = cfg_flap_threshold;
    let arena_mark = text.len;
    reset_config(true);
    var ok = parse_config_text(body, err);
    if ok && (cfg_host[..] != host[..] || cfg_port != port) {
        buf_set(err, "listen address changed; restart the daemon to apply");
        ok = false;
    }
    if ok && !loopback_host(cfg_host) && cfg_token.len == 0 {
        buf_set(err, "a token is required for non-loopback control");
        ok = false;
    }
    listen_port = bound_port;
    if !ok {
        programs.clear();
        for pi in previous.len { programs.push(previous[pi]); }
        rebuild_program_index();
        hooks.clear();
        for hi in previous_hooks.len { hooks.push(previous_hooks[hi]); }
        text.resize(arena_mark);
        buf_set(cfg_host, host);
        buf_set(cfg_token, token);
        buf_set(cfg_log_dir, log_dir);
        buf_set(cfg_source, source);
        cfg_source_loaded = source_loaded;
        cfg_port = port;
        cfg_shutdown = shutdown;
        cfg_flap_window = flap_window;
        cfg_flap_threshold = flap_threshold;
        return false;
    }
    for old in previous.len {
        let pi = find_program(str_get(previous[old].name));
        if pi < 0 || previous[old].removed { continue; }
        programs[pi].id = previous[old].id;
        programs[pi].version = previous[old].version + 1;
    }
    for wi in workers.len {
        let old = workers[wi].prog;
        workers[wi].prog = if old >= 0 && old < previous.len {
            find_program(str_get(previous[old].name))
        } else { -1 };
    }
    compact_config();
    materialize_stopped();
    arm_intervals();
    return true;
}

fn handle_request(line: u8[:], out: u8[>..]&, peer: i64) {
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
        var selection: u8[>..] = [];
        if cmd == "info" && target.len > 0 {
            var seeds: i64[>..<] = [];
            var err: u8[>..] = [];
            if !resolve_target(target, seeds, err) {
                reply_err(out, err);
                return;
            }
            selection.append(target);
        }
        out.append("{\"ok\":true,");
        append_workers(out, selection);
        out.append("}\n");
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
        out.append(",\"log_disk_errors\":");
        out.append(str(kpm_log_failures()));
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
        if !start_ota(target) {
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

fn read_head(sock: i64, line: u8[>..]&, rest: u8[>..]&, limit: i64 = MAX_CONTROL_LINE) -> bool {
    line.clear();
    rest.clear();
    var buf: u8[>..] = [];
    while buf.len < limit {
        var i = buf.len;
        let n = net::read(sock, buf, min(4096, limit - buf.len));
        if n <= 0 { return false; }
        while i < buf.len && buf[i] != '\n' { i += 1; }
        if i < buf.len && buf[i] == '\n' {
            var end = i;
            if end > 0 && buf[end - 1] == '\r' { end -= 1; }
            line.append(buf[..end]);
            if i + 1 < buf.len { rest.append(buf[i + 1..]); }
            return line.len > 0;
        }
    }
    return false;
}

fn read_request(sock: i64, out: u8[>..]&) -> bool {
    var rest: u8[>..] = [];
    return read_head(sock, out, rest, MAX_REPLY_LINE);
}

fn probe_tcp(host: u8[:], port: i64) -> bool {
    if port <= 0 || port > 65535 { return false; }
    let sock = net::connect_tcp(host, port as i32, 300);
    if sock <= 0 { return false; }
    net::close(sock);
    return true;
}

fn write_run_file(name: u8[:], body: u8[:]) -> bool {
    var path: u8[>..] = [];
    run_path(name, path);
    return kpm_write_config(path, body) >= 0;
}

fn clear_run_files() {
    var path: u8[>..] = [];
    run_path("instance", path);
    delete_file(path);
    run_path("port", path);
    delete_file(path);
    run_path("kpm.pid", path);
    delete_file(path);
}

fn publish_instance() -> bool {
    var secret: u8[24] = [0; 24];
    if !random_bytes(secret) { return false; }
    sha1_hex(secret, instance_id);
    var record: u8[>..] = [];
    record.append("{\"host\":");
    if cfg_host == "0.0.0.0" { json_string(record, "127.0.0.1"); }
    else if cfg_host == "::" { json_string(record, "::1"); }
    else { json_string(record, cfg_host); }
    record.append(",\"port\":");
    record.append(str(listen_port));
    record.append(",\"id\":");
    json_string(record, instance_id);
    record.append("}\n");
    return write_run_file("kpm.pid", str(getpid(), "\n")) &&
           write_run_file("instance", record) &&
           write_run_file("port", str(listen_port, "\n"));
}

fn read_instance(host: u8[>..]&, port: i64&, id: u8[>..]&) -> bool {
    var path: u8[>..] = [];
    run_path("instance", path);
    var body: u8[>..] = [];
    if stat_size(path, true) > 4096 || !read_file(path, body) { return false; }
    host.clear();
    id.clear();
    port = 0;
    var scratch: u8[>..] = [];
    var r = json::reader(body);
    json::each_member(r) { key =>
        if key == "host" { read_buf(r, host, scratch); }
        else if key == "port" { port = json::read_int(r); }
        else if key == "id" { read_buf(r, id, scratch); }
        else { json::skip(r); }
    };
    return json::finish(r) && host.len > 0 && port > 0 && port <= 65535 && id.len == 40;
}

fn probe_instance() -> bool {
    var host: u8[>..] = [];
    var port: i64 = 0;
    var id: u8[>..] = [];
    if !read_instance(host, port, id) { return false; }
    return probe_endpoint(host, port, id);
}

fn probe_endpoint(host: u8[:], port: i64, id: u8[:]) -> bool {
    let sock = net::connect_tcp(host, port as i32, 250);
    if sock <= 0 { return false; }
    defer net::close(sock);
    net::set_timeout(sock, 250, 250);
    if !net::write_all(sock, "{\"cmd\":\"hello\"}\n") { return false; }
    var reply: u8[>..] = [];
    var rest: u8[>..] = [];
    if !read_head(sock, reply, rest, 4096) { return false; }
    return reply == str("{\"ok\":true,\"message\":\"", id, "\"}");
}

fn blank_headers(buf: u8[:]) -> bool {
    if contains_text(buf, "\r\n\r\n") { return true; }
    if contains_text(buf, "\n\n") { return true; }
    return false;
}

fn header_value(headers: u8[:], name: u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var i = 0;
    while i < headers.len {
        let start = i;
        while i < headers.len && headers[i] != '\n' { i += 1; }
        let row = trim(headers[start..i]);
        if row.len == 0 { return false; }
        let key, value, ok = split_once(row, ':');
        if ok && same_word(key, name) {
            out.append(trim(value));
            return out.len > 0;
        }
        if i < headers.len { i += 1; }
    }
    return false;
}

fn http_authorized(headers: u8[:]) -> bool {
    if cfg_token.len == 0 { return true; }
    var auth: u8[>..] = [];
    return header_value(headers, "Authorization", auth) &&
           starts_with(auth, "Bearer ") && auth[7..] == cfg_token[..];
}

fn logs_name(path: u8[:], name: u8[>..]&) -> bool {
    let prefix = "/logs/";
    if path.len <= prefix.len || path[..prefix.len] != prefix { return false; }
    name.clear();
    var i = prefix.len;
    while i < path.len && path[i] != '?' && path[i] != '#' {
        name.push(path[i]);
        i += 1;
    }
    return valid_name(name);
}

fn http_reply(out: u8[>..]&, status: u8[:], kind: u8[:], body: u8[:]) {
    out.clear();
    out.append("HTTP/1.1 ");
    out.append(status);
    out.append("\r\nContent-Type: ");
    out.append(kind);
    out.append("\r\nContent-Length: ");
    out.append(str(body.len));
    out.append("\r\nConnection: close\r\n\r\n");
    out.append(body);
}

fn dashboard_body(out: u8[>..]&) {
    out.clear();
    out.append("<!DOCTYPE html><title>kpm</title><pre>\n");
    for pi in programs.len {
        if programs[pi].removed { continue; }
        var shown = false;
        for wi in workers.len {
            if workers[wi].removed || workers[wi].prog != pi { continue; }
            out.append(str_get(programs[pi].name));
            out.push(' ');
            out.append(state_name(workers[wi].state));
            out.push('\n');
            shown = true;
        }
        if !shown {
            out.append(str_get(programs[pi].name));
            out.append(" STOPPED\n");
        }
    }
    out.append("</pre>\n");
}

fn ws_handshake(out: u8[>..]&, key: u8[:]) {
    var accept: u8[>..] = [];
    ws_accept(key, accept);
    out.clear();
    out.append("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ");
    out.append(accept);
    out.append("\r\n\r\n");
}

fn ws_request(headers: u8[:], key: u8[>..]&) -> bool {
    var field: u8[>..] = [];
    if !header_value(headers, "Upgrade", field) || !same_word(field, "websocket") { return false; }
    if !header_value(headers, "Connection", field) { return false; }
    var upgrade = false;
    for word in split(field, ',') {
        if same_word(trim(word), "upgrade") { upgrade = true; }
    }
    if !upgrade || !header_value(headers, "Sec-WebSocket-Version", field) || field != "13" { return false; }
    if !header_value(headers, "Sec-WebSocket-Key", key) || key.len != 24 || key[22..] != "==" { return false; }
    for b in key[..22] {
        if !((b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') ||
             (b >= '0' && b <= '9') || b == '+' || b == '/') { return false; }
    }
    return true;
}

fn handle_http(line: u8[:], headers: u8[:], out: u8[>..]&) -> i64 {
    let rest = line[4..];
    let path, protocol, separated = split_once(rest, ' ');
    if !separated || protocol != "HTTP/1.1" {
        http_reply(out, "400 Bad Request", "text/plain", "");
        return -1;
    }
    if !http_authorized(headers) {
        http_reply(out, "401 Unauthorized", "text/plain", "");
        return -1;
    }
    var name: u8[>..] = [];
    if logs_name(path, name) {
        var key: u8[>..] = [];
        if !ws_request(headers, key) {
            http_reply(out, "400 Bad Request", "text/plain", "");
            return -1;
        }
        let pi = find_program(name);
        if pi < 0 {
            http_reply(out, "404 Not Found", "text/plain", "");
            return -1;
        }
        ws_handshake(out, key);
        return programs[pi].id;
    }
    let bare, _, _ = split_once(path, '?');
    if bare == "/" {
        var body: u8[>..] = [];
        dashboard_body(body);
        http_reply(out, "200 OK", "text/html; charset=utf-8", body);
        return -1;
    }
    http_reply(out, "404 Not Found", "text/plain", "");
    return -1;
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
    let outcome = poll_ota();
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
        let rx = kpm_buffer_new();
        if rx == 0 { net::close(sock); continue; }
        peers[slot].sock = sock;
        peers[slot].rx = rx;
        peers[slot].expires = clock_ns() + CONTROL_TIMEOUT_NS;
    }
}

fn read_peer(i: i64) -> bool {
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
    } else { handle_request(request[..end], response, i); }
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
                log_subscribe(sock, pi);
                break;
            }
        }
    }
    return false;
}

fn pump_control(listener: i64) {
    if want_run {
        if unix_listener > 0 { accept_peers(unix_listener); }
        accept_peers(listener);
    }
    pump_ota_reply();
    pump_process_action();
    let now = clock_ns();
    for i in peers.len {
        if peers[i].sock <= 0 { continue; }
        if now >= peers[i].expires {
            close_peer(i);
            continue;
        }
        if peers[i].rx != 0 && want_run && !read_peer(i) {
            close_peer(i);
            continue;
        }
        if peers[i].tx != 0 && !write_peer(i) { close_peer(i); }
    }
    pump_log_subs();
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
    if listener <= 0 {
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
    materialize_stopped();
    arm_intervals();
    var initial: u8[>..] = [];
    start_control_action("autostart", "", false, -1, false, initial);
    if initial.len > 0 { dlog(initial); }
    while want_run {
        sample_loop_delay();
        if is_cancelled() && !shutting_down {
            if action_id > 0 { finish_control_action(false, "operation interrupted by shutdown"); }
            initial.clear();
            start_control_action("shutdown", "all", false, -1, false, initial);
            if initial.len > 0 { dlog(initial); want_run = false; }
        }
        tick();
        pump_control(listener);
        if action_id == 0 { collect_config_text(); }
        if want_run { sleep_ms(10); }
    }
    for i in peers.len { close_peer(i); }
    peers.clear();
    cancel_ota();
    if ota_proc > 0 { poll_ota(); }
    if !shutting_down { force_shutdown(); }
    close_log_subs();
    close_unix_listener();
    net::close(listener);
    clear_run_files();
    return 0;
}
