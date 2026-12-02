// Shared text, path, and argv helpers for kpm.
//
// Program and worker records are fixed-size so they can live in arrays.
// Their bytes live in the grow-only arena `text` and are addressed by `Str`.
// The arena is never moved; it is cleared only when no Str is still in use.

import std;
import os;
import json;

namespace kpm;

struct Str { at: i64 = 0, n: i64 = 0 }

var text: u8[>..] = [];

fn str_clear(dst: Str&) {
    dst.at = 0;
    dst.n = 0;
}

fn str_set(dst: Str&, src: u8[:]) {
    if src.len == 0 {
        str_clear(dst);
        return;
    }
    dst.at = text.len;
    dst.n = src.len;
    text.append(src);
}

fn str_get(s: Str) -> u8[:] {
    if s.n <= 0 { return ""; }
    return text[s.at..s.at + s.n];
}

fn str_eq(a: Str, b: u8[:]) -> bool {
    if a.n != b.len { return false; }
    if a.n == 0 { return true; }
    return text[a.at..a.at + a.n] == b;
}

fn str_eq_str(a: Str, b: Str) -> bool {
    if a.n != b.n { return false; }
    if a.n == 0 { return true; }
    return text[a.at..a.at + a.n] == text[b.at..b.at + b.n];
}

fn str_append(dst: Str&, src: u8[:]) {
    if src.len == 0 { return; }
    if dst.n == 0 || dst.at + dst.n != text.len {
        var tmp: u8[>..] = [];
        if dst.n > 0 { tmp.append(text[dst.at..dst.at + dst.n]); }
        tmp.append(src);
        str_set(dst, tmp);
        return;
    }
    text.append(src);
    dst.n += src.len;
}

fn str_push(dst: Str&, c: u8) {
    var one: u8[1] = [0];
    one[0] = c;
    str_append(dst, one);
}

fn str_append_cstr(dst: Str&, s: u8[:]) {
    str_append(dst, s);
    str_push(dst, 0);
}

fn text_reset() { text.clear(); }

fn buf_set(dst: u8[>..]&, src: u8[:]) {
    var tmp: u8[>..] = [];
    tmp.append(src);
    dst.clear();
    dst.append(tmp);
}

// Decimal i64. False when the text is empty or has a non-digit.
fn parse_i64(s: u8[:]) -> i64, bool {
    if s.len == 0 { return 0, false; }
    var i = 0;
    var sign: i64 = 1;
    if s[0] == '-' {
        sign = -1;
        i = 1;
        if i == s.len { return 0, false; }
    }
    var n: i64 = 0;
    let limit = if sign < 0 { -9223372036854775807 - 1 } else { -9223372036854775807 };
    while i < s.len {
        let c = s[i];
        if c < '0' || c > '9' { return 0, false; }
        let digit = c - 48;
        if n < limit / 10 { return 0, false; }
        n *= 10;
        if n < limit + digit { return 0, false; }
        n -= digit;
        i += 1;
    }
    return if sign < 0 { n } else { -n }, true;
}

fn same_word(a: u8[:], b: u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        var ca: i64 = a[i];
        var cb: i64 = b[i];
        if ca >= 65 && ca <= 90 { ca += 32; }
        if cb >= 65 && cb <= 90 { cb += 32; }
        if ca != cb { return false; }
    }
    return true;
}

fn mkdir_p(path: u8[:]) -> bool {
    if path.len == 0 { return false; }
    var cur: u8[>..] = [];
    var i = 0;
    if path[0] == '/' {
        cur.push('/');
        i = 1;
    }
    while i < path.len {
        while i < path.len && path[i] == '/' { i += 1; }
        let start = i;
        while i < path.len && path[i] != '/' { i += 1; }
        if i == start { break; }
        if cur.len > 0 && cur[cur.len - 1] != '/' { cur.push('/'); }
        cur.append(path[start..i]);
        if !make_dir(cur) { return false; }
    }
    return is_dir(path) || file_exists(path) || make_dir(path);
}

