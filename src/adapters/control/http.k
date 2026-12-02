// Serve the status dashboard and negotiate WebSocket log upgrades.

import std;
import shared.text;
import domain.catalog;
import application.supervisor;
import adapters.control.sha1;
import infrastructure.config.repository;

namespace kpm;

let HTTP_HEADER_LIMIT: i64 = 65536;

fn blank_headers(buf: u8[:]) -> bool {
    if contains_text(buf, "\r\n\r\n") { return true; }
    if contains_text(buf, "\n\n") { return true; }
    return false;
}

fn header_value(headers: u8[:], name: u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var i = 0;
    while i < headers.len {
        let start = i;
        while i < headers.len && headers[i] != '\n' { i += 1; }
        let row = trim(headers[start..i]);
        if row.len == 0 { return false; }
        let key, value, ok = split_once(row, ':');
        if ok && same_word(key, name) {
            out.append(trim(value));
            return out.len > 0;
        }
        if i < headers.len { i += 1; }
    }
    return false;
}

fn http_authorized(headers: u8[:]) -> bool {
    if cfg_token.len == 0 { return true; }
    var auth: u8[>..] = [];
    return header_value(headers, "Authorization", auth) &&
           starts_with(auth, "Bearer ") && auth[7..] == cfg_token[..];
}

fn logs_name(path: u8[:], name: u8[>..]&) -> bool {
    let prefix = "/logs/";
    if path.len <= prefix.len || path[..prefix.len] != prefix { return false; }
    name.clear();
    var i = prefix.len;
    while i < path.len && path[i] != '?' && path[i] != '#' {
        name.push(path[i]);
        i += 1;
    }
    return valid_name(name);
}

fn http_reply(out: u8[>..]&, status: u8[:], kind: u8[:], body: u8[:]) {
    out.clear();
    out.append("HTTP/1.1 ");
    out.append(status);
    out.append("\r\nContent-Type: ");
    out.append(kind);
    out.append("\r\nContent-Length: ");
    out.append(str(body.len));
    out.append("\r\nConnection: close\r\n\r\n");
    out.append(body);
}

fn dashboard_body(out: u8[>..]&) {
    out.clear();
    out.append("<!DOCTYPE html><title>kpm</title><pre>\n");
    for pi in programs.len {
        if programs[pi].removed { continue; }
        var shown = false;
        for wi in workers.len {
            if workers[wi].removed || workers[wi].prog != pi { continue; }
            out.append(str_get(programs[pi].name));
            out.push(' ');
            out.append(state_name(workers[wi].state));
            out.push('\n');
            shown = true;
        }
        if !shown {
            out.append(str_get(programs[pi].name));
            out.append(" STOPPED\n");
        }
    }
    out.append("</pre>\n");
}

fn ws_handshake(out: u8[>..]&, key: u8[:]) {
    var accept: u8[>..] = [];
    ws_accept(key, accept);
    out.clear();
    out.append("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ");
    out.append(accept);
    out.append("\r\n\r\n");
}

fn ws_request(headers: u8[:], key: u8[>..]&) -> bool {
    var field: u8[>..] = [];
    if !header_value(headers, "Upgrade", field) || !same_word(field, "websocket") { return false; }
    if !header_value(headers, "Connection", field) { return false; }
    var upgrade = false;
    for word in split(field, ',') {
        if same_word(trim(word), "upgrade") { upgrade = true; }
    }
    if !upgrade || !header_value(headers, "Sec-WebSocket-Version", field) || field != "13" { return false; }
    if !header_value(headers, "Sec-WebSocket-Key", key) || key.len != 24 || key[22..] != "==" { return false; }
    for b in key[..22] {
        if !((b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') ||
             (b >= '0' && b <= '9') || b == '+' || b == '/') { return false; }
    }
    return true;
}

fn handle_http(line: u8[:], headers: u8[:], out: u8[>..]&) -> i64 {
    let rest = line[4..];
    let path, protocol, separated = split_once(rest, ' ');
    if !separated || protocol != "HTTP/1.1" {
        http_reply(out, "400 Bad Request", "text/plain", "");
        return -1;
    }
    if !http_authorized(headers) {
        http_reply(out, "401 Unauthorized", "text/plain", "");
        return -1;
    }
    var name: u8[>..] = [];
    if logs_name(path, name) {
        var key: u8[>..] = [];
        if !ws_request(headers, key) {
            http_reply(out, "400 Bad Request", "text/plain", "");
            return -1;
        }
        let pi = find_program(name);
        if pi < 0 {
            http_reply(out, "404 Not Found", "text/plain", "");
            return -1;
        }
        ws_handshake(out, key);
        return programs[pi].id;
    }
    let bare, _, _ = split_once(path, '?');
    if bare == "/" {
        var body: u8[>..] = [];
        dashboard_body(body);
        http_reply(out, "200 OK", "text/html; charset=utf-8", body);
        return -1;
    }
    http_reply(out, "404 Not Found", "text/plain", "");
    return -1;
}
