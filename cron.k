// Five-field cron fires once per matching UTC minute. A sixth field is the
// second, so a test can fire without waiting for the next minute.
// Day-of-month and day-of-week are OR'd when both are restricted.

import std;

namespace kpm;

struct CronSpec {
    sec: u64 = 0,
    min: u64 = 0,
    hour: u32 = 0,
    dom: u32 = 0,
    mon: u32 = 0,
    dow: u32 = 0,
    nfields: i64 = 0,
    dom_any: bool = false,
    dow_any: bool = false,
}

fn cron_valid(expr: u8[:]) -> bool {
    var spec = CronSpec {};
    return cron_parse(expr, spec);
}

fn cron_due(expr: u8[:], unix_sec: i64) -> bool {
    var spec = CronSpec {};
    if !cron_parse(expr, spec) { return false; }
    return cron_match(spec, unix_sec);
}

fn cron_bucket(expr: u8[:], unix_sec: i64) -> i64 {
    var spec = CronSpec {};
    if !cron_parse(expr, spec) { return -1; }
    if spec.nfields >= 6 { return unix_sec; }
    return unix_sec / 60;
}

fn cron_u64_on(mask: u64, bit: i64) -> u64 {
    if bit < 0 || bit >= 64 { return mask; }
    return mask | ((1 as u64) << (bit as u64));
}

fn cron_u64_has(mask: u64, bit: i64) -> bool {
    if bit < 0 || bit >= 64 { return false; }
    return (mask & ((1 as u64) << (bit as u64))) != (0 as u64);
}

fn cron_u32_on(mask: u32, bit: i64) -> u32 {
    if bit < 0 || bit >= 32 { return mask; }
    return mask | ((1 as u32) << (bit as u32));
}

fn cron_u32_has(mask: u32, bit: i64) -> bool {
    if bit < 0 || bit >= 32 { return false; }
    return (mask & ((1 as u32) << (bit as u32))) != (0 as u32);
}

fn cron_mark(spec: CronSpec&, which: i64, value: i64) {
    var v = value;
    if which == 5 && v == 7 { v = 0; }
    if which == 0 { spec.sec = cron_u64_on(spec.sec, v); }
    else if which == 1 { spec.min = cron_u64_on(spec.min, v); }
    else if which == 2 { spec.hour = cron_u32_on(spec.hour, v); }
    else if which == 3 { spec.dom = cron_u32_on(spec.dom, v); }
    else if which == 4 { spec.mon = cron_u32_on(spec.mon, v); }
    else if which == 5 { spec.dow = cron_u32_on(spec.dow, v); }
}

fn cron_number(text: u8[:], at: i64&, n: i64&) -> bool {
    if at >= text.len || text[at] < '0' || text[at] > '9' { return false; }
    var v: i64 = 0;
    while at < text.len && text[at] >= '0' && text[at] <= '9' {
        let digit: i64 = text[at] - 48;
        if v > (9223372036854775807 - digit) / 10 { return false; }
        v = v * 10 + digit;
        at += 1;
    }
    n = v;
    return true;
}

fn cron_part(spec: CronSpec&, part: u8[:], which: i64, lo: i64, hi: i64) -> bool {
    if part.len == 0 { return false; }
    var at = 0;
    var a = lo;
    var b = hi;
    var step: i64 = 1;
    var ranged = false;
    if part[at] == '*' {
        at += 1;
        a = lo;
        b = hi;
        ranged = true;
    } else {
        if !cron_number(part, at, a) { return false; }
        if at < part.len && part[at] == '-' {
            at += 1;
            if !cron_number(part, at, b) { return false; }
            ranged = true;
        } else { b = a; }
    }
    if at < part.len && part[at] == '/' {
        at += 1;
        if !cron_number(part, at, step) || step <= 0 { return false; }
        if !ranged { b = hi; }
    }
    if at != part.len { return false; }
    if a < lo || b > hi || a > b { return false; }
    var v = a;
    while v <= b {
        cron_mark(spec, which, v);
        if step > b - v { break; }
        v += step;
    }
    return true;
}

