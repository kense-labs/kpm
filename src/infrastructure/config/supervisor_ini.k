// Translate supported Supervisor INI settings into the program catalog.

import std;
import shared.text;
import shared.argv;
import domain.catalog;

namespace kpm;

fn normalize_template(s: u8[:], out: Str&) {
    var a: u8[>..] = [];
    var b: u8[>..] = [];
    a.append(s);
    format_replaced(b, a, "%(program_name)s", "{name}");
    a.clear();
    format_replaced(a, b, "%(process_num)02d", "{num}");
    b.clear();
    format_replaced(b, a, "%(process_num)s", "{num}");
    a.clear();
    format_replaced(a, b, "%(group_name)s", "{group}");
    str_set(out, a);
}

fn strip_inline_comment(s: u8[:]) -> u8[:] {
    var quote: u8 = 0;
    var i = 0;
    while i < s.len {
        let c = s[i];
        if c == '\\' && quote != '\'' && i + 1 < s.len { i += 2; continue; }
        if c == quote { quote = 0; }
        else if quote == 0 {
            if c == '"' || c == '\'' { quote = c; }
            else if c == ';' || (c == '#' && (i == 0 || s[i - 1] == ' ' || s[i - 1] == '\t')) {
                return trim(s[..i]);
            }
        }
        i += 1;
    }
    return trim(s);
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