fn mkdir_parent(path: u8[:]) -> bool {
    var i = path.len;
    while i > 0 {
        i -= 1;
        if path[i] == '/' {
            if i == 0 { return true; }
            return mkdir_p(path[..i]);
        }
    }
    return true;
}

// Join a directory and a name. `out` is replaced. `a` and `b` must not alias `out`.
fn path_join(out: u8[>..]&, a: u8[:], b: u8[:]) {
    out.clear();
    out.append(a);
    if a.len > 0 && a[a.len - 1] != '/' && b.len > 0 { out.push('/'); }
    if b.len > 0 && b[0] == '/' { out.clear(); }
    if b.len > 0 && b[0] == '/' { out.append(b); } else { out.append(b); }
}

fn parent_dir(path: u8[:], out: u8[>..]&) {
    var end = path.len;
    while end > 0 && path[end - 1] == '/' { end -= 1; }
    var i = end;
    while i > 0 && path[i - 1] != '/' { i -= 1; }
    out.clear();
    out.append(path[..i]);
}

fn default_root(out: u8[>..]&) {
    out.clear();
    if env("KPM_ROOT", out) && out.len > 0 { return; }
    out.clear();
    var home: u8[>..] = [];
    if env("HOME", home) && home.len > 0 {
        path_join(out, home, ".kpm");
        return;
    }
    out.clear();
    out.append("./.kpm");
}

fn append_cstr(buf: u8[>..]&, s: u8[:]) {
    buf.append(s);
    buf.push(0);
}

fn finish_argv(buf: u8[>..]&) {
    if buf.len == 0 || buf[buf.len - 1] != 0 { buf.push(0); }
    buf.push(0);
}

// The nth NUL-terminated piece. False when n is past the end.
fn nth_cstr(buf: u8[:], n: i64, out: u8[>..]&) -> bool {
    var i = 0;
    var seen = 0;
    while i < buf.len {
        let start = i;
        while i < buf.len && buf[i] != 0 { i += 1; }
        if seen == n {
            out.clear();
            out.append(buf[start..i]);
            return true;
        }
        seen += 1;
        if i < buf.len && buf[i] == 0 { i += 1; }
    }
    return false;
}

fn cstr_has(buf: u8[:], n: i64, want: u8[:]) -> bool {
    var i = 0;
    var seen = 0;
    while seen < n && i < buf.len {
        let start = i;
        while i < buf.len && buf[i] != 0 { i += 1; }
        if buf[start..i] == want { return true; }
        seen += 1;
        if i < buf.len && buf[i] == 0 { i += 1; }
    }
    return false;
}

fn has_nul(s: u8[:]) -> bool {
    for byte in s { if byte == 0 { return true; } }
    return false;
}

fn valid_env_key(s: u8[:]) -> bool {
    if s.len == 0 { return false; }
    for byte in s { if byte == 0 || byte == '=' { return false; } }
    return true;
}

fn valid_env_assignment(s: u8[:]) -> bool {
    let key, value, ok = split_once(s, '=');
    return ok && valid_env_key(key) && !has_nul(value);
}

// Decode quotes and escapes without expanding shell variables or commands.
fn read_quoted(s: u8[:], at: i64&, out: u8[>..]&, whole: bool) -> bool {
    out.clear();
    var quote: u8 = 0;
    while at < s.len {
        let c = s[at];
        if c == 0 { return false; }
        if quote == 0 && !whole && (c == ' ' || c == '\t') { break; }
        at += 1;
        if c == quote { quote = 0; continue; }
        if quote == 0 && (c == '"' || c == '\'') { quote = c; continue; }
        if c == '\\' && quote != '\'' {
            if at == s.len || s[at] == 0 { return false; }
            let next = s[at];
            if quote == 0 || next == '"' || next == '\\' || next == '$' || next == 96 {
                out.push(next);
                at += 1;
                continue;
            }
        }
        out.push(c);
    }
    return quote == 0;
}

