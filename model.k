// Program config, JSON file, Supervisor INI import, and dependency order.
// The daemon process table lives in engine.k.

import std;
import os;
import json;
import .util;

namespace kpm;

let POLICY_UNEXPECTED: i64 = 0;
let POLICY_TRUE: i64 = 1;
let POLICY_FALSE: i64 = 2;

let ST_STOPPED: i64 = 0;
let ST_STARTING: i64 = 1;
let ST_RUNNING: i64 = 2;
let ST_HEALTHY: i64 = 3;
let ST_STOPPING: i64 = 4;
let ST_BACKOFF: i64 = 5;
let ST_EXITED: i64 = 6;
let ST_FATAL: i64 = 7;

struct Program {
    name: Str = Str {},
    command: Str = Str {},
    args_nul: Str = Str {},
    nargs: i64 = 0,
    cwd: Str = Str {},
    env_nul: Str = Str {},
    autostart: bool = true,
    autorestart: i64 = 0,
    exitcodes: i64[8] = [0; 8],
    nexit: i64 = 1,
    startsecs: i64 = 1,
    stopsecs: i64 = 5,
    numprocs: i64 = 1,
    process_name: Str = Str {},
    group: Str = Str {},
    deps_nul: Str = Str {},
    ndeps: i64 = 0,
    retry_limit: i64 = 0,
    pre_start: Str = Str {},
    post_start: Str = Str {},
    post_stop: Str = Str {},
    every_secs: i64 = 0,
    health_cmd: Str = Str {},
    health_every: i64 = 5,
    backoff_ms: i64 = 1000,
    priority: i64 = 999,
    stdout_logfile: Str = Str {},
    user_name: Str = Str {},
    removed: bool = false,
}

struct Hook {
    command: Str = Str {},
    events_nul: Str = Str {},
    events_n: i64 = 0,
    programs_nul: Str = Str {},
    programs_n: i64 = 0,
    timeout_ms: i64 = 5000,
}

var root_dir: u8[>..] = [];
var cfg_host: u8[>..] = [];
var cfg_port: i64 = 9102;
var listen_port: i64 = 9102;
var cfg_token: u8[>..] = [];
var cfg_log_dir: u8[>..] = [];
var cfg_shutdown: i64 = 10;
var cfg_flap_window: i64 = 60;
var cfg_flap_threshold: i64 = 5;
var programs: Program[>..<] = [];
var hooks: Hook[>..<] = [];

fn state_name(s: i64) -> const u8[:] {
    if s == ST_STOPPED { return "STOPPED"; }
    if s == ST_STARTING { return "STARTING"; }
    if s == ST_RUNNING { return "RUNNING"; }
    if s == ST_HEALTHY { return "HEALTHY"; }
    if s == ST_STOPPING { return "STOPPING"; }
    if s == ST_BACKOFF { return "BACKOFF"; }
    if s == ST_EXITED { return "EXITED"; }
    if s == ST_FATAL { return "FATAL"; }
    return "UNKNOWN";
}

fn blank_program() -> Program { return Program {}; }

fn reset_config() {
    programs.clear();
    hooks.clear();
    text_reset();
    buf_set(cfg_host, "127.0.0.1");
    cfg_port = 9102;
    listen_port = 9102;
    cfg_token.clear();
    buf_set(cfg_log_dir, "logs");
    cfg_shutdown = 10;
    cfg_flap_window = 60;
    cfg_flap_threshold = 5;
}

fn config_path(out: u8[>..]&) { path_join(out, root_dir, "kpm.json"); }

fn run_path(name: u8[:], out: u8[>..]&) {
    var dir: u8[>..] = [];
    path_join(dir, root_dir, "run");
    path_join(out, dir, name);
}

fn resolve_path(path: u8[:], out: u8[>..]&) {
    out.clear();
    if path.len == 0 { return; }
    if path[0] == '/' { out.append(path); return; }
    path_join(out, root_dir, path);
}

