// Fetch a bounded HTTPS artifact and publish the completed download.

import std;
import os;
import shared.text;
import infrastructure.posix.paths;
import infrastructure.posix.ffi;

namespace kpm;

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

let OTA_LIMIT: i64 = 67108864;
var ota_proc: i64 = -1;
var ota_path: u8[>..] = [];
var ota_stderr: u8[>..] = [];
var ota_deadline: i64 = 0;
var ota_cancelled: bool = false;

fn start_ota(url: u8[:], err: u8[>..]&) -> bool {
    if ota_proc > 0 { buf_set(err, "another OTA download is running"); return false; }
    if !ota_allowed(url) { buf_set(err, "rejected url"); return false; }
    var tmp: u8[>..] = [];
    run_path(".ota.part.XXXXXXXX", tmp);
    tmp.push(0);
    if !kpm_reserve_temp(tmp) { buf_set(err, "cannot create an OTA temporary file"); return false; }
    buf_set(ota_path, tmp[..tmp.len - 1]);
    var argv: u8[>..] = [];
    append_cstr(argv, "/usr/bin/curl");
    append_cstr(argv, "--disable");
    append_cstr(argv, "-fsS");
    append_cstr(argv, "--globoff");
    append_cstr(argv, "--proto");
    append_cstr(argv, "=https");
    append_cstr(argv, "--max-time");
    append_cstr(argv, "20");
    append_cstr(argv, "--max-filesize");
    append_cstr(argv, str(OTA_LIMIT));
    var ca: u8[>..] = [];
    if env("KPM_OTA_CA", ca) && file_exists(ca) {
        append_cstr(argv, "--cacert");
        append_cstr(argv, ca);
    }
    append_cstr(argv, "-o");
    append_cstr(argv, ota_path);
    append_cstr(argv, "--");
    append_cstr(argv, url);
    finish_argv(argv);
    ota_proc = proc_spawn_ex(argv, "", "", true, "", true, true);
    if ota_proc <= 0 {
        delete_file(ota_path);
        ota_path.clear();
        buf_set(err, "cannot start OTA download");
        return false;
    }
    ota_stderr.clear();
    ota_deadline = clock_ns() + 25000000000;
    ota_cancelled = false;
    return true;
}

// Zero means the download is still running.
fn poll_ota(err: u8[>..]&) -> i64 {
    if ota_proc <= 0 { return -1; }
    var chunk: u8[>..] = [];
    for i in 4 {
        chunk.clear();
        if proc_read_out(ota_proc, chunk, 4096) <= 0 { break; }
    }
    for i in 4 {
        chunk.clear();
        if proc_read_err(ota_proc, chunk, 4096) <= 0 { break; }
        if ota_stderr.len < 180 { ota_stderr.append(chunk[..min(chunk.len, 180 - ota_stderr.len)]); }
    }
    if (proc_poll(ota_proc, 0) & 4) == 0 {
        if !ota_cancelled && (clock_ns() >= ota_deadline || stat_size(ota_path, true) > OTA_LIMIT) {
            ota_cancelled = true;
            proc_kill(ota_proc, 9);
        }
        return 0;
    }
    let result = proc_wait(ota_proc);
    proc_close(ota_proc);
    ota_proc = -1;
    let size = stat_size(ota_path, true);
    var dest: u8[>..] = [];
    run_path("ota.fetch", dest);
    let ok = result == 0 && !ota_cancelled && size >= 0 && size <= OTA_LIMIT && rename_file(ota_path, dest);
    if !ok {
        delete_file(ota_path);
        if ota_stderr.len > 0 { buf_set(err, str("ota fetch failed: ", trim(ota_stderr))); }
        else { buf_set(err, "ota fetch failed"); }
    }
    ota_path.clear();
    ota_stderr.clear();
    return if ok { 1 } else { -1 };
}

fn cancel_ota() {
    if ota_proc <= 0 { return; }
    ota_cancelled = true;
    proc_kill(ota_proc, 9);
    delete_file(ota_path);
}
