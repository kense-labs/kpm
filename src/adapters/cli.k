// CLI parsing, local configuration edits, and calls to the daemon.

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
import adapters.control.server;
import adapters.control.program_json;
import infrastructure.config.repository;
import infrastructure.config.supervisor_ini;
import infrastructure.ota;
import infrastructure.posix.paths;
import infrastructure.posix.process;
import infrastructure.posix.ffi;

namespace kpm;

var opt_root: u8[>..] = [];
var opt_server: u8[>..] = [];
var opt_token: u8[>..] = [];
var opt_json: bool = false;
var opt_async: bool = false;
var cli_buf: u8[>..] = [];
var cli_at: i64[>..] = [];
var cli_n: i64[>..] = [];
var edited_fields: bool[25] = [false; 25];

fn load_cli_args() {
    let all = args();
    for i in all.len {
        cli_at.push(cli_buf.len);
        cli_n.push(all[i].len);
        cli_buf.append(all[i]);
    }
}

fn cli_arg(i: i64) -> u8[:] { return cli_buf[cli_at[i]..cli_at[i] + cli_n[i]]; }

fn say_err(msg: u8[:]) {
    write_stderr("kpm: ");
    write_stderr(msg);
    if msg.len == 0 || msg[msg.len - 1] != '\n' { write_stderr("\n"); }
    flush_stderr();
}

fn usage() {
    write_stderr(str("kpm ", VERSION, " — process manager\n"));
    write_stderr("usage: kpm [--root DIR] [--server HOST:PORT] [--token TOKEN] [--json] [--async] COMMAND\n");
    write_stderr("  daemon                         run the supervisor in the foreground\n");
    write_stderr("  check                          load config and print the start order\n");
    write_stderr("  doctor                         report config, token, and daemon health\n");
    write_stderr("  list|ls                        list processes\n");
    write_stderr("  add [flags] [--] COMMAND...    add a program\n");
    write_stderr("  update NAME [flags] [--] [COMMAND...]\n");
    write_stderr("  start|stop|restart TARGET      TARGET is a program, worker, @group, or all\n");
    write_stderr("  remove|rm TARGET [--cascade]\n");
    write_stderr("  logs TARGET [--tail N]\n");
    write_stderr("  info [TARGET]\n");
    write_stderr("  status                         daemon pid, port, and version\n");
    write_stderr("  operation [ID]                 latest or named process operation\n");
    write_stderr("  reload                         reload kpm.kcl while no child is live\n");
    write_stderr("  shutdown\n");
    write_stderr("  ota URL                        fetch one https URL into run/ota.fetch\n");
    write_stderr("  import supervisor FILE [--dry-run] [--replace]\n");
    write_stderr("  version\n");
    flush_stderr();
}

fn apply_root() -> bool {
    if opt_root.len > 0 { buf_set(root_dir, opt_root); }
    else { default_root(root_dir); }
    if !mkdir_p(root_dir) { say_err("cannot create the root directory"); return false; }
    var absolute: u8[>..] = [];
    if !realpath(root_dir, absolute) { say_err("cannot resolve the root directory"); return false; }
    buf_set(root_dir, absolute);
    var run: u8[>..] = [];
    path_join(run, root_dir, "run");
    if !mkdir_p(run) { say_err("cannot create the run directory"); return false; }
    return true;
}

fn ensure_config(locked: bool = false) -> bool {
    var path: u8[>..] = [];
    config_path(path);
    var lock: i32 = -1;
    defer kpm_close_fd(lock);
    if !file_exists(path) && !locked {
        let expires = clock_ns() + 5000000000;
        loop {
            lock = lock_root();
            if lock != -2 || file_exists(path) || clock_ns() >= expires { break; }
            sleep_ms(20);
        }
    }
    if !file_exists(path) {
        if !locked && lock < 0 {
            say_err("cannot lock the root to initialize kpm.kcl");
            return false;
        }
        reset_config();
        if !save_config() { say_err("cannot write kpm.kcl"); return false; }
        return true;
    }
    var err: u8[>..] = [];
    if !load_config_file(err) { say_err(err); return false; }
    return true;
}

