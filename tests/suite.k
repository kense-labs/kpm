// Run component checks and end-to-end scenes in an isolated workspace.

import std;
import os;
import .assertions;
import .components;
import .end_to_end;
import kpm_core.application.supervisor;
import kpm_core.infrastructure.posix.paths;
import kpm_core.infrastructure.posix.ffi;

namespace kpm_test;

fn create_test_dir() -> bool {
    var tmp: u8[>..] = [];
    temp_dir(tmp);
    // Leave room for run/k.sock under Darwin's Unix socket path limit.
    if tmp.len > 50 { kpm::buf_set(tmp, "/tmp"); }
    var pattern: u8[>..] = [];
    kpm::path_join(pattern, tmp, "kpm.XXXXXXXX");
    pattern.push(0);
    if !kpm::kpm_mkdtemp(pattern) { return false; }
    test_dir.append(pattern[..pattern.len - 1]);
    return true;
}

fn clean_test_dir() {
    var argv: u8[>..] = [];
    arg_add(argv, "/bin/rm");
    arg_add(argv, "-rf");
    arg_add(argv, "--");
    arg_add(argv, test_dir);
    kpm::finish_argv(argv);
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    if spawn_wait(argv, out, err, 5000) != 0 { expect(false, "remove test directory"); }
}

fn run_suite() -> i64 {
    if !create_test_dir() {
        write_stderr("cannot create isolated kpm test directory\n");
        return 1;
    }
    check_digest();
    check_schedule();
    check_url();
    check_policy();
    check_template();
    check_order();
    check_kcl();
    check_ini();
    check_engine();
    check_action_deadline();
    check_log_ring();
    check_overdue_control_wait();
    if fails == 0 { check_e2e(); }
    else { kpm::engine_reset(); }
    stop_daemon();
    clean_test_dir();
    if fails == 0 {
        write_stdout("ok\n");
        flush_stdout();
        return 0;
    }
    write_stderr(str(fails, " failed\n"));
    flush_stderr();
    return 1;
}