fn find_program(name: u8[:]) -> i64 {
    for i in programs.len {
        if !programs[i].removed && str_eq(programs[i].name, name) { return i; }
    }
    return -1;
}

fn valid_name(s: u8[:]) -> bool {
    if s.len == 0 || s.len > 128 { return false; }
    if s == "all" { return false; }
    for i in s.len {
        let c = s[i];
        let ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.';
        if !ok { return false; }
    }
    return true;
}

fn copy_program(dst: Program&, src: Program&) {
    dst.name = src.name;
    dst.command = src.command;
    dst.args_nul = src.args_nul;
    dst.nargs = src.nargs;
    dst.cwd = src.cwd;
    dst.env_nul = src.env_nul;
    dst.autostart = src.autostart;
    dst.autorestart = src.autorestart;
    for i in 8 { dst.exitcodes[i] = src.exitcodes[i]; }
    dst.nexit = src.nexit;
    dst.startsecs = src.startsecs;
    dst.stopsecs = src.stopsecs;
    dst.numprocs = src.numprocs;
    dst.process_name = src.process_name;
    dst.group = src.group;
    dst.deps_nul = src.deps_nul;
    dst.ndeps = src.ndeps;
    dst.retry_limit = src.retry_limit;
    dst.pre_start = src.pre_start;
    dst.post_start = src.post_start;
    dst.post_stop = src.post_stop;
    dst.every_secs = src.every_secs;
    dst.health_cmd = src.health_cmd;
    dst.health_every = src.health_every;
    dst.backoff_ms = src.backoff_ms;
    dst.priority = src.priority;
    dst.stdout_logfile = src.stdout_logfile;
    dst.user_name = src.user_name;
    dst.removed = src.removed;
}

fn render_proc_name(pi: i64, num: i64, total: i64, out: Str&) {
    if programs[pi].process_name.n == 0 {
        var built: u8[>..] = [];
        built.append(str_get(programs[pi].name));
        if total > 1 {
            built.push('-');
            built.append(str(num));
        }
        str_set(out, built);
        return;
    }
    expand_name(str_get(programs[pi].process_name), str_get(programs[pi].name), num, total, str_get(programs[pi].group), out);
}

fn restart_wanted(policy: i64, code: i64, codes: i64[:]) -> bool {
    if policy == POLICY_FALSE { return false; }
    if policy == POLICY_TRUE { return true; }
    for c in codes { if c == code { return false; } }
    return true;
}

fn read_buf(r: json::Reader&, dst: u8[>..]&, scratch: u8[>..]&) {
    let s = json::read_string(r, scratch);
    buf_set(dst, s);
}

fn read_str(r: json::Reader&, dst: Str&, scratch: u8[>..]&) {
    let s = json::read_string(r, scratch);
    str_set(dst, s);
}

fn take_string_list(r: json::Reader&, buf: Str&, n: i64&, scratch: u8[>..]&, star_clears: bool) {
    str_clear(buf);
    n = 0;
    var starred = false;
    json::each_element(r) {
        let s = json::read_string(r, scratch);
        if star_clears && s == "*" { starred = true; }
        str_append_cstr(buf, s);
        n += 1;
    };
    if starred { str_clear(buf); n = 0; }
}