fn parse_server(host: u8[>..]&, port: i64&) -> bool {
    var colon = -1;
    for i in opt_server.len { if opt_server[i] == ':' { colon = i; } }
    if colon <= 0 { say_err("--server needs HOST:PORT"); return false; }
    host.clear();
    let address = opt_server[..colon];
    if address.len > 2 && address[0] == '[' && address[address.len - 1] == ']' {
        host.append(address[1..address.len - 1]);
    } else { host.append(address); }
    let p, ok = parse_i64(opt_server[colon + 1..]);
    if !ok || p <= 0 || p > 65535 { say_err("bad --server port"); return false; }
    port = p;
    return true;
}

fn resolve_client(host: u8[>..]&, port: i64&) -> bool {
    if opt_server.len > 0 { return parse_server(host, port); }
    var instance: u8[>..] = [];
    if read_instance(host, port, instance) && probe_endpoint(host, port, instance) { return true; }
    say_err("daemon is not running or its endpoint is unavailable");
    return false;
}

fn try_probe() -> bool {
    if opt_server.len > 0 {
        var host: u8[>..] = [];
        var port: i64 = 0;
        if !parse_server(host, port) { return false; }
        return probe_tcp(host, port);
    }
    return probe_instance();
}

// An offline edit holds the same lock as the daemon from read to commit.
fn begin_edit() -> i32 {
    if opt_server.len > 0 { return -2; }
    let start = clock_ns();
    loop {
        let lock = lock_root();
        if lock >= 0 { return lock; }
        if lock == -2 && try_probe() { return -2; }
        if lock != -2 || clock_ns() - start >= 5000000000 {
            say_err("cannot lock the root or reach its daemon");
            return -1;
        }
        sleep_ms(25);
    }
}

fn print_text_field(line: u8[:], want: u8[:]) {
    var r = json::reader(line);
    var scratch: u8[>..] = [];
    var found = false;
    json::each_member(r) { key =>
        if key == want {
            let s = json::read_string(r, scratch);
            write_stdout(s);
            if s.len == 0 || s[s.len - 1] != '\n' { write_stdout("\n"); }
            found = true;
        } else { json::skip(r); }
    };
    if !found { write_stdout(line); write_stdout("\n"); }
    flush_stdout();
}

fn print_table(line: u8[:]) {
    var r = json::reader(line);
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "workers" {
            write_stdout("NAME                 STATE      RESTARTS  EXIT  HEALTHY\n");
            json::each_element(r) {
                var name: u8[>..] = [];
                var state: u8[>..] = [];
                var restarts: i64 = 0;
                var exitc: i64 = 0;
                var healthy = false;
                json::each_member(r) { k =>
                    if k == "name" {
                        let s = json::read_string(r, scratch);
                        name.clear();
                        name.append(s);
                    } else if k == "state" {
                        let s = json::read_string(r, scratch);
                        state.clear();
                        state.append(s);
                    } else if k == "restarts" { restarts = json::read_int(r); }
                    else if k == "exit" { exitc = json::read_int(r); }
                    else if k == "healthy" { healthy = json::read_bool(r); }
                    else { json::skip(r); }
                };
                write_stdout(name);
                write_stdout("  ");
                write_stdout(state);
                write_stdout("  ");
                write_stdout(str(restarts));
                write_stdout("  ");
                write_stdout(str(exitc));
                write_stdout("  ");
                if healthy { write_stdout("yes\n"); } else { write_stdout("no\n"); }
            };
        } else { json::skip(r); }
    };
    flush_stdout();
}