fn command_words(line: u8[:], argv: u8[>..]&, nargs: i64&) -> bool {
    argv.clear();
    nargs = 0;
    var at = 0;
    var word: u8[>..] = [];
    while at < line.len {
        if line[at] == ' ' || line[at] == '\t' { at += 1; continue; }
        if !read_quoted(line, at, word, false) || (nargs == 0 && word.len == 0) { return false; }
        append_cstr(argv, word);
        nargs += 1;
    }
    return nargs > 0;
}

fn split_command_line(line: u8[:], cmd: Str&, args: Str&, nargs: i64&) -> bool {
    var argv: u8[>..] = [];
    if !command_words(line, argv, nargs) { return false; }
    var first: u8[>..] = [];
    nth_cstr(argv, 0, first);
    str_set(cmd, first);
    str_set(args, argv[first.len + 1..]);
    nargs -= 1;
    return true;
}

fn command_argv(line: u8[:], argv: u8[>..]&) -> bool {
    var nargs = 0;
    if !command_words(line, argv, nargs) { return false; }
    finish_argv(argv);
    return true;
}

// Replace {name} {num} {total} {group}.
fn expand_name(tmpl: u8[:], name: u8[:], num: i64, total: i64, group: u8[:], out: Str&) {
    var a: u8[>..] = [];
    var b: u8[>..] = [];
    a.append(tmpl);
    format_replaced(b, a, "{name}", name);
    let num_s = str(num);
    a.clear();
    format_replaced(a, b, "{num}", num_s);
    let total_s = str(total);
    b.clear();
    format_replaced(b, a, "{total}", total_s);
    a.clear();
    format_replaced(a, b, "{group}", group);
    str_set(out, a);
}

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

fn tail_text(src: u8[:], nlines: i64, out: u8[>..]&) {
    var want = nlines;
    if want <= 0 { want = 100; }
    var lines = 0;
    var i = src.len;
    if i > 0 && src[i - 1] == '\n' { i -= 1; }
    while i > 0 && lines < want {
        i -= 1;
        if src[i] == '\n' {
            lines += 1;
            if lines == want { i += 1; break; }
        }
    }
    out.clear();
    out.append(src[i..]);
}

fn json_string(out: u8[>..]&, s: u8[:]) { json::format_string(out, s); }

fn utf8_width(s: u8[:], i: i64) -> i64 {
    let first = s[i];
    if first < 128 { return 1; }
    var width = 0;
    if first >= 194 && first <= 223 { width = 2; }
    else if first >= 224 && first <= 239 { width = 3; }
    else if first >= 240 && first <= 244 { width = 4; }
    if width == 0 || i + width > s.len { return 0; }
    let second = s[i + 1];
    if (first == 224 && second < 160) || (first == 237 && second >= 160) ||
       (first == 240 && second < 144) || (first == 244 && second >= 144) { return 0; }
    var j = 1;
    while j < width {
        if s[i + j] < 128 || s[i + j] > 191 { return 0; }
        j += 1;
    }
    return width;
}

fn json_log_string(out: u8[>..]&, s: u8[:]) {
    var safe: u8[>..] = [];
    var i = 0;
    var start = 0;
    while i < s.len {
        let width = utf8_width(s, i);
        if width > 0 { i += width; continue; }
        safe.append(s[start..i]);
        safe.append("�");
        i += 1;
        start = i;
    }
    if start == 0 { json_string(out, s); }
    else {
        safe.append(s[start..]);
        json_string(out, safe);
    }
}

fn loopback_host(host: u8[:]) -> bool {
    return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]";
}

fn contains_text(hay: u8[:], needle: u8[:]) -> bool {
    if needle.len == 0 { return true; }
    if needle.len > hay.len { return false; }
    var i = 0;
    while i + needle.len <= hay.len {
        if hay[i..i + needle.len] == needle { return true; }
        i += 1;
    }
    return false;
}