fn fill_program(r: json::Reader&, pi: i64) {
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "name" { read_str(r, programs[pi].name, scratch); }
        else if key == "command" { read_str(r, programs[pi].command, scratch); }
        else if key == "cwd" || key == "directory" { read_str(r, programs[pi].cwd, scratch); }
        else if key == "process_name" {
            var raw: u8[>..] = [];
            read_buf(r, raw, scratch);
            normalize_template(raw, programs[pi].process_name);
        } else if key == "group" { read_str(r, programs[pi].group, scratch); }
        else if key == "pre_start" { read_str(r, programs[pi].pre_start, scratch); }
        else if key == "post_start" { read_str(r, programs[pi].post_start, scratch); }
        else if key == "post_stop" { read_str(r, programs[pi].post_stop, scratch); }
        else if key == "health_cmd" { read_str(r, programs[pi].health_cmd, scratch); }
        else if key == "stdout_logfile" { read_str(r, programs[pi].stdout_logfile, scratch); }
        else if key == "user" { read_str(r, programs[pi].user_name, scratch); }
        else if key == "autostart" { programs[pi].autostart = json::read_bool(r); }
        else if key == "startsecs" { programs[pi].startsecs = json::read_int(r); }
        else if key == "stopsecs" || key == "stopwaitsecs" { programs[pi].stopsecs = json::read_int(r); }
        else if key == "numprocs" { programs[pi].numprocs = json::read_int(r); }
        else if key == "retry_limit" || key == "startretries" { programs[pi].retry_limit = json::read_int(r); }
        else if key == "every_secs" { programs[pi].every_secs = json::read_int(r); }
        else if key == "health_every" { programs[pi].health_every = json::read_int(r); }
        else if key == "backoff_ms" { programs[pi].backoff_ms = json::read_int(r); }
        else if key == "priority" { programs[pi].priority = json::read_int(r); }
        else if key == "autorestart" {
            let c = json::peek(r);
            if c == '"' {
                var word: u8[>..] = [];
                read_buf(r, word, scratch);
                if same_word(word, "true") { programs[pi].autorestart = POLICY_TRUE; }
                else if same_word(word, "false") { programs[pi].autorestart = POLICY_FALSE; }
                else if same_word(word, "unexpected") { programs[pi].autorestart = POLICY_UNEXPECTED; }
                else { json::fail(r, "autorestart"); }
            } else {
                let on = json::read_bool(r);
                if on { programs[pi].autorestart = POLICY_TRUE; }
                else { programs[pi].autorestart = POLICY_FALSE; }
            }
        } else if key == "args" {
            str_clear(programs[pi].args_nul);
            programs[pi].nargs = 0;
            json::each_element(r) {
                let s = json::read_string(r, scratch);
                str_append_cstr(programs[pi].args_nul, s);
                programs[pi].nargs += 1;
            };
        } else if key == "exitcodes" {
            programs[pi].nexit = 0;
            json::each_element(r) {
                let v = json::read_int(r);
                if programs[pi].nexit < 8 { programs[pi].exitcodes[programs[pi].nexit] = v; }
                programs[pi].nexit += 1;
            };
            if programs[pi].nexit > 8 { json::fail(r, "too many exitcodes"); }
        } else if key == "depends_on" {
            str_clear(programs[pi].deps_nul);
            programs[pi].ndeps = 0;
            json::each_element(r) {
                let s = json::read_string(r, scratch);
                str_append_cstr(programs[pi].deps_nul, s);
                programs[pi].ndeps += 1;
            };
        } else if key == "env" {
            str_clear(programs[pi].env_nul);
            let c = json::peek(r);
            if c == '{' {
                json::each_member(r) { k =>
                    let s = json::read_string(r, scratch);
                    str_append(programs[pi].env_nul, k);
                    str_push(programs[pi].env_nul, '=');
                    str_append(programs[pi].env_nul, s);
                    str_push(programs[pi].env_nul, 0);
                };
            } else if c == '[' {
                json::each_element(r) {
                    let s = json::read_string(r, scratch);
                    str_append_cstr(programs[pi].env_nul, s);
                };
            } else { json::fail(r, "env"); }
        } else { json::skip(r); }
    };
}

