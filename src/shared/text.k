// Byte strings, arena-backed values, and NUL-delimited lists.

import std;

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
