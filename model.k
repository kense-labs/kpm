// Program config, KCL file, Supervisor INI import, and dependency order.
// The daemon process table lives in engine.k. The TCP control plane stays JSON.

import std;
import os;
import json;
import dictionary;
import .util;
import .kcl;
import .cron;
import .native;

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
let MAX_INSTANCES: i64 = 4096;

struct Program {
    id: i64 = 0,
    version: i64 = 1,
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
    cron: Str = Str {},
    cron_spec: CronSpec = CronSpec {},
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
var cfg_port: i64 = 10086;
var listen_port: i64 = 10086;
var cfg_token: u8[>..] = [];
var cfg_log_dir: u8[>..] = [];
var cfg_source: u8[>..] = [];
var cfg_source_loaded: bool = false;
var cfg_shutdown: i64 = 10;
var cfg_flap_window: i64 = 60;
var cfg_flap_threshold: i64 = 5;
var programs: Program[>..<] = [];
var hooks: Hook[>..<] = [];
var program_index: dictionary<u64, i64> = dictionary<u64, i64> {};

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

fn reset_config(keep_text: bool = false) {
    programs.clear();
    hooks.clear();
    clear(program_index);
    if !keep_text { text_reset(); }
    buf_set(cfg_host, "127.0.0.1");
    cfg_port = 10086;
    listen_port = 10086;
    cfg_token.clear();
    cfg_source.clear();
    cfg_source_loaded = false;
    buf_set(cfg_log_dir, "logs");
    cfg_shutdown = 10;
    cfg_flap_window = 60;
    cfg_flap_threshold = 5;
}

fn config_path(out: u8[>..]&) { path_join(out, root_dir, "kpm.kcl"); }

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
    let hit = dict_probe(program_index, hash(name));
    if hit >= 0 {
        let i = program_index.slots[hit].val;
        if i < programs.len && !programs[i].removed && str_eq(programs[i].name, name) { return i; }
    }
    for i in programs.len {
        if !programs[i].removed && str_eq(programs[i].name, name) { return i; }
    }
    return -1;
}

fn rebuild_program_index() {
    clear(program_index);
    for i in programs.len {
        if !programs[i].removed { insert(program_index, hash(str_get(programs[i].name)), i); }
    }
}