fn fill_hook(r: json::Reader&, hi: i64) {
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "command" { read_str(r, hooks[hi].command, scratch); }
        else if key == "timeout_ms" { hooks[hi].timeout_ms = json::read_int(r); }
        else if key == "timeout_secs" { hooks[hi].timeout_ms = json::read_int(r) * 1000; }
        else if key == "events" { take_string_list(r, hooks[hi].events_nul, hooks[hi].events_n, scratch, true); }
        else if key == "programs" { take_string_list(r, hooks[hi].programs_nul, hooks[hi].programs_n, scratch, true); }
        else { json::skip(r); }
    };
}

fn validate_programs(err: u8[>..]&) -> bool {
    for i in programs.len {
        if programs[i].removed { continue; }
        if !valid_name(str_get(programs[i].name)) {
            err.clear();
            err.append(str("invalid program name '", str_get(programs[i].name), "'"));
            return false;
        }
        if programs[i].command.n == 0 {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " has no command"));
            return false;
        }
        if programs[i].numprocs < 1 || programs[i].numprocs > 64 {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " numprocs must be 1..64"));
            return false;
        }
        if programs[i].nexit < 1 || programs[i].nexit > 8 {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " needs 1..8 exitcodes"));
            return false;
        }
        if programs[i].startsecs < 0 || programs[i].stopsecs < 0 || programs[i].backoff_ms < 0 || programs[i].every_secs < 0 {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " has a negative timing field"));
            return false;
        }
        for j in i {
            if programs[j].removed { continue; }
            if str_eq_str(programs[j].name, programs[i].name) {
                err.clear();
                err.append(str("duplicate program ", str_get(programs[i].name)));
                return false;
            }
        }
    }
    for i in programs.len {
        if programs[i].removed { continue; }
        var d = 0;
        while d < programs[i].ndeps {
            var nm: u8[>..] = [];
            if !nth_cstr(str_get(programs[i].deps_nul), d, nm) || !valid_name(nm) || find_program(nm) < 0 {
                err.clear();
                err.append(str("program ", str_get(programs[i].name), " depends on unknown '", nm, "'"));
                return false;
            }
            d += 1;
        }
    }
    return true;
}

fn load_config_text(text_in: u8[:], err: u8[>..]&) -> bool {
    reset_config();
    err.clear();
    var r = json::reader(text_in);
    json::each_member(r) { key =>
        if key == "server" {
            json::each_member(r) { sk =>
                if sk == "host" {
                    var scratch: u8[>..] = [];
                    read_buf(r, cfg_host, scratch);
                } else if sk == "port" { cfg_port = json::read_int(r); listen_port = cfg_port; }
                else if sk == "token" {
                    var scratch: u8[>..] = [];
                    read_buf(r, cfg_token, scratch);
                } else if sk == "shutdown_timeout" { cfg_shutdown = json::read_int(r); }
                else if sk == "flapping_window" { cfg_flap_window = json::read_int(r); }
                else if sk == "flapping_threshold" { cfg_flap_threshold = json::read_int(r); }
                else { json::skip(r); }
            };
        } else if key == "storage" {
            json::each_member(r) { sk =>
                if sk == "log_dir" {
                    var scratch: u8[>..] = [];
                    read_buf(r, cfg_log_dir, scratch);
                } else { json::skip(r); }
            };
        } else if key == "programs" {
            json::each_element(r) {
                programs.push(blank_program());
                fill_program(r, programs.len - 1);
            };
        } else if key == "event_hooks" {
            json::each_element(r) {
                hooks.push(Hook {});
                fill_hook(r, hooks.len - 1);
            };
        } else { json::skip(r); }
    };
    if !json::finish(r) {
        let msg = json::message(r);
        err.clear();
        err.append(msg);
        reset_config();
        return false;
    }
    if cfg_port < 0 || cfg_port > 65535 {
        err.append("port out of range");
        reset_config();
        return false;
    }
    if !validate_programs(err) {
        reset_config();
        return false;
    }
    listen_port = cfg_port;
    return true;
}

