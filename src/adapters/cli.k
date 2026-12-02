// CLI parsing, local configuration edits, and calls to the daemon.

import std;
import os;
import json;
import net;
import cordis_cli;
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

var opt_server: u8[>..] = [];
var opt_token: u8[>..] = [];
var opt_json: bool = false;
var opt_async: bool = false;
var edited_fields: bool[25] = [false; 25];

fn say_err(msg: u8[:]) {
    write_stderr("kpm: ");
    write_stderr(msg);
    if msg.len == 0 || msg[msg.len - 1] != '\n' { write_stderr("\n"); }
    flush_stderr();
}

fn apply_root(root: u8[:], create: bool) -> bool {
    if root.len > 0 { buf_set(root_dir, root); }
    else { default_root(root_dir); }
    if !create && !file_exists(root_dir) && !is_dir(root_dir) { return true; }
    if create && !mkdir_p(root_dir) { say_err("cannot create the root directory"); return false; }
    if !is_dir(root_dir) { say_err("root is not a directory"); return false; }
    var absolute: u8[>..] = [];
    if !realpath(root_dir, absolute) { say_err("cannot resolve the root directory"); return false; }
    buf_set(root_dir, absolute);
    if !create { return true; }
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

fn basename(path: u8[:], out: u8[>..]&) {
    var i = path.len;
    while i > 0 && path[i - 1] != '/' { i -= 1; }
    out.clear();
    out.append(path[i..]);
}

struct EditValues {
    exitcodes: i64[8] = [0; 8],
    nexit: i64 = 0,
    autorestart: i64 = POLICY_UNEXPECTED,
}

fn read_exitcodes(value: u8[:], edit: EditValues&) -> bool {
    edit.nexit = 0;
    for part in split(value, ',') {
        let piece = trim(part);
        if piece.len == 0 { continue; }
        let v, ok = parse_i64(piece);
        if !ok || edit.nexit >= 8 { return false; }
        edit.exitcodes[edit.nexit] = v;
        edit.nexit += 1;
    }
    return edit.nexit > 0;
}

fn validate_edit(inv: cordis_cli::Invocation&, edit: EditValues&) -> bool {
    for entry in inv.values {
        let option = CLI_FLAGS[entry.flag];
        if option.command != CLI_ADD { continue; }
        let flag = option.name;
        let value = entry.text;
        if flag == "env" && !valid_env_assignment(value) {
            say_err("--env requires KEY=VALUE");
            return false;
        }
        if flag == "exitcodes" && !read_exitcodes(value, edit) {
            say_err("bad --exitcodes");
            return false;
        }
        if flag == "autorestart" {
            if same_word(value, "true") { edit.autorestart = POLICY_TRUE; }
            else if same_word(value, "false") { edit.autorestart = POLICY_FALSE; }
            else if same_word(value, "unexpected") { edit.autorestart = POLICY_UNEXPECTED; }
            else { say_err("autorestart is unexpected, true, or false"); return false; }
        }
    }
    return true;
}

fn apply_program_options(inv: cordis_cli::Invocation&, edit: EditValues&, pi: i64, command_at: i64) -> bool {
    let prog: Program& = programs[pi];
    for entry in inv.values {
        let option = CLI_FLAGS[entry.flag];
        if option.command != CLI_ADD { continue; }
        let flag = option.name;
        let value = entry.text;
        var key: u8[>..] = [];
        if flag == "no-autostart" { key.append("autostart"); }
        else if flag == "depends" { key.append("depends_on"); }
        else { for c in flag { key.push(if c == '-' { '_' } else { c }); } }
        let field = program_attribute(key);
        if field >= 0 { edited_fields[field] = true; }
        let number = if option.kind == cordis_cli::INTEGER {
            let parsed, _ = cordis_cli::signed_integer(value);
            parsed
        } else { 0 };
        if flag == "name" { str_set(prog.name, value); }
        else if flag == "cwd" { str_set(prog.cwd, value); }
        else if flag == "env" { str_append_cstr(prog.env_nul, value); }
        else if flag == "autostart" { prog.autostart = value == "true"; }
        else if flag == "no-autostart" { prog.autostart = value == "false"; }
        else if flag == "autorestart" { prog.autorestart = edit.autorestart; }
        else if flag == "exitcodes" {
            prog.nexit = edit.nexit;
            for i in edit.nexit { prog.exitcodes[i] = edit.exitcodes[i]; }
        }
        else if flag == "startsecs" { prog.startsecs = number; }
        else if flag == "stopsecs" { prog.stopsecs = number; }
        else if flag == "numprocs" { prog.numprocs = number; }
        else if flag == "process-name" { normalize_template(value, prog.process_name); }
        else if flag == "group" { str_set(prog.group, value); }
        else if flag == "depends" {
            str_append_cstr(prog.deps_nul, value);
            prog.ndeps += 1;
        }
        else if flag == "pre-start" { str_set(prog.pre_start, value); }
        else if flag == "post-start" { str_set(prog.post_start, value); }
        else if flag == "post-stop" { str_set(prog.post_stop, value); }
        else if flag == "every-secs" { prog.every_secs = number; }
        else if flag == "health-cmd" { str_set(prog.health_cmd, value); }
        else if flag == "health-every" { prog.health_every = number; }
        else if flag == "backoff-ms" { prog.backoff_ms = number; }
        else if flag == "retry-limit" { prog.retry_limit = number; }
        else if flag == "priority" { prog.priority = number; }
        else if flag == "user" { str_set(prog.user_name, value); }
        else if flag == "cron" { str_set(prog.cron, value); }
    }
    if command_at < inv.positionals.len {
        edited_fields[program_attribute("command")] = true;
        edited_fields[program_attribute("args")] = true;
        str_set(prog.command, inv.positionals[command_at]);
        str_clear(prog.args_nul);
        prog.nargs = 0;
        for arg in inv.positionals[(command_at + 1)..] {
            str_append_cstr(prog.args_nul, arg);
            prog.nargs += 1;
        }
    }
    if prog.name.n == 0 && prog.command.n > 0 {
        var base: u8[>..] = [];
        basename(str_get(prog.command), base);
        str_set(prog.name, base);
    }
    if !valid_name(str_get(prog.name)) { say_err("program name is missing or invalid"); return false; }
    return true;
}

fn cmd_add(inv: cordis_cli::Invocation&, edit: EditValues&) -> i64 {
    let lock = begin_edit();
    if lock == -1 { return 1; }
    defer kpm_close_fd(lock);
    if lock >= 0 && !ensure_config(true) { return 1; }
    programs.push(blank_program());
    let pi = programs.len - 1;
    if !apply_program_options(inv, edit, pi, 0) {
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

fn cmd_update(inv: cordis_cli::Invocation&, edit: EditValues&) -> i64 {
    let name = inv.positionals[0];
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
    if !apply_program_options(inv, edit, pi, 1) {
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

fn cmd_remove(target: u8[:], cascade: bool) -> i64 {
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

fn cmd_import(file: u8[:], dry: bool, replace: bool) -> i64 {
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

fn cmd_ota(url: u8[:]) -> i64 {
    if try_probe() { return rpc_simple("ota", url, 0, false); }
    if !ota_allowed(url) { say_err("rejected url"); return 1; }
    if !ensure_daemon() { return 1; }
    return rpc_simple("ota", url, 0, false);
}


// Command indices follow the order of the schema below.
let CLI_DAEMON: i64 = 1;
let CLI_CHECK: i64 = 2;
let CLI_DOCTOR: i64 = 3;
let CLI_LIST: i64 = 4;
let CLI_ADD: i64 = 5;
let CLI_UPDATE: i64 = 6;
let CLI_START: i64 = 7;
let CLI_STOP: i64 = 8;
let CLI_RESTART: i64 = 9;
let CLI_REMOVE: i64 = 10;
let CLI_LOGS: i64 = 11;
let CLI_INFO: i64 = 12;
let CLI_STATUS: i64 = 13;
let CLI_OPERATION: i64 = 14;
let CLI_RELOAD: i64 = 15;
let CLI_SHUTDOWN: i64 = 16;
let CLI_OTA: i64 = 17;
let CLI_IMPORT: i64 = 18;
let CLI_SUPERVISOR: i64 = 19;
let CLI_VERSION: i64 = 20;
let ROOT_OPTION: i64 = 0;
let SERVER_OPTION: i64 = 1;
let TOKEN_OPTION: i64 = 2;
let JSON_OPTION: i64 = 3;
let ASYNC_OPTION: i64 = 4;
let CASCADE_OPTION: i64 = 5;
let TAIL_OPTION: i64 = 6;
let DRY_RUN_OPTION: i64 = 7;
let REPLACE_OPTION: i64 = 8;

let CLI_FLAGS = [
    cordis_cli::Flag { name: "root", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "DIR",
                      summary: "Instance root (KPM_ROOT or ~/.kpm by default)", inherit: true, repeatable: true },
    cordis_cli::Flag { name: "server", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "HOST:PORT",
                      summary: "Connect to a remote daemon", inherit: true, repeatable: true },
    cordis_cli::Flag { name: "token", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "TOKEN",
                      summary: "Daemon authorization token", inherit: true, repeatable: true },
    cordis_cli::Flag { name: "json", summary: "Print daemon replies as JSON", inherit: true, repeatable: true },
    cordis_cli::Flag { name: "async", summary: "Return a process operation ID immediately",
                      inherit: true, repeatable: true },
    cordis_cli::Flag { name: "cascade", command: CLI_REMOVE, summary: "Also remove dependent programs" },
    cordis_cli::Flag { name: "tail", command: CLI_LOGS, kind: cordis_cli::INTEGER, value_name: "N",
                      summary: "Number of log lines", default_value: "100", has_default: true, repeatable: true },
    cordis_cli::Flag { name: "dry-run", command: CLI_SUPERVISOR, summary: "Render the config without saving it",
                      repeatable: true },
    cordis_cli::Flag { name: "replace", command: CLI_SUPERVISOR, summary: "Replace existing program definitions",
                      repeatable: true },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "name", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "NAME",
                      summary: "Program name" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "cwd", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "DIR",
                      summary: "Working directory" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "env", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "KEY=VALUE",
                      summary: "Add an environment variable" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "autostart", summary: "Start when the daemon starts" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "no-autostart", summary: "Wait for an explicit start" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "autorestart", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "POLICY",
                      summary: "Restart policy (unexpected, true, false)" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "exitcodes", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "CSV",
                      summary: "Expected exit codes" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "startsecs", kind: cordis_cli::INTEGER, value_name: "N",
                      summary: "Seconds to confirm a start" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "stopsecs", kind: cordis_cli::INTEGER, value_name: "N",
                      summary: "Seconds before forcing a stop" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "numprocs", kind: cordis_cli::INTEGER, value_name: "N",
                      summary: "Number of workers" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "process-name", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "TEMPLATE",
                      summary: "Worker name template" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "group", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "GROUP",
                      summary: "Program group" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "depends", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "NAME",
                      summary: "Add a dependency" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "pre-start", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "COMMAND",
                      summary: "Run before startup" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "post-start", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "COMMAND",
                      summary: "Run after startup" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "post-stop", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "COMMAND",
                      summary: "Run after shutdown" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "every-secs", kind: cordis_cli::INTEGER, value_name: "N",
                      summary: "Scheduled interval in seconds" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "health-cmd", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "COMMAND",
                      summary: "Health-check command" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "health-every", kind: cordis_cli::INTEGER, value_name: "N",
                      summary: "Health-check interval in seconds" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "backoff-ms", kind: cordis_cli::INTEGER, value_name: "N",
                      summary: "Restart backoff in milliseconds" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "retry-limit", kind: cordis_cli::INTEGER, value_name: "N",
                      summary: "Restart retry limit" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "priority", kind: cordis_cli::INTEGER, value_name: "N",
                      summary: "Start order priority" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "user", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "USER",
                      summary: "Launch as this user" },
    cordis_cli::Flag { command: CLI_ADD, repeatable: true, name: "cron", kind: cordis_cli::TEXT, allow_dash_value: true, value_name: "EXPR",
                      summary: "Cron schedule" },
];

root struct CliOptions {
    root: u8[>..] = [],
    tail: i64 = 100,
    cascade: bool = false,
    dry: bool = false,
    replace: bool = false,
}

fn dispatch_cli(inv: cordis_cli::Invocation&, opts: CliOptions&) -> i64 {
    let command = inv.command;
    if command == CLI_VERSION {
        write_stdout(str("kpm ", VERSION, "\n"));
        flush_stdout();
        return 0;
    }
    if opt_server.len > 0 {
        var host: u8[>..] = [];
        var port: i64 = 0;
        if !parse_server(host, port) { return cordis_cli::USAGE_ERROR; }
    }
    var edit = EditValues {};
    if (inv.command == CLI_ADD || inv.command == CLI_UPDATE) && !validate_edit(inv, edit) {
        return cordis_cli::USAGE_ERROR;
    }
    if !apply_root(opts.root, !opts.dry) { return 1; }
    if command == CLI_DAEMON {
        let lock = lock_root();
        if lock == -2 { say_err("daemon is already running or root is being edited"); return 1; }
        if lock < 0 { say_err("cannot lock the root"); return 1; }
        defer kpm_close_fd(lock);
        enable_lifecycle_trace();
        lifecycle_trace("config-load-begin");
        if !ensure_config(true) { return 1; }
        lifecycle_trace("config-loaded");
        return serve();
    }
    let arg = if inv.positionals.len > 0 { inv.positionals[0] } else { "" };
    if command == CLI_CHECK { return cmd_check(); }
    if command == CLI_DOCTOR { return cmd_doctor(); }
    if command == CLI_LIST { return rpc_live("list", "", 0, true); }
    if command == CLI_ADD { return cmd_add(inv, edit); }
    if command == CLI_UPDATE { return cmd_update(inv, edit); }
    if command == CLI_START { return rpc_live("start", arg, 0, false); }
    if command == CLI_STOP { return rpc_live("stop", arg, 0, false); }
    if command == CLI_RESTART { return rpc_live("restart", arg, 0, false); }
    if command == CLI_REMOVE { return cmd_remove(arg, opts.cascade); }
    if command == CLI_LOGS { return rpc_live("logs", arg, opts.tail, false); }
    if command == CLI_INFO { return rpc_live("info", arg, 0, true); }
    if command == CLI_RELOAD {
        if !try_probe() {
            if opt_server.len == 0 && !ensure_config() { return 1; }
            write_stdout("daemon is not running; the config loads on the next start\n");
            flush_stdout();
            return 0;
        }
        return rpc_simple("reload", "", 0, false);
    }
    if command == CLI_STATUS { return rpc_live("status", "", 0, false); }
    if command == CLI_OPERATION { return rpc_simple("operation", arg, 0, false); }
    if command == CLI_SHUTDOWN { return rpc_simple("shutdown", "", 0, false); }
    if command == CLI_OTA { return cmd_ota(arg); }
    if command == CLI_SUPERVISOR { return cmd_import(arg, opts.dry, opts.replace); }
    say_err("command handler is unavailable");
    return 1;
}

fn main_cli() -> i64 {
    let commands = [
        cordis_cli::Command { name: "kpm", summary: "Supervise and manage processes.", require_subcommand: true },
        cordis_cli::Command { name: "daemon", summary: "Run the supervisor in the foreground." },
        cordis_cli::Command { name: "check", summary: "Load the config and print the start order." },
        cordis_cli::Command { name: "doctor", summary: "Report config, token, and daemon health." },
        cordis_cli::Command { name: "list", alias: "ls", summary: "List supervised processes." },
        cordis_cli::Command { name: "add", summary: "Add a program.", arguments: "<COMMAND> [ARG...]",
                              min_args: 1, max_args: -1, passthrough: true },
        cordis_cli::Command { name: "update", summary: "Edit a program.", arguments: "<NAME> [COMMAND [ARG...]]",
                              min_args: 1, max_args: -1, passthrough: true, passthrough_after: 2, option_scope: CLI_ADD },
        cordis_cli::Command { name: "start", summary: "Start a program, worker, @group, or all.",
                              arguments: "<TARGET>", min_args: 1, max_args: 1 },
        cordis_cli::Command { name: "stop", summary: "Stop a program, worker, @group, or all.",
                              arguments: "<TARGET>", min_args: 1, max_args: 1 },
        cordis_cli::Command { name: "restart", summary: "Restart a program, worker, @group, or all.",
                              arguments: "<TARGET>", min_args: 1, max_args: 1 },
        cordis_cli::Command { name: "remove", alias: "rm", summary: "Remove a program or group.",
                              arguments: "<TARGET>", min_args: 1, max_args: 1 },
        cordis_cli::Command { name: "logs", summary: "Read logs for a target.",
                              arguments: "<TARGET>", min_args: 1, max_args: 1 },
        cordis_cli::Command { name: "info", summary: "Show worker details.", arguments: "[TARGET]", max_args: 1 },
        cordis_cli::Command { name: "status", summary: "Report daemon health and version." },
        cordis_cli::Command { name: "operation", summary: "Show the latest or a named operation.",
                              arguments: "[ID]", max_args: 1 },
        cordis_cli::Command { name: "reload", summary: "Reload kpm.kcl while no worker is live." },
        cordis_cli::Command { name: "shutdown", summary: "Stop the workers and shut down the daemon." },
        cordis_cli::Command { name: "ota", summary: "Fetch an HTTPS URL into run/ota.fetch.",
                              arguments: "<URL>", min_args: 1, max_args: 1 },
        cordis_cli::Command { name: "import", summary: "Import process configuration.", require_subcommand: true },
        cordis_cli::Command { name: "supervisor", parent: CLI_IMPORT, summary: "Import a Supervisor configuration.",
                              arguments: "<FILE>", min_args: 1, max_args: 1 },
        cordis_cli::Command { name: "version", summary: "Print the CLI version." },
    ];
    var app = cordis_cli::App { commands: commands[..], flags: CLI_FLAGS[..], version: VERSION, allow_dash_positionals: true };
    let argv = args();
    var inv = cordis_cli::Invocation {};
    if !cordis_cli::parse(app, argv[1..], inv) { return cordis_cli::report(app, inv); }
    if inv.action != cordis_cli::EXECUTE { return cordis_cli::render_action(app, inv); }
    if app.commands[inv.command].min_args > 0 && inv.positionals[0].len == 0 {
        say_err("the first positional argument cannot be empty");
        return cordis_cli::USAGE_ERROR;
    }
    buf_set(opt_server, cordis_cli::get(app, inv, SERVER_OPTION));
    buf_set(opt_token, cordis_cli::get(app, inv, TOKEN_OPTION));
    opt_json = cordis_cli::get_bool(app, inv, JSON_OPTION);
    opt_async = cordis_cli::get_bool(app, inv, ASYNC_OPTION);
    let tail, _ = cordis_cli::get_int(app, inv, TAIL_OPTION);
    var opts = CliOptions {
        tail: tail,
        cascade: cordis_cli::get_bool(app, inv, CASCADE_OPTION),
        dry: cordis_cli::get_bool(app, inv, DRY_RUN_OPTION),
        replace: cordis_cli::get_bool(app, inv, REPLACE_OPTION),
    };
    opts.root.append(cordis_cli::get(app, inv, ROOT_OPTION));
    return dispatch_cli(inv, opts);
}