fn show_reply(line: u8[:], table: bool) -> i64 {
    let ok = starts_with(trim(line), "{\"ok\":true");
    if opt_json {
        write_stdout(line);
        if line.len == 0 || line[line.len - 1] != '\n' { write_stdout("\n"); }
        flush_stdout();
        if ok { return 0; }
        return 1;
    }
    if !ok { say_err(trim(line)); return 1; }
    if table { print_table(line); return 0; }
    if contains_text(line, "\"text\":") { print_text_field(line, "text"); return 0; }
    if contains_text(line, "\"message\":") { print_text_field(line, "message"); return 0; }
    if contains_text(line, "\"operation\":") {
        write_stdout(line);
        write_stdout("\n");
        flush_stdout();
        return 0;
    }
    write_stdout("ok\n");
    flush_stdout();
    return 0;
}

fn rpc_body(body: u8[:], table: bool) -> i64 {
    var host: u8[>..] = [];
    var port: i64 = 0;
    if !resolve_client(host, port) { return 1; }
    let sock = net::connect_tcp(host, port as i32, 2000);
    if sock <= 0 { say_err("daemon is not running"); return 1; }
    net::set_timeout(sock, 60000, 60000);
    var line: u8[>..] = [];
    line.append(body);
    if line.len == 0 || line[line.len - 1] != '\n' { line.push('\n'); }
    if !net::write_all(sock, line) {
        net::close(sock);
        say_err("write to daemon failed");
        return 1;
    }
    var reply: u8[>..] = [];
    if !read_request(sock, reply) {
        net::close(sock);
        say_err("no reply from daemon");
        return 1;
    }
    net::close(sock);
    return show_reply(reply, table);
}

// Spawn a detached supervisor when a live command finds none. Config edits
// stay on disk until then. --server names a daemon the caller already chose.
fn ensure_daemon() -> bool {
    if opt_server.len > 0 { return true; }
    if try_probe() { return true; }
    if !ensure_config() { return false; }
    if try_probe() { return true; }
    var helper: u8[>..] = [];
    if !helper_path("kpm-detach", helper) {
        say_err("cannot find kpm-detach");
        return false;
    }
    var logp: u8[>..] = [];
    run_path("daemon.log", logp);
    var exe: u8[>..] = [];
    arg(0, exe);
    var argv: u8[>..] = [];
    append_cstr(argv, helper);
    append_cstr(argv, logp);
    append_cstr(argv, "--");
    append_cstr(argv, exe);
    append_cstr(argv, "--root");
    append_cstr(argv, root_dir);
    append_cstr(argv, "daemon");
    finish_argv(argv);
    let id = proc_spawn_ex(argv, "", "", true, "", false, false);
    if id <= 0 {
        say_err("cannot start the daemon");
        return false;
    }
    let st = proc_wait(id);
    proc_close(id);
    if st != 0 {
        say_err("cannot start the daemon");
        return false;
    }
    let began = clock_ns();
    while clock_ns() - began < 5000000000 {
        if try_probe() { return true; }
        sleep_ms(20);
    }
    say_err("daemon did not start");
    return false;
}

fn rpc_simple(cmd: u8[:], target: u8[:], tail: i64, table: bool, cascade: bool = false) -> i64 {
    var body: u8[>..] = [];
    body.append("{\"cmd\":");
    json_string(body, cmd);
    body.append(",\"token\":");
    json_string(body, opt_token);
    if target.len > 0 {
        body.append(",\"target\":");
        json_string(body, target);
    }
    if cmd == "logs" {
        body.append(",\"tail\":");
        body.append(str(tail));
    }
    if cascade { body.append(",\"cascade\":true"); }
    if opt_async && (cmd == "start" || cmd == "stop" || cmd == "restart" || cmd == "remove" || cmd == "ota") {
        body.append(",\"async\":true");
    }
    body.push('}');
    return rpc_body(body, table);
}

fn rpc_live(cmd: u8[:], target: u8[:], tail: i64, table: bool) -> i64 {
    if !ensure_daemon() { return 1; }
    return rpc_simple(cmd, target, tail, table);
}