fn load_config_file(err: u8[>..]&) -> bool {
    var path: u8[>..] = [];
    config_path(path);
    var body: u8[>..] = [];
    if !read_file(path, body) {
        err.clear();
        err.append("cannot read ");
        err.append(path);
        return false;
    }
    return load_config_text(body, err);
}

fn emit_cstr_array(out: u8[>..]&, buf: Str, n: i64) {
    out.push('[');
    var i = 0;
    let bytes = str_get(buf);
    while i < n {
        if i > 0 { out.push(','); }
        var tmp: u8[>..] = [];
        nth_cstr(bytes, i, tmp);
        json_string(out, tmp);
        i += 1;
    }
    out.push(']');
}

fn emit_env(out: u8[>..]&, buf: Str) {
    out.push('{');
    let bytes = str_get(buf);
    var i = 0;
    var first = true;
    while i < bytes.len {
        let start = i;
        while i < bytes.len && bytes[i] != 0 { i += 1; }
        let piece = bytes[start..i];
        var eq = -1;
        for k in piece.len { if piece[k] == '=' { eq = k; break; } }
        if eq > 0 {
            if !first { out.push(','); }
            first = false;
            json_string(out, piece[..eq]);
            out.push(':');
            json_string(out, piece[eq + 1..]);
        }
        if i < bytes.len && bytes[i] == 0 { i += 1; }
    }
    out.push('}');
}

fn emit_program(out: u8[>..]&, p: Program&) {
    out.append("{\n      \"name\": ");
    json_string(out, str_get(p.name));
    out.append(",\n      \"command\": ");
    json_string(out, str_get(p.command));
    out.append(",\n      \"args\": ");
    emit_cstr_array(out, p.args_nul, p.nargs);
    out.append(",\n      \"cwd\": ");
    json_string(out, str_get(p.cwd));
    out.append(",\n      \"env\": ");
    emit_env(out, p.env_nul);
    out.append(",\n      \"autostart\": ");
    if p.autostart { out.append("true"); } else { out.append("false"); }
    out.append(",\n      \"autorestart\": ");
    if p.autorestart == POLICY_TRUE { json_string(out, "true"); }
    else if p.autorestart == POLICY_FALSE { json_string(out, "false"); }
    else { json_string(out, "unexpected"); }
    out.append(",\n      \"exitcodes\": [");
    var e = 0;
    while e < p.nexit && e < 8 {
        if e > 0 { out.push(','); }
        out.append(str(p.exitcodes[e]));
        e += 1;
    }
    out.append("],\n      \"startsecs\": ");
    out.append(str(p.startsecs));
    out.append(",\n      \"stopsecs\": ");
    out.append(str(p.stopsecs));
    out.append(",\n      \"numprocs\": ");
    out.append(str(p.numprocs));
    out.append(",\n      \"process_name\": ");
    json_string(out, str_get(p.process_name));
    out.append(",\n      \"group\": ");
    json_string(out, str_get(p.group));
    out.append(",\n      \"depends_on\": ");
    emit_cstr_array(out, p.deps_nul, p.ndeps);
    out.append(",\n      \"retry_limit\": ");
    out.append(str(p.retry_limit));
    out.append(",\n      \"pre_start\": ");
    json_string(out, str_get(p.pre_start));
    out.append(",\n      \"post_start\": ");
    json_string(out, str_get(p.post_start));
    out.append(",\n      \"post_stop\": ");
    json_string(out, str_get(p.post_stop));
    out.append(",\n      \"every_secs\": ");
    out.append(str(p.every_secs));
    out.append(",\n      \"health_cmd\": ");
    json_string(out, str_get(p.health_cmd));
    out.append(",\n      \"health_every\": ");
    out.append(str(p.health_every));
    out.append(",\n      \"backoff_ms\": ");
    out.append(str(p.backoff_ms));
    out.append(",\n      \"priority\": ");
    out.append(str(p.priority));
    out.append(",\n      \"stdout_logfile\": ");
    json_string(out, str_get(p.stdout_logfile));
    out.append(",\n      \"user\": ");
    json_string(out, str_get(p.user_name));
    out.append("\n    }");
}

