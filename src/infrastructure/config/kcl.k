// KCL reader for kpm.kcl. The grammar follows
// https://github.com/kense-labs/kcl (blocks, attributes, lists, objects,
// env() and concat() of strings). This file does not build a generic AST.

import std;
import os;
import shared.text;

namespace kpm;

let KC_EOF: i64 = 0;
let KC_IDENT: i64 = 1;
let KC_STRING: i64 = 2;
let KC_NUMBER: i64 = 3;
let KC_TRUE: i64 = 4;
let KC_FALSE: i64 = 5;
let KC_NULL: i64 = 6;
let KC_LBRACE: i64 = 7;
let KC_RBRACE: i64 = 8;
let KC_LBRACK: i64 = 9;
let KC_RBRACK: i64 = 10;
let KC_LPAREN: i64 = 11;
let KC_RPAREN: i64 = 12;
let KC_EQ: i64 = 13;
let KC_COLON: i64 = 14;
let KC_COMMA: i64 = 15;

var kc_lit: u8[>..] = [];
var kc_kind: i64[>..<] = [];
var kc_at: i64[>..<] = [];
var kc_n: i64[>..<] = [];
var kc_line: i64[>..<] = [];
var kc_from: i64[>..<] = [];
var kc_to: i64[>..<] = [];
var kc_i: i64 = 0;

fn kcl_quote(out: u8[>..]&, s: u8[:]) {
    out.push('"');
    for i in s.len {
        let c = s[i];
        if c == '"' || c == '\\' { out.push('\\'); out.push(c); }
        else if c == '\n' { out.push('\\'); out.push('n'); }
        else if c == '\r' { out.push('\\'); out.push('r'); }
        else if c == '\t' { out.push('\\'); out.push('t'); }
        else { out.push(c); }
    }
    out.push('"');
}