fn compact_json(src: u8[:], out: u8[>..]&) {
    out.clear();
    var in_str = false;
    var esc = false;
    for i in src.len {
        let c = src[i];
        if in_str {
            out.push(c);
            if esc { esc = false; }
            else if c == '\\' { esc = true; }
            else if c == '"' { in_str = false; }
        } else if c == '"' {
            in_str = true;
            out.push(c);
        } else if c != ' ' && c != '\n' && c != '\r' && c != '\t' {
            out.push(c);
        }
    }
}

fn rpc_program(cmd: u8[:], target: u8[:], pi: i64, patch: bool = false) -> i64 {
    var pretty: u8[>..] = [];
    emit_program(pretty, programs[pi]);
    var fields: u8[>..] = [];
    if patch {
        fields.push('{');
        var r = json::reader(pretty);
        var first = true;
        json::each_member(r) { key =>
            let start = r.pos;
            json::skip(r);
            let field = program_attribute(key);
            if field >= 0 && edited_fields[field] {
                if !first { fields.push(','); }
                first = false;
                json_string(fields, key);
                fields.push(':');
                fields.append(pretty[start..r.pos]);
            }
        };
        fields.push('}');
    } else { fields.append(pretty); }
    var compact: u8[>..] = [];
    compact_json(fields, compact);
    var body: u8[>..] = [];
    body.append("{\"cmd\":");
    json_string(body, cmd);
    body.append(",\"token\":");
    json_string(body, opt_token);
    if target.len > 0 {
        body.append(",\"target\":");
        json_string(body, target);
    }
    if patch { body.append(",\"patch\":true"); }
    body.append(",\"program\":");
    body.append(compact);
    body.push('}');
    return rpc_body(body, false);
}

fn next_val(i: i64&, out: u8[>..]&) -> bool {
    if i + 1 >= cli_n.len { say_err("missing a value for a flag"); return false; }
    i += 1;
    out.clear();
    out.append(cli_arg(i));
    return true;
}

fn basename(path: u8[:], out: u8[>..]&) {
    var i = path.len;
    while i > 0 && path[i - 1] != '/' { i -= 1; }
    out.clear();
    out.append(path[i..]);
}

fn set_exitcodes(pi: i64, value: u8[:]) -> bool {
    programs[pi].nexit = 0;
    let parts = split(value, ',');
    for part in parts {
        let piece = trim(part);
        if piece.len == 0 { continue; }
        let v, ok = parse_i64(piece);
        if !ok || programs[pi].nexit >= 8 { say_err("bad --exitcodes"); return false; }
        programs[pi].exitcodes[programs[pi].nexit] = v;
        programs[pi].nexit += 1;
    }
    if programs[pi].nexit < 1 { say_err("bad --exitcodes"); return false; }
    return true;
}

