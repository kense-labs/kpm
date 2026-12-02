// Resolve paths under the instance root and record daemon diagnostics.

import std;
import os;
import shared.text;

namespace kpm;

var root_dir: u8[>..] = [];
var trace_lifecycle = false;

fn enable_lifecycle_trace() {
    var toggle: u8[>..] = [];
    trace_lifecycle = env("KPM_LIFECYCLE_TRACE", toggle) && toggle[..] == "1";
}

fn lifecycle_trace(phase: u8[:], worker: u8[:] = "-") {
    if !trace_lifecycle { return; }
    write_stderr(str("kpm-phase\t", clock_ns(), "\t", phase, "\t", worker, "\n"));
    flush_stderr();
}

fn config_path(out: u8[>..]&) { path_join(out, root_dir, "kpm.kcl"); }

fn run_path(name: u8[:], out: u8[>..]&) {
    var dir: u8[>..] = [];
    path_join(dir, root_dir, "run");
    path_join(out, dir, name);
}

fn resolve_path(path: u8[:], out: u8[>..]&) {
    out.clear();
    if path.len == 0 { return; }
    if path[0] == '/' { out.append(path); return; }
    path_join(out, root_dir, path);
}

fn mkdir_p(path: u8[:]) -> bool {
    if path.len == 0 { return false; }
    var cur: u8[>..] = [];
    var i = 0;
    if path[0] == '/' {
        cur.push('/');
        i = 1;
    }
    while i < path.len {
        while i < path.len && path[i] == '/' { i += 1; }
        let start = i;
        while i < path.len && path[i] != '/' { i += 1; }
        if i == start { break; }
        if cur.len > 0 && cur[cur.len - 1] != '/' { cur.push('/'); }
        cur.append(path[start..i]);
        if !make_dir(cur) { return false; }
    }
    return is_dir(path) || file_exists(path) || make_dir(path);
}

fn mkdir_parent(path: u8[:]) -> bool {
    var i = path.len;
    while i > 0 {
        i -= 1;
        if path[i] == '/' {
            if i == 0 { return true; }
            return mkdir_p(path[..i]);
        }
    }
    return true;
}

// Join a directory and a name. `out` is replaced. `a` and `b` must not alias `out`.
fn path_join(out: u8[>..]&, a: u8[:], b: u8[:]) {
    out.clear();
    out.append(a);
    if a.len > 0 && a[a.len - 1] != '/' && b.len > 0 { out.push('/'); }
    if b.len > 0 && b[0] == '/' { out.clear(); }
    if b.len > 0 && b[0] == '/' { out.append(b); } else { out.append(b); }
}

fn parent_dir(path: u8[:], out: u8[>..]&) {
    var end = path.len;
    while end > 0 && path[end - 1] == '/' { end -= 1; }
    var i = end;
    while i > 0 && path[i - 1] != '/' { i -= 1; }
    out.clear();
    out.append(path[..i]);
}

fn default_root(out: u8[>..]&) {
    out.clear();
    if env("KPM_ROOT", out) && out.len > 0 { return; }
    out.clear();
    var home: u8[>..] = [];
    if env("HOME", home) && home.len > 0 {
        path_join(out, home, ".kpm");
        return;
    }
    out.clear();
    out.append("./.kpm");
}

fn dlog(msg: u8[:]) {
    write_stderr("kpm: ");
    write_stderr(msg);
    if msg.len == 0 || msg[msg.len - 1] != '\n' { write_stderr("\n"); }
    flush_stderr();
    if root_dir.len == 0 { return; }
    var path: u8[>..] = [];
    path_join(path, root_dir, "kpm.log");
    var line: u8[>..] = [];
    line.append(str(time_ns()));
    line.push(' ');
    line.append(msg);
    if line.len == 0 || line[line.len - 1] != '\n' { line.push('\n'); }
    append_file(path, line);
}