fn kcl_ident_key(s: u8[:]) -> bool {
    if s.len == 0 { return false; }
    let c0 = s[0];
    if !((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z') || c0 == '_') { return false; }
    for i in s.len {
        let c = s[i];
        let ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_';
        if !ok { return false; }
    }
    if s == "true" || s == "false" || s == "null" { return false; }
    return true;
}

fn kc_push(kind: i64, at: i64, n: i64, line: i64, from: i64, to: i64) {
    kc_kind.push(kind);
    kc_at.push(at);
    kc_n.push(n);
    kc_line.push(line);
    kc_from.push(from);
    kc_to.push(to);
}

fn kc_fail_at(err: u8[>..]&, line: i64, msg: u8[:]) -> bool {
    err.clear();
    err.append("kcl: line ");
    err.append(str(line));
    err.append(": ");
    err.append(msg);
    return false;
}

fn kcl_fail(err: u8[>..]&, msg: u8[:]) -> bool {
    var line: i64 = 1;
    if kc_i >= 0 && kc_i < kc_line.len { line = kc_line[kc_i]; }
    return kc_fail_at(err, line, msg);
}

fn kcl_kind() -> i64 {
    if kc_i < 0 || kc_i >= kc_kind.len { return KC_EOF; }
    return kc_kind[kc_i];
}

fn kcl_adv() {
    if kc_i + 1 < kc_kind.len { kc_i += 1; }
}

fn kcl_copy(out: u8[>..]&) {
    out.clear();
    if kc_i < 0 || kc_i >= kc_kind.len { return; }
    let n = kc_n[kc_i];
    if n <= 0 { return; }
    let a = kc_at[kc_i];
    out.append(kc_lit[a..a + n]);
}

fn kc_ident_start(c: u8) -> bool {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_';
}

fn kc_ident_part(c: u8) -> bool {
    return kc_ident_start(c) || (c >= '0' && c <= '9');
}

fn kc_lex(text: u8[:], err: u8[>..]&) -> bool {
    kc_lit.clear();
    kc_kind.clear();
    kc_at.clear();
    kc_n.clear();
    kc_line.clear();
    kc_from.clear();
    kc_to.clear();
    kc_i = 0;
    var i = 0;
    var line: i64 = 1;
    while i < text.len {
        let start = i;
        let c = text[i];
        if c == ' ' || c == '\t' { i += 1; }
        else if c == '\n' { line += 1; i += 1; }
        else if c == '\r' { i += 1; }
        else if c == '#' || c == '/' {
            i += 1;
            while i < text.len && text[i] != '\n' { i += 1; }
        } else if c == '{' { kc_push(KC_LBRACE, 0, 0, line, start, i + 1); i += 1; }
        else if c == '}' { kc_push(KC_RBRACE, 0, 0, line, start, i + 1); i += 1; }
        else if c == '[' { kc_push(KC_LBRACK, 0, 0, line, start, i + 1); i += 1; }
        else if c == ']' { kc_push(KC_RBRACK, 0, 0, line, start, i + 1); i += 1; }
        else if c == '(' { kc_push(KC_LPAREN, 0, 0, line, start, i + 1); i += 1; }
        else if c == ')' { kc_push(KC_RPAREN, 0, 0, line, start, i + 1); i += 1; }
        else if c == ',' { kc_push(KC_COMMA, 0, 0, line, start, i + 1); i += 1; }
        else if c == '=' { kc_push(KC_EQ, 0, 0, line, start, i + 1); i += 1; }
        else if c == ':' { kc_push(KC_COLON, 0, 0, line, start, i + 1); i += 1; }
        else if c == '"' || c == '\'' {
            let quote = c;
            let at = kc_lit.len;
            i += 1;
            while i < text.len && text[i] != quote && text[i] != '\n' {
                if text[i] == '\\' && i + 1 < text.len && text[i + 1] != '\n' {
                    let e = text[i + 1];
                    if quote == '"' {
                        if e == 'n' { kc_lit.push('\n'); }
                        else if e == 'r' { kc_lit.push('\r'); }
                        else if e == 't' { kc_lit.push('\t'); }
                        else if e == '\\' || e == '"' { kc_lit.push(e); }
                        else { kc_lit.push('\\'); kc_lit.push(e); }
                    } else if e == '\'' { kc_lit.push('\''); }
                    else { kc_lit.push('\\'); kc_lit.push(e); }
                    i += 2;
                } else {
                    kc_lit.push(text[i]);
                    i += 1;
                }
            }
            if i >= text.len || text[i] != quote {
                return kc_fail_at(err, line, "unterminated string");
            }
            i += 1;
            kc_push(KC_STRING, at, kc_lit.len - at, line, start, i);
        } else if (c >= '0' && c <= '9') || c == '-' || c == '.' {
            let at = kc_lit.len;
            if c == '-' {
                if i + 1 >= text.len || !((text[i + 1] >= '0' && text[i + 1] <= '9') || text[i + 1] == '.') {
                    return kc_fail_at(err, line, "expected a number");
                }
                kc_lit.push('-');
                i += 1;
            }
            var seen_e = false;
            var seen_dot = false;
            while i < text.len {
                let d = text[i];
                if d >= '0' && d <= '9' { kc_lit.push(d); i += 1; }
                else if d == '.' && !seen_dot && !seen_e { seen_dot = true; kc_lit.push(d); i += 1; }
                else if (d == 'e' || d == 'E') && !seen_e && i > 0 {
                    seen_e = true;
                    kc_lit.push(d);
                    i += 1;
                    if i < text.len && (text[i] == '+' || text[i] == '-') { kc_lit.push(text[i]); i += 1; }
                } else { break; }
            }
            kc_push(KC_NUMBER, at, kc_lit.len - at, line, start, i);
        } else if kc_ident_start(c) {
            let at = kc_lit.len;
            while i < text.len && kc_ident_part(text[i]) {
                kc_lit.push(text[i]);
                i += 1;
            }
            let word = kc_lit[at..];
            var kind = KC_IDENT;
            if word == "true" { kind = KC_TRUE; }
            else if word == "false" { kind = KC_FALSE; }
            else if word == "null" { kind = KC_NULL; }
            kc_push(kind, at, kc_lit.len - at, line, start, i);
        } else {
            return kc_fail_at(err, line, "unexpected character");
        }
    }
    kc_push(KC_EOF, 0, 0, line, i, i);
    kc_i = 0;
    return true;
}

fn kcl_prepare(text: u8[:], err: u8[>..]&) -> bool {
    if text.len > 1048576 { return kc_fail_at(err, 1, "document is larger than 1048576 bytes"); }
    if has_nul(text) { return kc_fail_at(err, 1, "unexpected NUL byte"); }
    return kc_lex(text, err);
}

fn kcl_eof() -> bool { return kcl_kind() == KC_EOF; }

fn kcl_at_rbrace() -> bool { return kcl_kind() == KC_RBRACE; }

fn kcl_block_name(name: u8[>..]&, err: u8[>..]&) -> bool {
    if kcl_kind() != KC_IDENT { return kcl_fail(err, "expected a block name"); }
    kcl_copy(name);
    kcl_adv();
    return true;
}

fn kcl_expect_lbrace(err: u8[>..]&) -> bool {
    if kcl_kind() != KC_LBRACE { return kcl_fail(err, "expected '{'"); }
    kcl_adv();
    return true;
}

fn kcl_take_rbrace(err: u8[>..]&) -> bool {
    if kcl_kind() != KC_RBRACE { return kcl_fail(err, "expected '}'"); }
    kcl_adv();
    return true;
}

fn kcl_next_key(key: u8[>..]&, err: u8[>..]&) -> i64 {
    if kcl_kind() == KC_RBRACE { return 0; }
    if kcl_kind() != KC_IDENT && kcl_kind() != KC_STRING {
        kcl_fail(err, "expected an attribute");
        return -1;
    }
    kcl_copy(key);
    kcl_adv();
    if kcl_kind() == KC_LBRACE { kcl_adv(); return 2; }
    if kcl_kind() == KC_EQ || kcl_kind() == KC_COLON { kcl_adv(); return 1; }
    kcl_fail(err, "expected '='");
    return -1;
}

fn kcl_concat_piece(out: u8[>..]&, err: u8[>..]&) -> bool {
    if kcl_kind() == KC_STRING {
        var piece: u8[>..] = [];
        kcl_copy(piece);
        kcl_adv();
        out.append(piece);
        return true;
    }
    if kcl_kind() != KC_IDENT { return kcl_fail(err, "expected a string"); }
    var fname: u8[>..] = [];
    kcl_copy(fname);
    kcl_adv();
    if fname != "env" || kcl_kind() != KC_LPAREN { return kcl_fail(err, "expected a string"); }
    kcl_adv();
    if kcl_kind() != KC_STRING { return kcl_fail(err, "env() wants a string"); }
    var key: u8[>..] = [];
    kcl_copy(key);
    kcl_adv();
    if kcl_kind() != KC_RPAREN { return kcl_fail(err, "expected ')'"); }
    kcl_adv();
    var val: u8[>..] = [];
    if env(key, val) { out.append(val); }
    return true;
}

fn kcl_take_string(out: u8[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    if kcl_kind() == KC_STRING {
        kcl_copy(out);
        kcl_adv();
        return true;
    }
    if kcl_kind() != KC_IDENT { return kcl_fail(err, "expected a string"); }
    var fname: u8[>..] = [];
    kcl_copy(fname);
    kcl_adv();
    if kcl_kind() != KC_LPAREN {
        out.append(fname);
        return true;
    }
    kcl_adv();
    if fname == "env" {
        if kcl_kind() != KC_STRING { return kcl_fail(err, "env() wants a string"); }
        var key: u8[>..] = [];
        kcl_copy(key);
        if !valid_env_key(key) { return kcl_fail(err, "invalid environment key"); }
        kcl_adv();
        if kcl_kind() != KC_RPAREN { return kcl_fail(err, "expected ')'"); }
        kcl_adv();
        if !env(key, out) { out.clear(); }
        return true;
    }
    if fname == "concat" {
        if kcl_kind() == KC_RPAREN { kcl_adv(); return true; }
        loop {
            if !kcl_concat_piece(out, err) { return false; }
            if kcl_kind() == KC_COMMA { kcl_adv(); }
            else if kcl_kind() == KC_RPAREN { kcl_adv(); return true; }
            else { return kcl_fail(err, "expected ',' or ')'"); }
        }
    }
    return kcl_fail(err, "unknown function");
}

fn kcl_take_int(n: i64&, err: u8[>..]&) -> bool {
    if kcl_kind() != KC_NUMBER { return kcl_fail(err, "expected an integer"); }
    var raw: u8[>..] = [];
    kcl_copy(raw);
    let v, ok = parse_i64(raw);
    if !ok { return kcl_fail(err, "expected an integer"); }
    n = v;
    kcl_adv();
    return true;
}

fn kcl_take_bool(b: bool&, err: u8[>..]&) -> bool {
    if kcl_kind() == KC_TRUE { b = true; kcl_adv(); return true; }
    if kcl_kind() == KC_FALSE { b = false; kcl_adv(); return true; }
    return kcl_fail(err, "expected true or false");
}

fn kcl_take_string_list(dst: Str&, n: i64&, err: u8[>..]&) -> bool {
    str_clear(dst);
    n = 0;
    if kcl_kind() != KC_LBRACK { return kcl_fail(err, "expected a list"); }
    kcl_adv();
    if kcl_kind() == KC_RBRACK { kcl_adv(); return true; }
    loop {
        var piece: u8[>..] = [];
        if !kcl_take_string(piece, err) { return false; }
        str_append_cstr(dst, piece);
        n += 1;
        if kcl_kind() == KC_COMMA { kcl_adv(); }
        else if kcl_kind() == KC_RBRACK { kcl_adv(); return true; }
        else { return kcl_fail(err, "expected ',' or ']'"); }
    }
}

fn kcl_take_exitcodes(dst: i64[8]&, n: i64&, err: u8[>..]&) -> bool {
    n = 0;
    if kcl_kind() != KC_LBRACK { return kcl_fail(err, "expected a list"); }
    kcl_adv();
    if kcl_kind() == KC_RBRACK { kcl_adv(); return true; }
    loop {
        var v: i64 = 0;
        if !kcl_take_int(v, err) { return false; }
        if n >= 8 { return kcl_fail(err, "too many exitcodes"); }
        dst[n] = v;
        n += 1;
        if kcl_kind() == KC_COMMA { kcl_adv(); }
        else if kcl_kind() == KC_RBRACK { kcl_adv(); return true; }
        else { return kcl_fail(err, "expected ',' or ']'"); }
    }
}

fn kcl_take_env_value(out: u8[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    if kcl_kind() == KC_NUMBER {
        var n: i64 = 0;
        if !kcl_take_int(n, err) { return false; }
        out.append(str(n));
        return true;
    }
    if kcl_kind() == KC_TRUE { out.append("true"); kcl_adv(); return true; }
    if kcl_kind() == KC_FALSE { out.append("false"); kcl_adv(); return true; }
    return kcl_take_string(out, err);
}

fn kcl_take_env_body(dst: Str&, err: u8[>..]&) -> bool {
    str_clear(dst);
    while kcl_kind() != KC_RBRACE {
        if kcl_kind() == KC_EOF { return kcl_fail(err, "expected '}'"); }
        // The emitter writes `A = "1", B = "two"`. Commas are separators.
        if kcl_kind() == KC_COMMA { kcl_adv(); continue; }
        if kcl_kind() != KC_IDENT && kcl_kind() != KC_STRING { return kcl_fail(err, "expected an env key"); }
        var key: u8[>..] = [];
        kcl_copy(key);
        kcl_adv();
        if kcl_kind() != KC_EQ && kcl_kind() != KC_COLON { return kcl_fail(err, "expected '='"); }
        kcl_adv();
        var val: u8[>..] = [];
        if !kcl_take_env_value(val, err) { return false; }
        str_append(dst, key);
        str_push(dst, '=');
        str_append(dst, val);
        str_push(dst, 0);
    }
    kcl_adv();
    return true;
}

fn kcl_take_env(dst: Str&, err: u8[>..]&) -> bool {
    str_clear(dst);
    if kcl_kind() != KC_LBRACE { return kcl_fail(err, "expected an object"); }
    kcl_adv();
    return kcl_take_env_body(dst, err);
}