fn cron_field(spec: CronSpec&, field: u8[:], which: i64, lo: i64, hi: i64) -> bool {
    if field.len == 0 { return false; }
    var i = 0;
    while i <= field.len {
        let start = i;
        while i < field.len && field[i] != ',' { i += 1; }
        if i == start { return false; }
        if !cron_part(spec, field[start..i], which, lo, hi) { return false; }
        if i == field.len { return true; }
        i += 1;
        if i == field.len { return false; }
    }
    return false;
}

fn cron_parse(expr: u8[:], spec: CronSpec&) -> bool {
    spec.sec = 0;
    spec.min = 0;
    spec.hour = 0;
    spec.dom = 0;
    spec.mon = 0;
    spec.dow = 0;
    spec.nfields = 0;
    spec.dom_any = false;
    spec.dow_any = false;
    var start: i64[6] = [0; 6];
    var nlen: i64[6] = [0; 6];
    var n = 0;
    var i = 0;
    while i < expr.len {
        while i < expr.len && (expr[i] == ' ' || expr[i] == '\t') { i += 1; }
        if i >= expr.len { break; }
        if n >= 6 { return false; }
        let s = i;
        while i < expr.len && expr[i] != ' ' && expr[i] != '\t' { i += 1; }
        start[n] = s;
        nlen[n] = i - s;
        n += 1;
    }
    if n != 5 && n != 6 { return false; }
    spec.nfields = n;
    var base = 0;
    if n == 6 {
        let field = expr[start[0]..start[0] + nlen[0]];
        if !cron_field(spec, field, 0, 0, 59) { return false; }
        base = 1;
    } else {
        var s = 0;
        while s < 60 {
            spec.sec = cron_u64_on(spec.sec, s);
            s += 1;
        }
    }
    let minute = expr[start[base]..start[base] + nlen[base]];
    let hour = expr[start[base + 1]..start[base + 1] + nlen[base + 1]];
    let dom = expr[start[base + 2]..start[base + 2] + nlen[base + 2]];
    let month = expr[start[base + 3]..start[base + 3] + nlen[base + 3]];
    let dow = expr[start[base + 4]..start[base + 4] + nlen[base + 4]];
    if !cron_field(spec, minute, 1, 0, 59) { return false; }
    if !cron_field(spec, hour, 2, 0, 23) { return false; }
    if !cron_field(spec, dom, 3, 1, 31) { return false; }
    if !cron_field(spec, month, 4, 1, 12) { return false; }
    if !cron_field(spec, dow, 5, 0, 7) { return false; }
    spec.dom_any = dom == "*";
    spec.dow_any = dow == "*";
    return true;
}

fn cron_civil(days: i64, y: i64&, m: i64&, d: i64&) {
    let z = days + 719468;
    let era = z / 146097;
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    var yy = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    d = doy - (153 * mp + 2) / 5 + 1;
    if mp < 10 { m = mp + 3; }
    else { m = mp - 9; }
    if m <= 2 { yy += 1; }
    y = yy;
}

fn cron_match(spec: CronSpec&, unix_sec: i64) -> bool {
    var days = unix_sec / 86400;
    var sod = unix_sec % 86400;
    if sod < 0 {
        sod += 86400;
        days -= 1;
    }
    let ss = sod % 60;
    let mm = (sod / 60) % 60;
    let hh = sod / 3600;
    var y: i64 = 0;
    var mo: i64 = 0;
    var d: i64 = 0;
    cron_civil(days, y, mo, d);
    var dow = (days + 4) % 7;
    if dow < 0 { dow += 7; }
    if !cron_u64_has(spec.sec, ss) { return false; }
    if !cron_u64_has(spec.min, mm) { return false; }
    if !cron_u32_has(spec.hour, hh) { return false; }
    if !cron_u32_has(spec.mon, mo) { return false; }
    let dom_ok = cron_u32_has(spec.dom, d);
    let dow_ok = cron_u32_has(spec.dow, dow);
    if spec.dom_any && spec.dow_any { return true; }
    if spec.dom_any { return dow_ok; }
    if spec.dow_any { return dom_ok; }
    return dom_ok || dow_ok;
}