fn parse_program_flags(i0: i64, pi: i64, need_command: bool) -> bool {
    var i = i0;
    while i < cli_n.len {
        let a = cli_arg(i);
        if a == "--" { i += 1; break; }
        if !starts_with(a, "--") { break; }
        var key: u8[>..] = [];
        if a == "--no-autostart" { key.append("autostart"); }
        else if a == "--depends" { key.append("depends_on"); }
        else {
            for c in a[2..] { key.push(if c == '-' { '_' } else { c }); }
        }
        let field = program_attribute(key);
        if field >= 0 { edited_fields[field] = true; }
        if a == "--name" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            str_set(programs[pi].name, v);
        } else if a == "--cwd" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            str_set(programs[pi].cwd, v);
        } else if a == "--env" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            if !valid_env_assignment(v) { say_err("--env requires KEY=VALUE"); return false; }
            str_append_cstr(programs[pi].env_nul, v);
        } else if a == "--autostart" { programs[pi].autostart = true; }
        else if a == "--no-autostart" { programs[pi].autostart = false; }
        else if a == "--autorestart" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            if same_word(v, "true") { programs[pi].autorestart = POLICY_TRUE; }
            else if same_word(v, "false") { programs[pi].autorestart = POLICY_FALSE; }
            else if same_word(v, "unexpected") { programs[pi].autorestart = POLICY_UNEXPECTED; }
            else { say_err("autorestart is unexpected, true, or false"); return false; }
        } else if a == "--exitcodes" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            if !set_exitcodes(pi, v) { return false; }
        } else if a == "--startsecs" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            let n, ok = parse_i64(v);
            if !ok { say_err("bad --startsecs"); return false; }
            programs[pi].startsecs = n;
        } else if a == "--stopsecs" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            let n, ok = parse_i64(v);
            if !ok { say_err("bad --stopsecs"); return false; }
            programs[pi].stopsecs = n;
        } else if a == "--numprocs" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            let n, ok = parse_i64(v);
            if !ok { say_err("bad --numprocs"); return false; }
            programs[pi].numprocs = n;
        } else if a == "--process-name" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            normalize_template(v, programs[pi].process_name);
        } else if a == "--group" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            str_set(programs[pi].group, v);
        } else if a == "--depends" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            str_append_cstr(programs[pi].deps_nul, v);
            programs[pi].ndeps += 1;
        } else if a == "--pre-start" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            str_set(programs[pi].pre_start, v);
        } else if a == "--post-start" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            str_set(programs[pi].post_start, v);
        } else if a == "--post-stop" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            str_set(programs[pi].post_stop, v);
        } else if a == "--every-secs" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            let n, ok = parse_i64(v);
            if !ok { say_err("bad --every-secs"); return false; }
            programs[pi].every_secs = n;
        } else if a == "--health-cmd" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            str_set(programs[pi].health_cmd, v);
        } else if a == "--health-every" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            let n, ok = parse_i64(v);
            if !ok { say_err("bad --health-every"); return false; }
            programs[pi].health_every = n;
        } else if a == "--backoff-ms" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            let n, ok = parse_i64(v);
            if !ok { say_err("bad --backoff-ms"); return false; }
            programs[pi].backoff_ms = n;
        } else if a == "--retry-limit" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            let n, ok = parse_i64(v);
            if !ok { say_err("bad --retry-limit"); return false; }
            programs[pi].retry_limit = n;
        } else if a == "--priority" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            let n, ok = parse_i64(v);
            if !ok { say_err("bad --priority"); return false; }
            programs[pi].priority = n;
        } else if a == "--user" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            str_set(programs[pi].user_name, v);
        } else if a == "--cron" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return false; }
            str_set(programs[pi].cron, v);
        } else { say_err(str("unknown flag ", a)); return false; }
        i += 1;
    }
    if i < cli_n.len {
        edited_fields[program_attribute("command")] = true;
        edited_fields[program_attribute("args")] = true;
        str_set(programs[pi].command, cli_arg(i));
        i += 1;
        str_clear(programs[pi].args_nul);
        programs[pi].nargs = 0;
        while i < cli_n.len {
            str_append_cstr(programs[pi].args_nul, cli_arg(i));
            programs[pi].nargs += 1;
            i += 1;
        }
    }
    if need_command && programs[pi].command.n == 0 { say_err("missing the command"); return false; }
    if programs[pi].name.n == 0 && programs[pi].command.n > 0 {
        var base: u8[>..] = [];
        basename(str_get(programs[pi].command), base);
        str_set(programs[pi].name, base);
    }
    if !valid_name(str_get(programs[pi].name)) { say_err("program name is missing or invalid"); return false; }
    return true;
}

fn cmd_add(i0: i64) -> i64 {
    let lock = begin_edit();
    if lock == -1 { return 1; }
    defer kpm_close_fd(lock);
    if lock >= 0 && !ensure_config(true) { return 1; }
    programs.push(blank_program());
    let pi = programs.len - 1;
    if !parse_program_flags(i0, pi, true) {
        programs[pi].removed = true;
        compact_config();
        return 2;
    }
    if lock == -2 { return rpc_program("add", "", pi); }
    if !validate_programs(last_error) {
        say_err(last_error);
        programs[pi].removed = true;
        compact_config();
        return 1;
    }
    if !save_config() { say_err("cannot save config"); return 1; }
    write_stdout("added ");
    write_stdout(str_get(programs[pi].name));
    write_stdout("\n");
    flush_stdout();
    return 0;
}

