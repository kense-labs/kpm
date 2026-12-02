// Translate program specifications for the JSON control protocol.

import std;
import json;
import shared.text;
import shared.json;
import domain.catalog;
import infrastructure.config.supervisor_ini;

namespace kpm;

fn read_str(r: json::Reader&, dst: Str&, scratch: u8[>..]&) {
    let s = json::read_string(r, scratch);
    if has_nul(s) { json::fail(r, "unexpected NUL byte"); return; }
    str_set(dst, s);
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
