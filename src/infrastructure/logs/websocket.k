// Fan out stdout to bounded WebSocket subscriptions keyed by program ID.

import std;
import os;
import net;
import domain.catalog;
import infrastructure.posix.ffi;

namespace kpm;

struct LogSub {
    sock: i64 = -1,
    prog: i64 = -1,
    recv: u64 = 0,
    send: u64 = 0,
    blocked_ns: i64 = 0,
    closing: bool = false,
}

let LOG_SUB_LIMIT: i64 = 128;
let LOG_SEND_LIMIT: i64 = 262144;
var log_subs: LogSub[>..<] = [];
var dropped_log_subs: i64 = 0;

fn log_subscribe(sock: i64, program_id: i64) {
    var slot = -1;
    for i in log_subs.len {
        if log_subs[i].sock <= 0 { slot = i; break; }
    }
    if slot < 0 && log_subs.len < LOG_SUB_LIMIT {
        slot = log_subs.len;
        log_subs.push(LogSub {});
    }
    if slot < 0 {
        dropped_log_subs += 1;
        net::close(sock);
        return;
    }
    let i = slot;
    log_subs[i].sock = sock;
    log_subs[i].prog = program_id;
    log_subs[i].recv = kpm_buffer_new();
    log_subs[i].send = kpm_buffer_new();
    if log_subs[i].recv == 0 || log_subs[i].send == 0 { close_log_sub(i); }
}

fn close_log_sub(i: i64) {
    if log_subs[i].sock > 0 { net::close(log_subs[i].sock); }
    kpm_buffer_free(log_subs[i].recv);
    kpm_buffer_free(log_subs[i].send);
    log_subs[i] = LogSub {};
}

fn close_log_subs() {
    for i in log_subs.len { close_log_sub(i); }
    log_subs.clear();
}

fn prune_log_subs() {
    for i in log_subs.len {
        if log_subs[i].sock <= 0 { continue; }
        var found = false;
        for pi in programs.len {
            if !programs[pi].removed && programs[pi].id == log_subs[i].prog { found = true; break; }
        }
        if !found { close_log_sub(i); }
    }
}

fn ws_queue(i: i64, opcode: u8, payload: u8[:]) -> bool {
    if payload.len > 65535 { return false; }
    var frame: u8[>..] = [];
    frame.push(0x80 | opcode);
    if payload.len < 126 {
        frame.push(payload.len as u8);
    } else {
        frame.push(126);
        frame.push(((payload.len >> 8) & 255) as u8);
        frame.push((payload.len & 255) as u8);
    }
    frame.append(payload);
    return kpm_buffer_append(log_subs[i].send, frame, LOG_SEND_LIMIT);
}

fn ws_control(i: i64) -> bool {
    let buf = log_subs[i].recv;
    var bytes: u8[131] = [0; 131];
    for frames in 8 {
        let n = kpm_buffer_copy(buf, 0, bytes);
        if n < 2 { return true; }
        let kind = bytes[0];
        let size = (bytes[1] & 127) as i64;
        if (bytes[1] & 128) == 0 || size > 125 || (kind != 0x88 && kind != 0x89 && kind != 0x8a) {
            return false;
        }
        if n < size + 6 { return true; }
        for b in size { bytes[6 + b] = bytes[6 + b] ^ bytes[2 + b % 4]; }
        if kind == 0x88 {
            log_subs[i].closing = true;
            return ws_queue(i, 8, bytes[6..6 + size]);
        }
        if kind == 0x89 && !ws_queue(i, 10, bytes[6..6 + size]) { return false; }
        kpm_buffer_consume(buf, size + 6);
    }
    return true;
}

fn pump_log_subs() {
    let now = clock_ns();
    for i in log_subs.len {
        let sock = log_subs[i].sock;
        if sock <= 0 { continue; }
        if !log_subs[i].closing {
            var incoming: u8[>..] = [];
            let n = net::read_some(sock, incoming, 1024);
            if n == 0 || n == -1 ||
               (n > 0 && !kpm_buffer_append(log_subs[i].recv, incoming, 8192)) ||
               !ws_control(i) {
                close_log_sub(i);
                continue;
            }
        }
        var bytes: u8[16384] = [0; 16384];
        let queued = kpm_buffer_copy(log_subs[i].send, 0, bytes);
        if queued == 0 {
            log_subs[i].blocked_ns = 0;
            if log_subs[i].closing { close_log_sub(i); }
            continue;
        }
        let n = net::write_some(sock, bytes[..queued]);
        if n < 0 { close_log_sub(i); }
        else if n > 0 {
            kpm_buffer_consume(log_subs[i].send, n);
            log_subs[i].blocked_ns = 0;
        } else if log_subs[i].blocked_ns == 0 { log_subs[i].blocked_ns = now; }
        else if now - log_subs[i].blocked_ns >= 5000000000 {
            dropped_log_subs += 1;
            close_log_sub(i);
        }
    }
}

fn fanout_log(program_id: i64, chunk: u8[:]) {
    if chunk.len == 0 { return; }
    for i in log_subs.len {
        if log_subs[i].sock <= 0 || log_subs[i].closing || log_subs[i].prog != program_id { continue; }
        if !ws_queue(i, 2, chunk) {
            dropped_log_subs += 1;
            close_log_sub(i);
        }
    }
}