fn write_config(out: u8[>..]&) {
    out.clear();
    out.append("{\n  \"server\": {\n    \"host\": ");
    json_string(out, cfg_host);
    out.append(",\n    \"port\": ");
    out.append(str(cfg_port));
    out.append(",\n    \"token\": ");
    json_string(out, cfg_token);
    out.append(",\n    \"shutdown_timeout\": ");
    out.append(str(cfg_shutdown));
    out.append(",\n    \"flapping_window\": ");
    out.append(str(cfg_flap_window));
    out.append(",\n    \"flapping_threshold\": ");
    out.append(str(cfg_flap_threshold));
    out.append("\n  },\n  \"storage\": {\n    \"log_dir\": ");
    json_string(out, cfg_log_dir);
    out.append("\n  },\n  \"programs\": [");
    var first = true;
    for i in programs.len {
        if programs[i].removed { continue; }
        if !first { out.push(','); }
        first = false;
        out.append("\n    ");
        emit_program(out, programs[i]);
    }
    out.append("\n  ],\n  \"event_hooks\": [");
    first = true;
    for i in hooks.len {
        if !first { out.push(','); }
        first = false;
        out.append("\n    {\"command\": ");
        json_string(out, str_get(hooks[i].command));
        out.append(", \"events\": ");
        if hooks[i].events_n == 0 { out.append("[\"*\"]"); }
        else { emit_cstr_array(out, hooks[i].events_nul, hooks[i].events_n); }
        out.append(", \"programs\": ");
        if hooks[i].programs_n == 0 { out.append("[\"*\"]"); }
        else { emit_cstr_array(out, hooks[i].programs_nul, hooks[i].programs_n); }
        out.append(", \"timeout_ms\": ");
        out.append(str(hooks[i].timeout_ms));
        out.push('}');
    }
    out.append("\n  ]\n}\n");
}

fn save_config() -> bool {
    var path: u8[>..] = [];
    config_path(path);
    var body: u8[>..] = [];
    write_config(body);
    if !write_file_atomic(path, body) { return false; }
    chmod(path, 384);
    return true;
}

// 1 = seeds filled, 0 = name not found, -1 = empty target, -2 = unknown group.
fn collect_seeds(target: u8[:], seeds: i64[>..<]&) -> i64 {
    seeds.clear();
    if target.len == 0 { return -1; }
    if target == "all" {
        for i in programs.len { if !programs[i].removed { seeds.push(i); } }
        return 1;
    }
    if target[0] == '@' {
        let g = target[1..];
        for i in programs.len {
            if !programs[i].removed && str_eq(programs[i].group, g) { seeds.push(i); }
        }
        if seeds.len == 0 { return -2; }
        return 1;
    }
    let pi = find_program(target);
    if pi < 0 { return 0; }
    seeds.push(pi);
    return 1;
}