fn cmd_update(i0: i64) -> i64 {
    if i0 >= cli_n.len { say_err("missing the program name"); return 2; }
    var name: u8[>..] = [];
    name.append(cli_arg(i0));
    let lock = begin_edit();
    if lock == -1 { return 1; }
    defer kpm_close_fd(lock);
    if lock >= 0 && !ensure_config(true) { return 1; }
    let dest = if lock >= 0 { find_program(name) } else { -1 };
    if lock >= 0 && dest < 0 { say_err(str("unknown program ", name)); return 1; }
    programs.push(blank_program());
    let pi = programs.len - 1;
    if dest >= 0 { copy_program(programs[pi], programs[dest]); }
    str_set(programs[pi].name, name);
    if !parse_program_flags(i0 + 1, pi, false) {
        programs[pi].removed = true;
        compact_config();
        return 2;
    }
    str_set(programs[pi].name, name);
    if lock == -2 { return rpc_program("update", name, pi, true); }
    copy_program(programs[dest], programs[pi]);
    programs.pop();
    if !validate_programs(last_error) {
        say_err(last_error);
        return 1;
    }
    if !save_config() { say_err("cannot save config"); return 1; }
    write_stdout("saved; restart to apply\n");
    flush_stdout();
    return 0;
}

fn take_target(i0: i64, target: u8[>..]&) -> bool {
    if i0 >= cli_n.len { say_err("missing a target"); return false; }
    target.clear();
    target.append(cli_arg(i0));
    return true;
}

fn cmd_remove(i0: i64) -> i64 {
    var target: u8[>..] = [];
    if !take_target(i0, target) { return 2; }
    var cascade = false;
    if i0 + 1 < cli_n.len {
        if i0 + 2 != cli_n.len || cli_arg(i0 + 1) != "--cascade" {
            say_err("usage: kpm remove TARGET [--cascade]");
            return 2;
        }
        cascade = true;
    }
    let lock = begin_edit();
    if lock == -1 { return 1; }
    defer kpm_close_fd(lock);
    if lock == -2 { return rpc_simple("remove", target, 0, false, cascade); }
    if !ensure_config(true) { return 1; }
    if !do_remove_target(target, cascade) {
        if last_error.len > 0 { say_err(last_error); }
        else { say_err("remove failed"); }
        return 1;
    }
    write_stdout("removed ");
    write_stdout(target);
    write_stdout("\n");
    flush_stdout();
    return 0;
}

fn cmd_check() -> i64 {
    if !ensure_config() { return 1; }
    var seeds: i64[>..<] = [];
    collect_seeds("all", seeds);
    var order: i64[>..<] = [];
    var err: u8[>..] = [];
    if !order_programs(seeds, false, order, err) { say_err(err); return 1; }
    for n in order.len {
        write_stdout(str_get(programs[order[n]].name));
        write_stdout("\n");
    }
    flush_stdout();
    return 0;
}

fn cmd_doctor() -> i64 {
    if !ensure_config() { return 1; }
    write_stdout("config: ok\n");
    write_stdout("listen: ");
    write_stdout(cfg_host);
    write_stdout(":");
    write_stdout(str(cfg_port));
    write_stdout("\n");
    if cfg_token.len > 0 { write_stdout("token: set\n"); }
    else { write_stdout("token: empty\n"); }
    if !loopback_host(cfg_host) && cfg_token.len == 0 {
        write_stdout("warning: non-loopback listen without a token\n");
    }
    if try_probe() { write_stdout("daemon: running\n"); }
    else {
        var pidp: u8[>..] = [];
        run_path("kpm.pid", pidp);
        if file_exists(pidp) { write_stdout("daemon: stale pid; the next start takes over\n"); }
        else { write_stdout("daemon: not running\n"); }
    }
    write_stdout("programs: ");
    write_stdout(str(count_live_programs()));
    write_stdout("\n");
    flush_stdout();
    return 0;
}

