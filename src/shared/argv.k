// Parse quoted command arguments for import and hooks.

import std;
import shared.text;

namespace kpm;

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
