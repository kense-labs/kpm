// Common JSON string and byte-log encoding.

import std;
import json;
import shared.text;

namespace kpm;

fn read_buf(r: json::Reader&, dst: u8[>..]&, scratch: u8[>..]&) {
    let s = json::read_string(r, scratch);
    buf_set(dst, s);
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
