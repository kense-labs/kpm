// Read, patch, and atomically save the instance KCL configuration.

import std;
import os;
import dictionary;
import shared.text;
import domain.catalog;
import infrastructure.config.kcl;
import infrastructure.config.supervisor_ini;
import infrastructure.posix.paths;
import infrastructure.posix.ffi;

namespace kpm;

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

fn loopback_host(host: u8[:]) -> bool {
    return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]";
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
