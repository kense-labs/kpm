// Worker log files, bounded ring storage, and tail queries.

import std;
import shared.text;
import infrastructure.config.repository;
import infrastructure.posix.paths;
import infrastructure.posix.ffi;

namespace kpm;

struct WorkerLog {
    slot: i64 = -1,
    used: i64 = 0,
    next: i64 = 0,
    errors: i64 = 0,
    path: Str = Str {},
}

let LOG_RING_SIZE: i64 = 32768;
struct LogRing { bytes: u8[32768] = [0; 32768] }

var log_rings: LogRing[>..<] = [];
var free_log_slots: i64[>..<] = [];

fn reset_log_storage() {
    log_rings.clear();
    free_log_slots.clear();
}

fn release_log(log: WorkerLog&) {
    if log.slot >= 0 {
        free_log_slots.push(log.slot);
        log.slot = -1;
    }
}

fn configure_worker_log(log: WorkerLog&, name: Str, output: Str) {
    var path: u8[>..] = [];
    if output.n > 0 {
        resolve_path(str_get(output), path);
    } else {
        var dir: u8[>..] = [];
        resolve_path(cfg_log_dir, dir);
        var base: u8[>..] = [];
        base.append(str_get(name));
        base.append(".log");
        path_join(path, dir, base);
    }
    if !str_eq(log.path, path) {
        if log.slot >= 0 {
            release_log(log);
            log.used = 0;
            log.next = 0;
        }
        mkdir_parent(path);
        str_set(log.path, path);
    }
}

fn buffer_log(log: WorkerLog&, chunk: u8[:]) {
    if log.slot < 0 {
        if free_log_slots.len > 0 { log.slot = free_log_slots.pop(); }
        else {
            log.slot = log_rings.len;
            log_rings.push(LogRing {});
        }
    }
    let slot = log.slot;
    let start = max(0, chunk.len - LOG_RING_SIZE);
    let first = min(LOG_RING_SIZE - log.next, chunk.len - start);
    let end = log.next + first;
    kpm_copy_bytes(log_rings[slot].bytes[log.next..end], chunk[start..start + first]);
    let rest = chunk.len - start - first;
    if rest > 0 {
        kpm_copy_bytes(log_rings[slot].bytes[..rest], chunk[start + first..]);
    }
    log.next = (end + rest) % LOG_RING_SIZE;
    log.used = min(LOG_RING_SIZE, log.used + chunk.len);
}

fn record_log(log: WorkerLog&, name: Str, output: Str, chunk: u8[:]) {
    if chunk.len == 0 { return; }
    buffer_log(log, chunk);
    if log.path.n == 0 { configure_worker_log(log, name, output); }
    let path = str_get(log.path);
    if !kpm_log_enqueue(path, chunk) {
        log.errors += 1;
        if log.errors == 1 { dlog(str("log queue rejected output for ", path)); }
    }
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

// Count line boundaries from the end, then read only the bytes selected.
fn read_file_tail(fd: i32, wanted: i64&, end_of_log: bool&, limit: i64, out: u8[>..]&) -> bool {
    out.clear();
    if fd < 0 { return false; }
    let end = kpm_file_size(fd);
    if end <= 0 { return end == 0; }
    let lower = max(0, end - limit);
    var bytes: u8[8192] = [0; 8192];
    var start = end;
    while wanted > 0 && start > lower {
        let offset = max(lower, start - bytes.len);
        let size = start - offset;
        if kpm_read_at(fd, offset, bytes[..size]) != size { return false; }
        var i = size;
        start = offset;
        while i > 0 {
            i -= 1;
            let last = end_of_log;
            end_of_log = false;
            if bytes[i] != '\n' || last { continue; }
            wanted -= 1;
            if wanted == 0 { start = offset + i + 1; break; }
        }
    }
    while start < end {
        let n = kpm_read_at(fd, start, bytes[..min(bytes.len, end - start)]);
        if n <= 0 { out.clear(); return false; }
        out.append(bytes[..n]);
        start += n;
    }
    return true;
}

fn read_worker_tail(log: WorkerLog&, tail: i64, limit: i64, out: u8[>..]&) -> bool {
    out.clear();
    var current: u8[>..] = [];
    let path = str_get(log.path);
    let files = kpm_log_snapshot(path);
    if files < 0 { return false; }
    let current_fd = ((files >> 32) - 1) as i32;
    let older_fd = ((files & 4294967295) - 1) as i32;
    defer kpm_close_fd(current_fd);
    defer kpm_close_fd(older_fd);
    var wanted = if tail > 0 { tail } else { 100 };
    var end_of_log = true;
    let on_disk = read_file_tail(current_fd, wanted, end_of_log, limit, current);
    if wanted > 0 && current.len < limit {
        var rotated: u8[>..] = [];
        if read_file_tail(older_fd, wanted, end_of_log, limit - current.len, rotated) {
            out.append(rotated);
        }
    }
    out.append(current);
    if on_disk || out.len > 0 || log.used == 0 { return true; }
    let slot = log.slot;
    let end = log.next;
    let used = min(limit, log.used);
    var raw: u8[>..] = [];
    if used > end { raw.append(log_rings[slot].bytes[LOG_RING_SIZE - (used - end)..]); }
    raw.append(log_rings[slot].bytes[max(0, end - used)..end]);
    tail_text(raw, tail, out);
    return true;
}