// `downstream` adds programs that depend on the seeds (stop set). Otherwise
// the set grows toward dependencies (start set). Order is dependencies first.
fn order_programs(seeds: i64[:], downstream: bool, order: i64[>..<]&, err: u8[>..]&) -> bool {
    order.clear();
    err.clear();
    var want: i64[>..<] = [];
    for i in programs.len { want.push(0); }
    for s in seeds {
        if s >= 0 && s < programs.len && !programs[s].removed { want[s] = 1; }
    }
    var changed = true;
    while changed {
        changed = false;
        if downstream {
            for i in programs.len {
                if programs[i].removed || want[i] == 1 { continue; }
                var d = 0;
                while d < programs[i].ndeps {
                    var nm: u8[>..] = [];
                    if nth_cstr(str_get(programs[i].deps_nul), d, nm) {
                        let di = find_program(nm);
                        if di >= 0 && want[di] == 1 { want[i] = 1; changed = true; }
                    }
                    d += 1;
                }
            }
        } else {
            for i in programs.len {
                if want[i] != 1 { continue; }
                var d = 0;
                while d < programs[i].ndeps {
                    var nm: u8[>..] = [];
                    if !nth_cstr(str_get(programs[i].deps_nul), d, nm) { d += 1; continue; }
                    let di = find_program(nm);
                    if di < 0 {
                        err.append(str("unknown dependency ", nm, " of ", str_get(programs[i].name)));
                        return false;
                    }
                    if want[di] == 0 { want[di] = 1; changed = true; }
                    d += 1;
                }
            }
        }
    }
    var indeg: i64[>..<] = [];
    for i in programs.len { indeg.push(0); }
    for i in programs.len {
        if want[i] != 1 { continue; }
        var d = 0;
        while d < programs[i].ndeps {
            var nm: u8[>..] = [];
            if nth_cstr(str_get(programs[i].deps_nul), d, nm) {
                let di = find_program(nm);
                if di >= 0 && want[di] == 1 { indeg[i] += 1; }
            }
            d += 1;
        }
    }
    var left = 0;
    for i in programs.len { if want[i] == 1 { left += 1; } }
    while left > 0 {
        var pick = -1;
        for i in programs.len {
            if want[i] != 1 || indeg[i] != 0 { continue; }
            if pick < 0 || programs[i].priority < programs[pick].priority { pick = i; }
            else if programs[i].priority == programs[pick].priority && i < pick { pick = i; }
        }
        if pick < 0 {
            err.append("dependency cycle");
            return false;
        }
        order.push(pick);
        want[pick] = 2;
        left -= 1;
        for i in programs.len {
            if want[i] != 1 { continue; }
            var d = 0;
            while d < programs[i].ndeps {
                var nm: u8[>..] = [];
                if nth_cstr(str_get(programs[i].deps_nul), d, nm) {
                    let di = find_program(nm);
                    if di == pick { indeg[i] -= 1; }
                }
                d += 1;
            }
        }
    }
    return true;
}

struct StagedGroup { name: Str = Str {}, members: Str = Str {}, n: i64 = 0 }

fn apply_ini_key(pi: i64, key: u8[:], value: u8[:], err: u8[>..]&) -> bool {
    if key == "command" {
        split_command_line(value, programs[pi].command, programs[pi].args_nul, programs[pi].nargs);
        if programs[pi].command.n == 0 {
            err.append("empty command");
            return false;
        }
    } else if key == "directory" { str_set(programs[pi].cwd, value); }
    else if key == "autostart" { programs[pi].autostart = same_word(value, "true") || value == "1" || same_word(value, "yes"); }
    else if key == "autorestart" {
        if same_word(value, "true") { programs[pi].autorestart = POLICY_TRUE; }
        else if same_word(value, "false") { programs[pi].autorestart = POLICY_FALSE; }
        else { programs[pi].autorestart = POLICY_UNEXPECTED; }
    } else if key == "startsecs" {
        let v, ok = parse_i64(value);
        if !ok { err.append("bad startsecs"); return false; }
        programs[pi].startsecs = v;
    } else if key == "stopwaitsecs" || key == "stopsecs" {
        let v, ok = parse_i64(value);
        if !ok { err.append("bad stopwaitsecs"); return false; }
        programs[pi].stopsecs = v;
    } else if key == "numprocs" {
        let v, ok = parse_i64(value);
        if !ok { err.append("bad numprocs"); return false; }
        programs[pi].numprocs = v;
    } else if key == "priority" {
        let v, ok = parse_i64(value);
        if !ok { err.append("bad priority"); return false; }
        programs[pi].priority = v;
    } else if key == "startretries" {
        let v, ok = parse_i64(value);
        if !ok { err.append("bad startretries"); return false; }
        programs[pi].retry_limit = v;
    } else if key == "user" { str_set(programs[pi].user_name, value); }
    else if key == "stdout_logfile" { str_set(programs[pi].stdout_logfile, value); }
    else if key == "process_name" { normalize_template(value, programs[pi].process_name); }
    else if key == "exitcodes" {
        programs[pi].nexit = 0;
        let parts = split(value, ',');
        for part in parts {
            let piece = trim(part);
            if piece.len == 0 { continue; }
            let v, ok = parse_i64(piece);
            if !ok || programs[pi].nexit >= 8 { err.append("bad exitcodes"); return false; }
            programs[pi].exitcodes[programs[pi].nexit] = v;
            programs[pi].nexit += 1;
        }
    } else if key == "environment" {
        str_clear(programs[pi].env_nul);
        var tok: u8[>..] = [];
        var quote = false;
        for i in value.len {
            let c = value[i];
            if c == '"' { quote = !quote; tok.push(c); continue; }
            if c == ',' && !quote {
                let piece = trim(tok);
                if piece.len > 0 { str_append_cstr(programs[pi].env_nul, piece); }
                tok.clear();
            } else { tok.push(c); }
        }
        let piece = trim(tok);
        if piece.len > 0 { str_append_cstr(programs[pi].env_nul, piece); }
    }
    return true;
}