fn cmd_import(i0: i64) -> i64 {
    var i = i0;
    if i >= cli_n.len || cli_arg(i) != "supervisor" {
        say_err("usage: kpm import supervisor FILE [--dry-run] [--replace]");
        return 2;
    }
    i += 1;
    var file: u8[>..] = [];
    var dry = false;
    var replace = false;
    while i < cli_n.len {
        let a = cli_arg(i);
        if a == "--dry-run" { dry = true; }
        else if a == "--replace" { replace = true; }
        else if starts_with(a, "--") { say_err(str("unknown flag ", a)); return 2; }
        else if file.len > 0 { say_err("one supervisor file"); return 2; }
        else { file.append(a); }
        i += 1;
    }
    if file.len == 0 { say_err("missing the supervisor file"); return 2; }
    var src: u8[>..] = [];
    if stat_size(file, true) > MAX_CONTROL_LINE || !read_file(file, src) {
        say_err("cannot read the supervisor file or it is too large");
        return 1;
    }
    var lock: i32 = -1;
    defer kpm_close_fd(lock);
    if !dry {
        lock = begin_edit();
        if lock == -1 { return 1; }
        if lock == -2 {
            var body: u8[>..] = [];
            body.append("{\"cmd\":\"import\",\"token\":");
            json_string(body, opt_token);
            body.append(",\"source\":");
            json_string(body, src);
            body.append(",\"replace\":");
            if replace { body.append("true"); } else { body.append("false"); }
            body.push('}');
            if body.len >= MAX_CONTROL_LINE { say_err("import exceeds the control request limit"); return 1; }
            return rpc_body(body, false);
        }
        if !ensure_config(true) { return 1; }
    }
    var err: u8[>..] = [];
    if dry {
        var path: u8[>..] = [];
        config_path(path);
        if file_exists(path) && !load_config_file(err) { say_err(err); return 1; }
        if !file_exists(path) { reset_config(); }
    }
    let n = import_ini_text(src, replace, err);
    if n < 0 { say_err(err); return 1; }
    if dry {
        var body: u8[>..] = [];
        if !render_config_edit(body, err) { say_err(err); return 1; }
        write_stdout(body);
        flush_stdout();
        return 0;
    }
    if !save_config() { say_err("cannot save config"); return 1; }
    write_stdout(str("imported ", n, " programs\n"));
    flush_stdout();
    return 0;
}

fn cmd_ota(i0: i64) -> i64 {
    var url: u8[>..] = [];
    if !take_target(i0, url) { return 2; }
    if try_probe() { return rpc_simple("ota", url, 0, false); }
    if !ota_allowed(url) { say_err("rejected url"); return 1; }
    if !ensure_daemon() { return 1; }
    return rpc_simple("ota", url, 0, false);
}

fn valid_command_arity(command: u8[:], at: i64) -> bool {
    let count = cli_n.len - at;
    if command == "daemon" || command == "check" || command == "doctor" ||
       command == "reload" || command == "status" || command == "shutdown" || command == "version" {
        if count == 0 { return true; }
        say_err(str(command, " does not take arguments"));
        return false;
    }
    if command == "start" || command == "stop" || command == "restart" || command == "ota" {
        if count == 1 { return true; }
        say_err(str(command, " requires exactly one argument"));
        return false;
    }
    if (command == "info" || command == "operation") && count > 1 {
        say_err(str(command, " accepts at most one argument"));
        return false;
    }
    return true;
}

