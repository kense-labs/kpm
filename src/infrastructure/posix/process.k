// Find the installed helpers and launch a child through POSIX.

import std;
import os;
import shared.text;
import infrastructure.posix.paths;
import infrastructure.posix.ffi;

namespace kpm;

fn helper_path(name: u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if name == "kpm-runas" {
        if env("KPM_RUNAS", out) && file_exists(out) { return true; }
        out.clear();
    }
    if name == "kpm-detach" {
        if env("KPM_DETACH", out) && file_exists(out) { return true; }
        out.clear();
    }
    var exe: u8[>..] = [];
    if !resource_dir(exe) { return false; }
    path_join(out, exe, name);
    return file_exists(out);
}

fn spawn_managed(argv: u8[:], cwd: u8[:], user: u8[:], envb: u8[:], input: u8[:]) -> i64, i32 {
    var helper: u8[>..] = [];
    if !helper_path("kpm-runas", helper) {
        if user.len > 0 { return -1, -1; }
        return proc_spawn_ex(argv, cwd, envb, true, input, true, true), -1;
    }
    let pipe = kpm_exec_pipe();
    if pipe < 0 { return -1, -1; }
    let reader = (pipe >> 32) as i32;
    let writer = (pipe & 4294967295) as i32;
    defer kpm_close_fd(writer);
    var envfd: i32 = -1;
    defer kpm_close_fd(envfd);
    if user.len > 0 {
        var path: u8[>..] = [];
        run_path(".env.XXXXXXXX", path);
        envfd = kpm_launch_env(path, envb);
        if envfd < 0 { kpm_close_fd(reader); return -1, -1; }
    }
    var wrapped: u8[>..] = [];
    append_cstr(wrapped, helper);
    append_cstr(wrapped, "--launch");
    append_cstr(wrapped, str(writer));
    append_cstr(wrapped, str(envfd));
    append_cstr(wrapped, user);
    append_cstr(wrapped, cwd);
    append_cstr(wrapped, "--");
    wrapped.append(argv);
    let env_data = if envfd < 0 { envb } else { "" };
    let id = proc_spawn_ex(wrapped, "", env_data, envfd < 0, input, true, true);
    if id <= 0 { kpm_close_fd(reader); return -1, -1; }
    return id, reader;
}