// A fetch URL must be lowercase https, with a host and no userinfo.
fn ota_allowed(url: u8[:]) -> bool {
    let prefix = "https://";
    if url.len <= prefix.len { return false; }
    if url[..prefix.len] != prefix { return false; }
    for i in url.len {
        let c = url[i];
        if c <= 32 || c == 127 { return false; }
    }
    var i = prefix.len;
    let host_at = i;
    while i < url.len && url[i] != '/' && url[i] != '?' && url[i] != '#' {
        if url[i] == '@' { return false; }
        i += 1;
    }
    if i == host_at { return false; }
    var host_end = i;
    var j = host_at;
    while j < i {
        if url[j] == ':' { host_end = j; break; }
        j += 1;
    }
    return host_end > host_at;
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
    dst.id = src.id;
    dst.version = src.version;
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
    dst.cron = src.cron;
    dst.cron_spec = src.cron_spec;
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
    if has_nul(s) { json::fail(r, "unexpected NUL byte"); return; }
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

fn fill_program(r: json::Reader&, pi: i64, append_lists: bool = false) {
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
        else if key == "cron" { read_str(r, programs[pi].cron, scratch); }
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
                if has_nul(s) { json::fail(r, "unexpected NUL byte in argv"); }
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
            if !append_lists {
                str_clear(programs[pi].deps_nul);
                programs[pi].ndeps = 0;
            }
            json::each_element(r) {
                let s = json::read_string(r, scratch);
                if has_nul(s) { json::fail(r, "unexpected NUL byte in dependency"); }
                str_append_cstr(programs[pi].deps_nul, s);
                programs[pi].ndeps += 1;
            };
        } else if key == "env" {
            if !append_lists { str_clear(programs[pi].env_nul); }
            let c = json::peek(r);
            if c == '{' {
                json::each_member(r) { k =>
                    let s = json::read_string(r, scratch);
                    if !valid_env_key(k) || has_nul(s) { json::fail(r, "invalid environment entry"); }
                    str_append(programs[pi].env_nul, k);
                    str_push(programs[pi].env_nul, '=');
                    str_append(programs[pi].env_nul, s);
                    str_push(programs[pi].env_nul, 0);
                };
            } else if c == '[' {
                json::each_element(r) {
                    let s = json::read_string(r, scratch);
                    if !valid_env_assignment(s) { json::fail(r, "expected an environment KEY=VALUE"); }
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
    if !validate_program_fields(err) { return false; }
    var seeds: i64[>..<] = [];
    collect_seeds("all", seeds);
    var order: i64[>..<] = [];
    if !order_programs(seeds, false, order, err) { return false; }

    let mark = text.len;
    defer text.resize(mark);
    var names: dictionary<u8[..128], bool> = dictionary<u8[..128], bool> {};
    for pi in order {
        let total = programs[pi].numprocs;
        for num in total {
            var name = Str {};
            render_proc_name(pi, num, total, name);
            if !valid_name(str_get(name)) {
                err.append(str("invalid process name for ", str_get(programs[pi].name)));
                return false;
            }
            let owner = find_program(str_get(name));
            if owner >= 0 && owner != pi {
                err.append(str("process name conflicts with program ", str_get(name)));
                return false;
            }
            var key: u8[..128] = [];
            key.append(str_get(name));
            if !insert(names, key, true) {
                err.append(str("duplicate process name ", str_get(name)));
                return false;
            }
        }
    }
    return true;
}

fn validate_program_fields(err: u8[>..]&) -> bool {
    var instances = 0;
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
        instances += programs[i].numprocs;
        if instances > MAX_INSTANCES {
            err.append(str("configuration exceeds ", MAX_INSTANCES, " process instances"));
            return false;
        }
        if programs[i].nexit < 1 || programs[i].nexit > 8 {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " needs 1..8 exitcodes"));
            return false;
        }
        if programs[i].startsecs < 0 || programs[i].stopsecs < 0 || programs[i].backoff_ms < 0 ||
           programs[i].every_secs < 0 || programs[i].health_every < 0 || programs[i].retry_limit < 0 {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " has a negative timing field"));
            return false;
        }
        if programs[i].startsecs > 86400 || programs[i].stopsecs > 86400 || programs[i].backoff_ms > 86400000 ||
           programs[i].every_secs > 31536000 || programs[i].health_every > 31536000 {
            err.append(str("timing field out of range for ", str_get(programs[i].name)));
            return false;
        }
        if programs[i].cron.n > 0 && !cron_parse(str_get(programs[i].cron), programs[i].cron_spec) {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " has an invalid cron expression"));
            return false;
        }
        if find_program(str_get(programs[i].name)) != i {
            err.clear();
            err.append(str("duplicate program ", str_get(programs[i].name)));
            return false;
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

fn load_server_block(err: u8[>..]&) -> bool {
    if !kcl_expect_lbrace(err) { return false; }
    while !kcl_at_rbrace() {
        var key: u8[>..] = [];
        let which = kcl_next_key(key, err);
        if which < 0 { return false; }
        if which == 0 { break; }
        if which == 2 { return kcl_fail(err, "unexpected block"); }
        if key == "host" {
            var v: u8[>..] = [];
            if !kcl_take_string(v, err) { return false; }
            if v.len > 2 && v[0] == '[' && v[v.len - 1] == ']' { buf_set(cfg_host, v[1..v.len - 1]); }
            else { buf_set(cfg_host, v); }
        } else if key == "port" {
            var n: i64 = 0;
            if !kcl_take_int(n, err) { return false; }
            cfg_port = n;
            listen_port = n;
        } else if key == "token" {
            let expression = kcl_kind() == KC_IDENT;
            var v: u8[>..] = [];
            if !kcl_take_string(v, err) { return false; }
            if expression && v.len == 0 { return kcl_fail(err, "token expression resolved to an empty value"); }
            buf_set(cfg_token, v);
        } else if key == "shutdown_timeout" {
            var n: i64 = 0;
            if !kcl_take_int(n, err) { return false; }
            cfg_shutdown = n;
        } else if key == "flapping_window" {
            var n: i64 = 0;
            if !kcl_take_int(n, err) { return false; }
            cfg_flap_window = n;
        } else if key == "flapping_threshold" {
            var n: i64 = 0;
            if !kcl_take_int(n, err) { return false; }
            cfg_flap_threshold = n;
        } else { return kcl_fail(err, str("unknown attribute ", key)); }
    }
    return kcl_take_rbrace(err);
}

fn load_storage_block(err: u8[>..]&) -> bool {
    if !kcl_expect_lbrace(err) { return false; }
    while !kcl_at_rbrace() {
        var key: u8[>..] = [];
        let which = kcl_next_key(key, err);
        if which < 0 { return false; }
        if which == 0 { break; }
        if which == 2 { return kcl_fail(err, "unexpected block"); }
        if key == "log_dir" {
            var v: u8[>..] = [];
            if !kcl_take_string(v, err) { return false; }
            buf_set(cfg_log_dir, v);
        } else { return kcl_fail(err, str("unknown attribute ", key)); }
    }
    return kcl_take_rbrace(err);
}

fn apply_autorestart(word: u8[:], pi: i64, err: u8[>..]&) -> bool {
    if same_word(word, "true") { programs[pi].autorestart = POLICY_TRUE; return true; }
    if same_word(word, "false") { programs[pi].autorestart = POLICY_FALSE; return true; }
    if same_word(word, "unexpected") { programs[pi].autorestart = POLICY_UNEXPECTED; return true; }
    return kcl_fail(err, "autorestart");
}

fn load_program_attr(pi: i64, key: u8[:], nested: bool, err: u8[>..]&) -> bool {
    if nested {
        if key == "env" { return kcl_take_env_body(programs[pi].env_nul, err); }
        return kcl_fail(err, "unexpected block");
    }
    if key == "name" {
        var v: u8[>..] = [];
        if !kcl_take_string(v, err) { return false; }
        if v != str_get(programs[pi].name) { return kcl_fail(err, "program name does not match its label"); }
        return true;
    }
    if key == "command" {
        var v: u8[>..] = [];
        if !kcl_take_string(v, err) { return false; }
        str_set(programs[pi].command, v);
        return true;
    }
    if key == "cwd" || key == "directory" {
        var v: u8[>..] = [];
        if !kcl_take_string(v, err) { return false; }
        str_set(programs[pi].cwd, v);
        return true;
    }
    if key == "process_name" {
        var v: u8[>..] = [];
        if !kcl_take_string(v, err) { return false; }
        normalize_template(v, programs[pi].process_name);
        return true;
    }
    if key == "group" || key == "pre_start" || key == "post_start" || key == "post_stop" || key == "health_cmd" || key == "stdout_logfile" || key == "user" || key == "cron" {
        var v: u8[>..] = [];
        if !kcl_take_string(v, err) { return false; }
        if key == "group" { str_set(programs[pi].group, v); }
        else if key == "pre_start" { str_set(programs[pi].pre_start, v); }
        else if key == "post_start" { str_set(programs[pi].post_start, v); }
        else if key == "post_stop" { str_set(programs[pi].post_stop, v); }
        else if key == "health_cmd" { str_set(programs[pi].health_cmd, v); }
        else if key == "stdout_logfile" { str_set(programs[pi].stdout_logfile, v); }
        else if key == "cron" { str_set(programs[pi].cron, v); }
        else { str_set(programs[pi].user_name, v); }
        return true;
    }
    if key == "autostart" {
        var on = false;
        if !kcl_take_bool(on, err) { return false; }
        programs[pi].autostart = on;
        return true;
    }
    if key == "autorestart" {
        if kcl_kind() == KC_TRUE { programs[pi].autorestart = POLICY_TRUE; kcl_adv(); return true; }
        if kcl_kind() == KC_FALSE { programs[pi].autorestart = POLICY_FALSE; kcl_adv(); return true; }
        var word: u8[>..] = [];
        if !kcl_take_string(word, err) { return false; }
        return apply_autorestart(word, pi, err);
    }
    if key == "startsecs" || key == "stopsecs" || key == "stopwaitsecs" || key == "numprocs" || key == "retry_limit" || key == "startretries" || key == "every_secs" || key == "health_every" || key == "backoff_ms" || key == "priority" {
        var n: i64 = 0;
        if !kcl_take_int(n, err) { return false; }
        if key == "startsecs" { programs[pi].startsecs = n; }
        else if key == "stopsecs" || key == "stopwaitsecs" { programs[pi].stopsecs = n; }
        else if key == "numprocs" { programs[pi].numprocs = n; }
        else if key == "retry_limit" || key == "startretries" { programs[pi].retry_limit = n; }
        else if key == "every_secs" { programs[pi].every_secs = n; }
        else if key == "health_every" { programs[pi].health_every = n; }
        else if key == "backoff_ms" { programs[pi].backoff_ms = n; }
        else { programs[pi].priority = n; }
        return true;
    }
    if key == "args" {
        var n: i64 = 0;
        if !kcl_take_string_list(programs[pi].args_nul, n, err) { return false; }
        programs[pi].nargs = n;
        return true;
    }
    if key == "exitcodes" {
        var n: i64 = 0;
        if !kcl_take_exitcodes(programs[pi].exitcodes, n, err) { return false; }
        programs[pi].nexit = n;
        return true;
    }
    if key == "depends_on" {
        var n: i64 = 0;
        if !kcl_take_string_list(programs[pi].deps_nul, n, err) { return false; }
        programs[pi].ndeps = n;
        return true;
    }
    if key == "env" { return kcl_take_env(programs[pi].env_nul, err); }
    return kcl_fail(err, str("unknown attribute ", key));
}

struct AttributeSpan { field: i64 = -1, from: i64 = 0, to: i64 = 0 }

fn program_attribute(key: u8[:]) -> i64 {
    var canonical: u8[>..] = [];
    if key == "directory" { canonical.append("cwd"); }
    else if key == "stopwaitsecs" { canonical.append("stopsecs"); }
    else if key == "startretries" { canonical.append("retry_limit"); }
    else { canonical.append(key); }
    for i in PROGRAM_ATTRIBUTES.len {
        if PROGRAM_ATTRIBUTES[i] == canonical { return i; }
    }
    return -1;
}

fn load_program_block(err: u8[>..]&, spans: AttributeSpan[>..<]&, preserve: bool) -> bool {
    if kcl_kind() != KC_STRING { return kcl_fail(err, "program needs a name"); }
    var label: u8[>..] = [];
    kcl_copy(label);
    kcl_adv();
    if !kcl_expect_lbrace(err) { return false; }
    programs.push(blank_program());
    let pi = programs.len - 1;
    str_set(programs[pi].name, label);
    while !kcl_at_rbrace() {
        let from = kc_from[kc_i];
        var key: u8[>..] = [];
        let which = kcl_next_key(key, err);
        if which < 0 { return false; }
        if which == 0 { break; }
        if !load_program_attr(pi, key, which == 2, err) { return false; }
        if preserve {
            let field = program_attribute(key);
            if field >= 0 { spans.push(AttributeSpan { field: field, from: from, to: kc_to[kc_i - 1] }); }
        }
    }
    return kcl_take_rbrace(err);
}

fn hook_list_star(buf: Str&, n: i64&) {
    if cstr_has(str_get(buf), n, "*") {
        str_clear(buf);
        n = 0;
    }
}

fn load_hook_block(err: u8[>..]&) -> bool {
    if !kcl_expect_lbrace(err) { return false; }
    hooks.push(Hook {});
    let hi = hooks.len - 1;
    while !kcl_at_rbrace() {
        var key: u8[>..] = [];
        let which = kcl_next_key(key, err);
        if which < 0 { return false; }
        if which == 0 { break; }
        if which == 2 { return kcl_fail(err, "unexpected block"); }
        if key == "command" {
            var v: u8[>..] = [];
            if !kcl_take_string(v, err) { return false; }
            str_set(hooks[hi].command, v);
        } else if key == "timeout_ms" {
            var n: i64 = 0;
            if !kcl_take_int(n, err) { return false; }
            if n < 0 || n > 86400000 { return kcl_fail(err, "hook timeout_ms out of range"); }
            hooks[hi].timeout_ms = n;
        } else if key == "timeout_secs" {
            var n: i64 = 0;
            if !kcl_take_int(n, err) { return false; }
            if n < 0 || n > 86400 { return kcl_fail(err, "hook timeout_secs out of range"); }
            hooks[hi].timeout_ms = n * 1000;
        } else if key == "events" {
            var n: i64 = 0;
            if !kcl_take_string_list(hooks[hi].events_nul, n, err) { return false; }
            hooks[hi].events_n = n;
            hook_list_star(hooks[hi].events_nul, hooks[hi].events_n);
        } else if key == "programs" {
            var n: i64 = 0;
            if !kcl_take_string_list(hooks[hi].programs_nul, n, err) { return false; }
            hooks[hi].programs_n = n;
            hook_list_star(hooks[hi].programs_nul, hooks[hi].programs_n);
        } else { return kcl_fail(err, str("unknown attribute ", key)); }
    }
    return kcl_take_rbrace(err);
}

fn parse_config_text(text_in: u8[:], err: u8[>..]&) -> bool {
    err.clear();
    if !kcl_prepare(text_in, err) { return false; }
    while !kcl_eof() {
        var name: u8[>..] = [];
        if !kcl_block_name(name, err) { return false; }
        var ok = false;
        if name == "server" { ok = load_server_block(err); }
        else if name == "storage" { ok = load_storage_block(err); }
        else if name == "program" {
            var spans: AttributeSpan[>..<] = [];
            ok = load_program_block(err, spans, false);
        }
        else if name == "event_hook" { ok = load_hook_block(err); }
        else { ok = kcl_fail(err, str("unknown block ", name)); }
        if !ok { return false; }
    }
    if cfg_port < 0 || cfg_port > 65535 {
        err.clear();
        err.append("port out of range");
        return false;
    }
    if cfg_shutdown < 0 || cfg_shutdown > 86400 || cfg_flap_window < 0 ||
       cfg_flap_window > 31536000 || cfg_flap_threshold < 0 || cfg_flap_threshold > 64 {
        err.append("shutdown or flapping setting out of range");
        return false;
    }
    rebuild_program_index();
    if !validate_programs(err) { return false; }
    listen_port = cfg_port;
    buf_set(cfg_source, text_in);
    cfg_source_loaded = true;
    return true;
}

fn load_config_text(text_in: u8[:], err: u8[>..]&) -> bool {
    reset_config();
    if parse_config_text(text_in, err) { return true; }
    reset_config();
    return false;
}

fn read_config_file(body: u8[>..]&, err: u8[>..]&) -> bool {
    var path: u8[>..] = [];
    config_path(path);
    body.clear();
    if stat_size(path, true) > 1048576 {
        buf_set(err, "kpm.kcl is larger than 1048576 bytes");
        return false;
    }
    if !read_file(path, body) {
        err.clear();
        err.append("cannot read ");
        err.append(path);
        return false;
    }
    return true;
}

fn load_config_file(err: u8[>..]&) -> bool {
    var body: u8[>..] = [];
    if !read_config_file(body, err) { return false; }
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
    out.append(",\n      \"cron\": ");
    json_string(out, str_get(p.cron));
    out.append("\n    }");
}

fn emit_kcl_list(out: u8[>..]&, buf: Str, n: i64) {
    out.push('[');
    var i = 0;
    let bytes = str_get(buf);
    while i < n {
        if i > 0 { out.append(", "); }
        var tmp: u8[>..] = [];
        nth_cstr(bytes, i, tmp);
        kcl_quote(out, tmp);
        i += 1;
    }
    out.push(']');
}

fn emit_kcl_env_entries(out: u8[>..]&, bytes: u8[:]) {
    var i = 0;
    var first = true;
    while i < bytes.len {
        let start = i;
        while i < bytes.len && bytes[i] != 0 { i += 1; }
        let piece = bytes[start..i];
        var eq = -1;
        for k in piece.len { if piece[k] == '=' { eq = k; break; } }
        if eq > 0 {
            if !first { out.append(", "); }
            first = false;
            let key = piece[..eq];
            if kcl_ident_key(key) { out.append(key); }
            else { kcl_quote(out, key); }
            out.append(" = ");
            kcl_quote(out, piece[eq + 1..]);
        }
        if i < bytes.len && bytes[i] == 0 { i += 1; }
    }
}

fn emit_kcl_env(out: u8[>..]&, buf: Str) {
    out.push('{');
    emit_kcl_env_entries(out, str_get(buf));
    out.push('}');
}

let PROGRAM_ATTRIBUTES: const u8[:][25] = [
    "command", "args", "cwd", "env", "autostart",
    "autorestart", "exitcodes", "startsecs", "stopsecs", "numprocs",
    "process_name", "group", "depends_on", "retry_limit", "pre_start",
    "post_start", "post_stop", "every_secs", "health_cmd", "health_every",
    "backoff_ms", "priority", "stdout_logfile", "user", "cron"
];

fn emit_kcl_attr(out: u8[>..]&, p: Program&, key: u8[:]) {
    if key == "command" { kcl_quote(out, str_get(p.command)); }
    else if key == "args" { emit_kcl_list(out, p.args_nul, p.nargs); }
    else if key == "cwd" { kcl_quote(out, str_get(p.cwd)); }
    else if key == "env" { emit_kcl_env(out, p.env_nul); }
    else if key == "autostart" { if p.autostart { out.append("true"); } else { out.append("false"); } }
    else if key == "autorestart" {
        if p.autorestart == POLICY_TRUE { kcl_quote(out, "true"); }
        else if p.autorestart == POLICY_FALSE { kcl_quote(out, "false"); }
        else { kcl_quote(out, "unexpected"); }
    }
    else if key == "exitcodes" {
        out.push('[');
        for i in p.nexit {
            if i > 0 { out.append(", "); }
            out.append(str(p.exitcodes[i]));
        }
        out.push(']');
    }
    else if key == "startsecs" { out.append(str(p.startsecs)); }
    else if key == "stopsecs" { out.append(str(p.stopsecs)); }
    else if key == "numprocs" { out.append(str(p.numprocs)); }
    else if key == "process_name" { kcl_quote(out, str_get(p.process_name)); }
    else if key == "group" { kcl_quote(out, str_get(p.group)); }
    else if key == "depends_on" { emit_kcl_list(out, p.deps_nul, p.ndeps); }
    else if key == "retry_limit" { out.append(str(p.retry_limit)); }
    else if key == "pre_start" { kcl_quote(out, str_get(p.pre_start)); }
    else if key == "post_start" { kcl_quote(out, str_get(p.post_start)); }
    else if key == "post_stop" { kcl_quote(out, str_get(p.post_stop)); }
    else if key == "every_secs" { out.append(str(p.every_secs)); }
    else if key == "health_cmd" { kcl_quote(out, str_get(p.health_cmd)); }
    else if key == "health_every" { out.append(str(p.health_every)); }
    else if key == "backoff_ms" { out.append(str(p.backoff_ms)); }
    else if key == "priority" { out.append(str(p.priority)); }
    else if key == "stdout_logfile" { kcl_quote(out, str_get(p.stdout_logfile)); }
    else if key == "user" { kcl_quote(out, str_get(p.user_name)); }
    else if key == "cron" { kcl_quote(out, str_get(p.cron)); }
}

fn emit_kcl_program(out: u8[>..]&, p: Program&) {
    out.append("program ");
    kcl_quote(out, str_get(p.name));
    out.append(" {\n");
    for key in PROGRAM_ATTRIBUTES {
        out.append("    ");
        out.append(key);
        out.append(" = ");
        emit_kcl_attr(out, p, key);
        out.push('\n');
    }
    out.append("}\n");
}

fn write_config(out: u8[>..]&) {
    out.clear();
    out.append("# kpm configuration. Syntax: https://github.com/kense-labs/kcl\n\n");
    out.append("server {\n    host = ");
    kcl_quote(out, cfg_host);
    out.append("\n    port = ");
    out.append(str(cfg_port));
    out.append("\n    token = ");
    kcl_quote(out, cfg_token);
    out.append("\n    shutdown_timeout = ");
    out.append(str(cfg_shutdown));
    out.append("\n    flapping_window = ");
    out.append(str(cfg_flap_window));
    out.append("\n    flapping_threshold = ");
    out.append(str(cfg_flap_threshold));
    out.append("\n}\n\nstorage {\n    log_dir = ");
    kcl_quote(out, cfg_log_dir);
    out.append("\n}\n\n");
    for i in programs.len {
        if programs[i].removed { continue; }
        emit_kcl_program(out, programs[i]);
        out.push('\n');
    }
    for i in hooks.len {
        out.append("event_hook {\n    command = ");
        kcl_quote(out, str_get(hooks[i].command));
        out.append("\n    events = ");
        if hooks[i].events_n == 0 { out.append("[\"*\"]"); }
        else { emit_kcl_list(out, hooks[i].events_nul, hooks[i].events_n); }
        out.append("\n    programs = ");
        if hooks[i].programs_n == 0 { out.append("[\"*\"]"); }
        else { emit_kcl_list(out, hooks[i].programs_nul, hooks[i].programs_n); }
        out.append("\n    timeout_ms = ");
        out.append(str(hooks[i].timeout_ms));
        out.append("\n}\n\n");
    }
}

fn patch_program(out: u8[>..]&, from: i64, close_at: i64, to: i64,
                 before: Program&, after: Program&, spans: AttributeSpan[:]) {
    var changed: bool[25] = [false; 25];
    var last: i64[25] = [-1; 25];
    var old_value: u8[>..] = [];
    var new_value: u8[>..] = [];
    for field in PROGRAM_ATTRIBUTES.len {
        let key = PROGRAM_ATTRIBUTES[field];
        old_value.clear();
        new_value.clear();
        emit_kcl_attr(old_value, before, key);
        emit_kcl_attr(new_value, after, key);
        changed[field] = old_value[..] != new_value[..];
    }
    for i in spans.len { last[spans[i].field] = i; }
    var pos = from;
    for i in spans.len {
        let field = spans[i].field;
        if !changed[field] || last[field] != i { continue; }
        if PROGRAM_ATTRIBUTES[field] == "env" {
            let old_env = str_get(before.env_nul);
            let new_env = str_get(after.env_nul);
            if new_env.len > old_env.len && new_env[..old_env.len] == old_env {
                let brace = spans[i].to - 1;
                out.append(cfg_source[pos..brace]);
                out.append("\n        ");
                emit_kcl_env_entries(out, new_env[old_env.len..]);
                out.append("\n    }");
                pos = spans[i].to;
                continue;
            }
        }
        out.append(cfg_source[pos..spans[i].from]);
        out.append(PROGRAM_ATTRIBUTES[field]);
        out.append(" = ");
        emit_kcl_attr(out, after, PROGRAM_ATTRIBUTES[field]);
        pos = spans[i].to;
    }
    out.append(cfg_source[pos..close_at]);
    for field in PROGRAM_ATTRIBUTES.len {
        if !changed[field] || last[field] >= 0 { continue; }
        out.append("\n    ");
        out.append(PROGRAM_ATTRIBUTES[field]);
        out.append(" = ");
        emit_kcl_attr(out, after, PROGRAM_ATTRIBUTES[field]);
        out.push('\n');
    }
    out.append(cfg_source[close_at..to]);
}

fn render_config_edit(out: u8[>..]&, err: u8[>..]&) -> bool {
    if !cfg_source_loaded { write_config(out); return true; }
    if !kcl_prepare(cfg_source, err) { return false; }
    out.clear();
    let count = programs.len;
    let arena_mark = text.len;
    defer text.resize(arena_mark);
    defer programs.resize(count);
    var kept: bool[>..<] = [];
    kept.resize(count, false);
    var pos = 0;
    while !kcl_eof() {
        let from = kc_from[kc_i];
        var block_name: u8[>..] = [];
        if !kcl_block_name(block_name, err) { return false; }
        if block_name != "program" {
            if !kcl_expect_lbrace(err) { return false; }
            var depth = 1;
            while depth > 0 && !kcl_eof() {
                if kcl_kind() == KC_LBRACE { depth += 1; }
                if kcl_kind() == KC_RBRACE { depth -= 1; }
                kcl_adv();
            }
            if depth != 0 { return kcl_fail(err, "expected '}'"); }
            continue;
        }
        var spans: AttributeSpan[>..<] = [];
        if !load_program_block(err, spans, true) { return false; }
        let close_at = kc_from[kc_i - 1];
        let to = kc_to[kc_i - 1];
        let dest = find_program(str_get(programs[count].name));
        out.append(cfg_source[pos..from]);
        if dest >= 0 && dest < count {
            patch_program(out, from, close_at, to, programs[count], programs[dest], spans);
            kept[dest] = true;
        }
        pos = to;
        programs.pop();
        text.resize(arena_mark);
    }
    out.append(cfg_source[pos..]);
    for i in count {
        if programs[i].removed || kept[i] { continue; }
        out.push('\n');
        emit_kcl_program(out, programs[i]);
    }
    return true;
}

fn save_config() -> bool {
    var path: u8[>..] = [];
    config_path(path);
    var body: u8[>..] = [];
    var err: u8[>..] = [];
    if !render_config_edit(body, err) { return false; }
    if cfg_source_loaded {
        var disk: u8[>..] = [];
        if !read_file(path, disk) || disk[..] != cfg_source[..] { return false; }
        if disk[..] == body[..] { return true; }
    }
    if body.len > 1048576 { return false; }
    let result = kpm_write_config(path, body);
    if result < 0 { return false; }
    if result > 0 {
        write_stderr("kpm: configuration was saved but directory sync failed\n");
        flush_stderr();
    }
    buf_set(cfg_source, body);
    cfg_source_loaded = true;
    rebuild_program_index();
    return true;
}

fn lock_root() -> i32 {
    var path: u8[>..] = [];
    run_path("lock", path);
    return kpm_lock_root(path);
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

struct DependencyEdge {
    program: i64,
    dependency: i64,
    next_dependency: i64,
    next_dependent: i64,
}

fn program_before(a: i64, b: i64) -> bool {
    let first = programs[a].priority;
    let second = programs[b].priority;
    return first < second || (first == second && a < b);
}

// Grow the selected set in either direction, then order the induced graph.
fn order_programs(seeds: i64[:], downstream: bool, order: i64[>..<]&, err: u8[>..]&) -> bool {
    order.clear();
    err.clear();
    var dependencies: i64[>..<] = [];
    var dependents: i64[>..<] = [];
    var indegree: i64[>..<] = [];
    var selected: bool[>..<] = [];
    dependencies.resize(programs.len, -1);
    dependents.resize(programs.len, -1);
    indegree.resize(programs.len, 0);
    selected.resize(programs.len, false);
    var edges: DependencyEdge[>..<] = [];
    for pi in programs.len {
        if programs[pi].removed { continue; }
        let names = str_get(programs[pi].deps_nul);
        var cursor = 0;
        while cursor < names.len {
            let from = cursor;
            while cursor < names.len && names[cursor] != 0 { cursor += 1; }
            let name = names[from..cursor];
            let dep = find_program(name);
            if dep < 0 {
                err.append(str("unknown dependency ", name, " of ", str_get(programs[pi].name)));
                return false;
            }
            let at = edges.len;
            edges.push(DependencyEdge {
                program: pi, dependency: dep,
                next_dependency: dependencies[pi], next_dependent: dependents[dep]
            });
            dependencies[pi] = at;
            dependents[dep] = at;
            cursor += 1;
        }
    }

    var closure: i64[>..<] = [];
    for pi in seeds {
        if pi >= 0 && pi < programs.len && !programs[pi].removed && !selected[pi] {
            selected[pi] = true;
            closure.push(pi);
        }
    }
    var current = 0;
    while current < closure.len {
        let pi = closure[current];
        var at = if downstream { dependents[pi] } else { dependencies[pi] };
        while at >= 0 {
            let next = if downstream { edges[at].program } else { edges[at].dependency };
            if !selected[next] {
                selected[next] = true;
                closure.push(next);
            }
            at = if downstream { edges[at].next_dependent } else { edges[at].next_dependency };
        }
        current += 1;
    }

    var ready: i64[>..<] = [];
    for pi in closure {
        var at = dependencies[pi];
        while at >= 0 {
            if selected[edges[at].dependency] { indegree[pi] += 1; }
            at = edges[at].next_dependency;
        }
        if indegree[pi] == 0 { heap_push(ready, pi) { a, b => program_before(a, b) }; }
    }
    while ready.len > 0 {
        let pi = heap_pop(ready) { a, b => program_before(a, b) };
        order.push(pi);
        var at = dependents[pi];
        while at >= 0 {
            let child = edges[at].program;
            if selected[child] {
                indegree[child] -= 1;
                if indegree[child] == 0 { heap_push(ready, child) { a, b => program_before(a, b) }; }
            }
            at = edges[at].next_dependent;
        }
    }
    if order.len == closure.len { return true; }
    err.append("dependency cycle");
    return false;
}

struct StagedGroup { name: Str = Str {}, members: Str = Str {}, n: i64 = 0 }

fn import_environment(value: u8[:], dst: Str&, err: u8[>..]&) -> bool {
    str_clear(dst);
    var decoded: u8[>..] = [];
    var start = 0;
    var i = 0;
    var quote: u8 = 0;
    while i <= value.len {
        if i == value.len || (value[i] == ',' && quote == 0) {
            let assignment = trim(value[start..i]);
            if assignment.len > 0 {
                let name, raw, ok = split_once(assignment, '=');
                let key = trim(name);
                var offset = 0;
                if !ok || !valid_env_key(key) || !read_quoted(trim(raw), offset, decoded, true) {
                    err.append("invalid environment assignment");
                    return false;
                }
                str_append(dst, key);
                str_push(dst, '=');
                str_append_cstr(dst, decoded);
            }
            i += 1;
            start = i;
            continue;
        }
        let c = value[i];
        if c == '\\' && quote != '\'' && i + 1 < value.len { i += 2; continue; }
        if c == quote { quote = 0; }
        else if quote == 0 && (c == '"' || c == '\'') { quote = c; }
        i += 1;
    }
    return true;
}

fn import_switch(value: u8[:]) -> bool, bool {
    if same_word(value, "true") || same_word(value, "yes") || same_word(value, "on") || value == "1" {
        return true, true;
    }
    if same_word(value, "false") || same_word(value, "no") || same_word(value, "off") || value == "0" {
        return false, true;
    }
    return false, false;
}

fn apply_ini_key(pi: i64, key: u8[:], value: u8[:], err: u8[>..]&) -> bool {
    if key == "command" {
        if !split_command_line(value, programs[pi].command, programs[pi].args_nul, programs[pi].nargs) {
            err.append("missing or malformed command");
            return false;
        }
    } else if key == "directory" { str_set(programs[pi].cwd, value); }
    else if key == "autostart" {
        let enabled, ok = import_switch(value);
        if !ok { err.append("bad autostart"); return false; }
        programs[pi].autostart = enabled;
    }
    else if key == "autorestart" {
        let enabled, ok = import_switch(value);
        if ok { programs[pi].autorestart = if enabled { POLICY_TRUE } else { POLICY_FALSE }; }
        else if same_word(value, "unexpected") { programs[pi].autorestart = POLICY_UNEXPECTED; }
        else { err.append("bad autorestart"); return false; }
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
    else if key == "cron" { str_set(programs[pi].cron, value); }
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
        return import_environment(value, programs[pi].env_nul, err);
    }
    return true;
}

// Merge Supervisor program sections into `programs`. Returns how many
// programs were inserted or replaced, or -1 on a syntax error.
fn import_ini_text(src: u8[:], replace: bool, err: u8[>..]&) -> i64 {
    err.clear();
    if has_nul(src) { err.append("unexpected NUL byte"); return -1; }
    var groups: StagedGroup[>..<] = [];
    let previous = programs.len;
    var changed: bool[>..<] = [];
    changed.resize(previous, false);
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
                if existing >= 0 {
                    pi = existing;
                    if pi < previous { changed[pi] = true; }
                }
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
                if at >= 0 && !str_eq_str(programs[at].group, groups[g].name) {
                    programs[at].group = groups[g].name;
                    if at < previous { changed[at] = true; }
                }
            }
            m += 1;
        }
    }
    if !validate_programs(err) { return -1; }
    for pi in previous { if changed[pi] { programs[pi].version += 1; } }
    return added;
}