fn main_cli() -> i64 {
    load_cli_args();
    if cli_n.len < 2 { usage(); return 2; }
    var i: i64 = 1;
    while i < cli_n.len {
        let a = cli_arg(i);
        if a == "--root" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return 2; }
            buf_set(opt_root, v);
        } else if a == "--server" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return 2; }
            buf_set(opt_server, v);
        } else if a == "--token" {
            var v: u8[>..] = [];
            if !next_val(i, v) { return 2; }
            buf_set(opt_token, v);
        } else if a == "--json" { opt_json = true; }
        else if a == "--async" { opt_async = true; }
        else if a == "--help" || a == "-h" { usage(); return 0; }
        else if a == "--version" {
            write_stdout(str("kpm ", VERSION, "\n"));
            flush_stdout();
            return 0;
        } else if starts_with(a, "--") { say_err(str("unknown flag ", a)); return 2; }
        else { break; }
        i += 1;
    }
    if i >= cli_n.len { usage(); return 2; }
    var command: u8[>..] = [];
    command.append(cli_arg(i));
    i += 1;
    if !valid_command_arity(command, i) { return 2; }
    if command[..] == "version" {
        write_stdout(str("kpm ", VERSION, "\n"));
        flush_stdout();
        return 0;
    }
    if command[..] == "help" { usage(); return 0; }
    if !apply_root() { return 1; }
    if command[..] == "daemon" { 
        let lock = lock_root();
        if lock == -2 { say_err("daemon is already running or root is being edited"); return 1; }
        if lock < 0 { say_err("cannot lock the root"); return 1; }
        defer kpm_close_fd(lock);
        if !ensure_config(true) { return 1; }
        return serve();
    }
    if command[..] == "check" { return cmd_check(); }
    if command[..] == "doctor" { return cmd_doctor(); }
    if command[..] == "list" || command[..] == "ls" {
        while i < cli_n.len {
            if cli_arg(i) == "--json" { opt_json = true; }
            else { say_err(str("unknown flag ", cli_arg(i))); return 2; }
            i += 1;
        }
        return rpc_live("list", "", 0, true);
    }
    if command[..] == "add" { return cmd_add(i); }
    if command[..] == "update" { return cmd_update(i); }
    if command[..] == "start" {
        var target: u8[>..] = [];
        if !take_target(i, target) { return 2; }
        return rpc_live("start", target, 0, false);
    }
    if command[..] == "stop" {
        var target: u8[>..] = [];
        if !take_target(i, target) { return 2; }
        return rpc_live("stop", target, 0, false);
    }
    if command[..] == "restart" {
        var target: u8[>..] = [];
        if !take_target(i, target) { return 2; }
        return rpc_live("restart", target, 0, false);
    }
    if command[..] == "remove" || command[..] == "rm" { return cmd_remove(i); }
    if command[..] == "logs" {
        var target: u8[>..] = [];
        if !take_target(i, target) { return 2; }
        i += 1;
        var tail: i64 = 100;
        while i < cli_n.len {
            if cli_arg(i) == "--tail" {
                var v: u8[>..] = [];
                if !next_val(i, v) { return 2; }
                let n, ok = parse_i64(v);
                if !ok { say_err("bad --tail"); return 2; }
                tail = n;
            } else if cli_arg(i) == "--json" { opt_json = true; }
            else { say_err(str("unknown flag ", cli_arg(i))); return 2; }
            i += 1;
        }
        return rpc_live("logs", target, tail, false);
    }
    if command[..] == "info" {
        var target: u8[>..] = [];
        if i < cli_n.len { target.append(cli_arg(i)); }
        return rpc_live("info", target, 0, true);
    }
    if command[..] == "reload" {
        if !try_probe() {
            if opt_server.len == 0 && !ensure_config() { return 1; }
            write_stdout("daemon is not running; the config loads on the next start\n");
            flush_stdout();
            return 0;
        }
        return rpc_simple("reload", "", 0, false);
    }
    if command[..] == "status" { return rpc_live("status", "", 0, false); }
    if command[..] == "operation" {
        var id: u8[>..] = [];
        if i < cli_n.len { id.append(cli_arg(i)); }
        return rpc_simple("operation", id, 0, false);
    }
    if command[..] == "shutdown" { return rpc_simple("shutdown", "", 0, false); }
    if command[..] == "import" { return cmd_import(i); }
    if command[..] == "ota" { return cmd_ota(i); }
    say_err(str("unknown command ", command));
    return 2;
}
