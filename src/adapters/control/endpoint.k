// Discover and publish the daemon endpoint and read control lines.

import std;
import os;
import json;
import net;
import shared.json;
import adapters.control.sha1;
import infrastructure.config.repository;
import infrastructure.posix.paths;
import infrastructure.posix.ffi;

namespace kpm;

let MAX_CONTROL_LINE: i64 = 1048576;
let MAX_REPLY_LINE: i64 = 16777216;
var instance_id: u8[>..] = [];

fn read_head(sock: i64, line: u8[>..]&, rest: u8[>..]&, limit: i64 = MAX_CONTROL_LINE) -> bool {
    line.clear();
    rest.clear();
    var buf: u8[>..] = [];
    while buf.len < limit {
        var i = buf.len;
        let n = net::read(sock, buf, min(4096, limit - buf.len));
        if n <= 0 { return false; }
        while i < buf.len && buf[i] != '\n' { i += 1; }
        if i < buf.len && buf[i] == '\n' {
            var end = i;
            if end > 0 && buf[end - 1] == '\r' { end -= 1; }
            line.append(buf[..end]);
            if i + 1 < buf.len { rest.append(buf[i + 1..]); }
            return line.len > 0;
        }
    }
    return false;
}

fn read_request(sock: i64, out: u8[>..]&) -> bool {
    var rest: u8[>..] = [];
    return read_head(sock, out, rest, MAX_REPLY_LINE);
}

fn probe_tcp(host: u8[:], port: i64) -> bool {
    if port <= 0 || port > 65535 { return false; }
    let sock = net::connect_tcp(host, port as i32, 300);
    if sock <= 0 { return false; }
    net::close(sock);
    return true;
}

fn write_run_file(name: u8[:], body: u8[:]) -> bool {
    var path: u8[>..] = [];
    run_path(name, path);
    return kpm_write_config(path, body) >= 0;
}

fn clear_run_files() {
    var path: u8[>..] = [];
    run_path("instance", path);
    delete_file(path);
    run_path("port", path);
    delete_file(path);
    run_path("kpm.pid", path);
    delete_file(path);
}

fn publish_instance() -> bool {
    var secret: u8[24] = [0; 24];
    if !random_bytes(secret) { return false; }
    sha1_hex(secret, instance_id);
    var record: u8[>..] = [];
    record.append("{\"host\":");
    if cfg_host == "0.0.0.0" { json_string(record, "127.0.0.1"); }
    else if cfg_host == "::" { json_string(record, "::1"); }
    else { json_string(record, cfg_host); }
    record.append(",\"port\":");
    record.append(str(listen_port));
    record.append(",\"id\":");
    json_string(record, instance_id);
    record.append("}\n");
    return write_run_file("kpm.pid", str(getpid(), "\n")) &&
           write_run_file("instance", record) &&
           write_run_file("port", str(listen_port, "\n"));
}

fn read_instance(host: u8[>..]&, port: i64&, id: u8[>..]&) -> bool {
    var path: u8[>..] = [];
    run_path("instance", path);
    var body: u8[>..] = [];
    if stat_size(path, true) > 4096 || !read_file(path, body) { return false; }
    host.clear();
    id.clear();
    port = 0;
    var scratch: u8[>..] = [];
    var r = json::reader(body);
    json::each_member(r) { key =>
        if key == "host" { read_buf(r, host, scratch); }
        else if key == "port" { port = json::read_int(r); }
        else if key == "id" { read_buf(r, id, scratch); }
        else { json::skip(r); }
    };
    return json::finish(r) && host.len > 0 && port > 0 && port <= 65535 && id.len == 40;
}

fn probe_instance() -> bool {
    var host: u8[>..] = [];
    var port: i64 = 0;
    var id: u8[>..] = [];
    if !read_instance(host, port, id) { return false; }
    return probe_endpoint(host, port, id);
}

fn probe_endpoint(host: u8[:], port: i64, id: u8[:]) -> bool {
    let sock = net::connect_tcp(host, port as i32, 250);
    if sock <= 0 { return false; }
    defer net::close(sock);
    net::set_timeout(sock, 250, 250);
    if !net::write_all(sock, "{\"cmd\":\"hello\"}\n") { return false; }
    var reply: u8[>..] = [];
    var rest: u8[>..] = [];
    if !read_head(sock, reply, rest, 4096) { return false; }
    return reply == str("{\"ok\":true,\"message\":\"", id, "\"}");
}