// Merge Supervisor program sections into `programs`. Returns how many
// programs were inserted or replaced, or -1 on a syntax error.
fn import_ini_text(src: u8[:], replace: bool, err: u8[>..]&) -> i64 {
    err.clear();
    var groups: StagedGroup[>..<] = [];
    var section = 0;
    var pi = -1;
    var added = 0;
    let lines = split(src, '\n');
    for raw in lines {
        var line = strip_inline_comment(raw);
        if line.len > 0 && line[line.len - 1] == '\r' { line = line[..line.len - 1]; }
        line = trim(line);
        if line.len == 0 || line[0] == '#' || line[0] == ';' { continue; }
        if line[0] == '[' {
            if line[line.len - 1] != ']' { err.append(str("bad section ", line)); return -1; }
            let body = line[1..line.len - 1];
            section = 0;
            pi = -1;
            if starts_with(body, "program:") {
                let nm = trim(body[8..]);
                if !valid_name(nm) { err.append(str("bad program name ", nm)); return -1; }
                let existing = find_program(nm);
                if existing >= 0 && !replace { section = 0; continue; }
                if existing >= 0 { pi = existing; }
                else {
                    programs.push(blank_program());
                    pi = programs.len - 1;
                    str_set(programs[pi].name, nm);
                }
                section = 1;
                added += 1;
            } else if starts_with(body, "group:") {
                groups.push(StagedGroup {});
                str_set(groups[groups.len - 1].name, trim(body[6..]));
                section = 2;
            } else { section = 0; }
            continue;
        }
        let key, value, ok = split_once(line, '=');
        if !ok { err.append(str("expected key=value in ", line)); return -1; }
        let k = trim(key);
        let v = trim(value);
        if section == 1 && pi >= 0 {
            if !apply_ini_key(pi, k, v, err) { return -1; }
        } else if section == 2 && groups.len > 0 && k == "programs" {
            let parts = split(v, ',');
            for part in parts {
                let piece = trim(part);
                if piece.len == 0 { continue; }
                str_append_cstr(groups[groups.len - 1].members, piece);
                groups[groups.len - 1].n += 1;
            }
        }
    }
    for g in groups.len {
        var m = 0;
        while m < groups[g].n {
            var nm: u8[>..] = [];
            if nth_cstr(str_get(groups[g].members), m, nm) {
                let at = find_program(nm);
                if at >= 0 { str_set(programs[at].group, str_get(groups[g].name)); }
            }
            m += 1;
        }
    }
    if !validate_programs(err) { return -1; }
    return added;
}
