// Newline-delimited JSON over TCP. One request, one response, then the socket closes.

import std;
import os;
import json;
import net;
import .util;
import .model;
import .engine;

namespace kpm;

let VERSION: const u8[:] = "0.1.0";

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
    if staged < 0 || staged >= programs.len { return; }
    programs[staged].removed = true;
    compact_config();
}

fn append_workers(out: u8[>..]&, only: i64) {
    out.append("\"workers\":[");
    var first = true;
    for wi in workers.len {
        if workers[wi].removed { continue; }
        if only >= 0 && workers[wi].prog != only { continue; }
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

fn handle_request(line: u8[:], out: u8[>..]&) {
    out.clear();
    var cmd: u8[>..] = [];
    var token: u8[>..] = [];
    var target: u8[>..] = [];
    var tail: i64 = 100;
    var staged = -1;
    var scratch: u8[>..] = [];
    var r = json::reader(line);
    json::each_member(r) { key =>
        if key == "cmd" { read_buf(r, cmd, scratch); }
        else if key == "token" { read_buf(r, token, scratch); }
        else if key == "target" { read_buf(r, target, scratch); }
        else if key == "tail" { tail = json::read_int(r); }
        else if key == "program" {
            programs.push(blank_program());
            staged = programs.len - 1;
            fill_program(r, staged);
        } else { json::skip(r); }
    };
    if !json::finish(r) {
        let msg = json::message(r);
        drop_staged(staged);
        reply_err(out, msg);
        return;
    }
    if cfg_token.len > 0 && cfg_token[..] != token[..] {
        drop_staged(staged);
        reply_err(out, "unauthorized");
        return;
    }
    if cmd == "list" || cmd == "info" {
        tick();
        var only = -1;
        if cmd == "info" && target.len > 0 {
            only = find_program(target);
            if only < 0 {
                drop_staged(staged);
                reply_err(out, str("unknown program ", target));
                return;
            }
        }
        drop_staged(staged);
        out.append("{\"ok\":true,");
        append_workers(out, only);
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
        out.append(str(workers.len));
        out.append(",\"version\":");
        json_string(out, VERSION);
        out.append("}\n");
        return;
    }
    if cmd == "start" {
        drop_staged(staged);
        finish_bool(do_start_target(target), out);
        return;
    }
    if cmd == "stop" {
        drop_staged(staged);
        finish_bool(do_stop_target(target), out);
        return;
    }
    if cmd == "restart" {
        drop_staged(staged);
        finish_bool(do_restart_target(target), out);
        return;
    }
    if cmd == "remove" {
        drop_staged(staged);
        finish_bool(do_remove_target(target), out);
        return;
    }
    if cmd == "logs" {
        drop_staged(staged);
        var body: u8[>..] = [];
        if !collect_logs(target, tail, body, last_error) {
            reply_err(out, last_error);
            return;
        }
        out.append("{\"ok\":true,\"text\":");
        json_string(out, body);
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
            reply_err(out, err);
            return;
        }
        if !save_config() {
            reply_err(out, "cannot save config");
            return;
        }
        if programs[staged].autostart && !launch_program(staged, true) {
            reply_err(out, last_error);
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
            reply_err(out, str("unknown program ", target));
            return;
        }
        var backup = blank_program();
        copy_program(backup, programs[dest]);
        copy_program(programs[dest], programs[staged]);
        programs[dest].name = backup.name;
        if !validate_programs(last_error) {
            copy_program(programs[dest], backup);
            var err: u8[>..] = [];
            err.append(last_error);
            drop_staged(staged);
            reply_err(out, err);
            return;
        }
        drop_staged(staged);
        if !save_config() { reply_err(out, "cannot save config"); return; }
        reply_msg(out, "saved; restart to apply");
        return;
    }
    if cmd == "reload" {
        drop_staged(staged);
        if any_live() { reply_err(out, "busy"); return; }
        var backup: u8[>..] = [];
        write_config(backup);
        workers.clear();
        var err: u8[>..] = [];
        if !load_config_file(err) {
            var err2: u8[>..] = [];
            load_config_text(backup, err2);
            reply_err(out, err);
            return;
        }
        reply_ok(out);
        return;
    }
    if cmd == "shutdown" {
        drop_staged(staged);
        do_stop_target("all");
        want_run = false;
        reply_ok(out);
        return;
    }
    drop_staged(staged);
    reply_err(out, "unknown command");
}

fn read_request(sock: i64, out: u8[>..]&) -> bool {
    out.clear();
    var buf: u8[>..] = [];
    while out.len < 1048576 {
        let start = buf.len;
        let n = net::read(sock, buf, 4096);
        if n == 0 { return out.len > 0; }
        if n < 0 { return false; }
        var i = start;
        var hit = false;
        while i < buf.len {
            if buf[i] == '\n' { hit = true; break; }
            i += 1;
        }
        if hit {
            out.append(buf[start..i]);
            return true;
        }
        out.append(buf[start..]);
    }
    return false;
}

fn probe_tcp(host: u8[:], port: i64) -> bool {
    if port <= 0 || port > 65535 { return false; }
    let sock = net::connect_tcp(host, port as i32, 300);
    if sock <= 0 { return false; }
    net::close(sock);
    return true;
}

fn read_port_file() -> i64 {
    var path: u8[>..] = [];
    run_path("port", path);
    var body: u8[>..] = [];
    if !read_file(path, body) { return 0; }
    let p, ok = parse_i64(trim(body));
    if !ok { return 0; }
    return p;
}

fn write_pid_file() {
    var path: u8[>..] = [];
    run_path("kpm.pid", path);
    var body: u8[>..] = [];
    body.append(str(getpid()));
    body.push('\n');
    write_file(path, body);
}

fn write_port_file(port: i64) {
    var path: u8[>..] = [];
    run_path("port", path);
    var body: u8[>..] = [];
    body.append(str(port));
    body.push('\n');
    write_file(path, body);
}

fn already_running() -> bool {
    if cfg_port != 0 { return probe_tcp(cfg_host, cfg_port); }
    let p = read_port_file();
    if p <= 0 { return false; }
    return probe_tcp(cfg_host, p);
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
    if already_running() {
        write_stderr("kpm: daemon is already running\n");
        return 1;
    }
    let listener = net::listen_tcp(cfg_host, cfg_port as i32);
    if listener <= 0 {
        write_stderr("kpm: cannot listen\n");
        return 1;
    }
    listen_port = net::local_port(listener);
    write_port_file(listen_port);
    write_pid_file();
    if !loopback_host(cfg_host) && cfg_token.len == 0 {
        dlog("warning: listening beyond loopback without a token");
    }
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
    if !do_start_autostart() && last_error.len > 0 { dlog(last_error); }
    while want_run && !is_cancelled() {
        tick();
        let client = net::accept(listener, 150);
        if client == 0 { continue; }
        if client < 0 { continue; }
        net::set_timeout(client, 5000, 5000);
        var line: u8[>..] = [];
        if read_request(client, line) {
            var reply: u8[>..] = [];
            handle_request(line, reply);
            net::write_all(client, reply);
        }
        net::close(client);
    }
    if any_live() { do_stop_target("all"); }
    net::close(listener);
    var pidp: u8[>..] = [];
    run_path("kpm.pid", pidp);
    delete_file(pidp);
    return 0;
}
