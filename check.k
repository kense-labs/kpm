// Exercise kpm without joining the repo `k test` suite (that suite only
// collects *_test.k / test_*.k). Run: k run kpm/check.k

import std;
import os;
import net;
import .engine;
import .actions;
import .sha1;
import .native;

var fails: i64 = 0;
var daemon_id: i64 = -1;
var daemon_os_pid: i64 = 0;
var e2e_seq: i64 = 0;
var kpm_bin: u8[>..] = [];
var test_dir: u8[>..] = [];
var e2e_root: u8[>..] = [];
var e2e_token: u8[>..] = [];
var daemon_out: u8[>..] = [];
var daemon_err: u8[>..] = [];
var cli_out: u8[>..] = [];
var cli_err: u8[>..] = [];
var daemon_env: u8[>..] = [];
var https_id: i64 = -1;

fn expect(ok: bool, msg: u8[:]) {
    if ok {
        write_stdout("pass ");
        write_stdout(msg);
        write_stdout("\n");
        flush_stdout();
        return;
    }
    fails += 1;
    write_stderr("FAIL ");
    write_stderr(msg);
    write_stderr("\n");
    flush_stderr();
}

fn check_digest() {
    var hex: u8[>..] = [];
    kpm::sha1_hex("", hex);
    expect(hex == "da39a3ee5e6b4b0d3255bfef95601890afd80709", "sha1 of empty input");
    kpm::sha1_hex("abc", hex);
    expect(hex == "a9993e364706816aba3e25717850c26c9cd0d89d", "sha1 of abc");
    var accept: u8[>..] = [];
    kpm::ws_accept("dGhlIHNhbXBsZSBub25jZQ==", accept);
    expect(accept == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "websocket accept");
}

fn check_schedule() {
    expect(kpm::cron_valid("* * * * *"), "five-field cron");
    expect(kpm::cron_valid("* * * * * *"), "six-field cron");
    expect(!kpm::cron_valid("not a cron"), "invalid cron");
    expect(!kpm::cron_valid("* * *"), "short cron");
    expect(kpm::cron_due("* * * * * *", 0), "stars match the epoch");
    expect(kpm::cron_due("0 0 0 1 1 4", 0), "epoch is Thursday 1970-01-01");
    expect(!kpm::cron_due("1 0 0 1 1 *", 0), "second 1 misses the epoch");
    expect(kpm::cron_due("0 0 0 1 12 2", 1796083200), "2026-12-01 is Tuesday");
    expect(kpm::cron_due("0 0 0 2 12 2", 1796083200), "restricted dom and dow are OR");
    expect(!kpm::cron_due("0 0 0 2 12 1", 1796083200), "neither dom nor dow matches");
}

fn check_url() {
    expect(!kpm::ota_allowed("http://127.0.0.1/x"), "http url is rejected");
    expect(!kpm::ota_allowed("HTTPS://127.0.0.1/x"), "uppercase scheme is rejected");
    expect(!kpm::ota_allowed("https://user@127.0.0.1/x"), "userinfo is rejected");
    expect(!kpm::ota_allowed("https://"), "empty host is rejected");
    expect(!kpm::ota_allowed("https://127.0.0.1/a b"), "whitespace is rejected");
    expect(kpm::ota_allowed("https://127.0.0.1/payload"), "https host is allowed");
}

fn check_policy() {
    var codes: i64[1] = [0];
    expect(!kpm::restart_wanted(kpm::POLICY_UNEXPECTED, 0, codes), "exit 0 is expected");
    expect(kpm::restart_wanted(kpm::POLICY_UNEXPECTED, 1, codes), "exit 1 restarts");
    expect(kpm::restart_wanted(kpm::POLICY_TRUE, 0, codes), "always restarts");
    expect(!kpm::restart_wanted(kpm::POLICY_FALSE, 7, codes), "never restarts");
    var wide: i64[2] = [0, 2];
    expect(!kpm::restart_wanted(kpm::POLICY_UNEXPECTED, 2, wide), "listed code is expected");
}

fn check_template() {
    var name = kpm::Str {};
    kpm::expand_name("{name}-{num}-of-{total}-{group}", "web", 2, 4, "edge", name);
    expect(kpm::str_eq(name, "web-2-of-4-edge"), "name template");
    kpm::normalize_template("%(program_name)s_%(process_num)02d_%(group_name)s", name);
    expect(kpm::str_eq(name, "{name}_{num}_{group}"), "supervisor placeholders");
}

fn check_order() {
    var cfg: u8[>..] = [];
    cfg.append("program \"web\" {\n");
    cfg.append("  command = \"/bin/echo\"\n");
    cfg.append("  priority = 10\n");
    cfg.append("  depends_on = [\"db\"]\n");
    cfg.append("}\n");
    cfg.append("program \"db\" {\n");
    cfg.append("  command = \"/bin/echo\"\n");
    cfg.append("  priority = 1\n");
    cfg.append("}\n");
    var err: u8[>..] = [];
    expect(kpm::load_config_text(cfg, err), "load stack");
    if err.len > 0 { write_stderr(err); write_stderr("\n"); }
    var seeds: i64[>..<] = [];
    kpm::collect_seeds("all", seeds);
    var order: i64[>..<] = [];
    expect(kpm::order_programs(seeds, false, order, err), "order stack");
    expect(order.len == 2 && kpm::str_eq(kpm::programs[order[0]].name, "db"), "db before web");
    expect(order.len == 2 && kpm::str_eq(kpm::programs[order[1]].name, "web"), "web after db");
    cfg.clear();
    cfg.append("program \"a\" { command = \"/bin/echo\" depends_on = [\"b\"] }\n");
    cfg.append("program \"b\" { command = \"/bin/echo\" depends_on = [\"a\"] }\n");
    expect(!kpm::load_config_text(cfg, err), "cyclic config fails");
    expect(kpm::contains_text(err, "cycle"), "cycle message");
}

fn check_kcl() {
    kpm::reset_config();
    expect(kpm::cfg_port == 10086, "default port");
    var home: u8[>..] = [];
    env("HOME", home);
    var cfg: u8[>..] = [];
    cfg.append("# comment\n");
    cfg.append("server {\n");
    cfg.append("  port = 10086\n");
    cfg.append("  token = concat(\"ab\", env(\"HOME\"))\n");
    cfg.append("}\n");
    cfg.append("program \"db\" {\n");
    cfg.append("  command = '/bin/echo'\n");
    cfg.append("  args = [\"hi\"]\n");
    cfg.append("  env { A = 1 }\n");
    cfg.append("  priority = 1\n");
    cfg.append("}\n");
    cfg.append("program \"web\" {\n");
    cfg.append("  command = \"/bin/echo\"\n");
    cfg.append("  priority = 10\n");
    cfg.append("  depends_on = [\"db\"]\n");
    cfg.append("}\n");
    cfg.append("event_hook {\n");
    cfg.append("  command = \"/bin/true\"\n");
    cfg.append("  events = [\"*\"]\n");
    cfg.append("  programs = [\"db\"]\n");
    cfg.append("}\n");
    var err: u8[>..] = [];
    expect(kpm::load_config_text(cfg, err), "load kcl");
    if err.len > 0 { write_stderr(err); write_stderr("\n"); }
    var want: u8[>..] = [];
    want.append("ab");
    want.append(home);
    expect(kpm::cfg_port == 10086, "kcl port");
    expect(kpm::cfg_token == want, "concat and env token");
    let db = kpm::find_program("db");
    expect(db >= 0, "kcl db");
    if db >= 0 {
        expect(kpm::cstr_has(kpm::str_get(kpm::programs[db].env_nul), 1, "A=1"), "kcl env");
        expect(kpm::programs[db].nargs == 1, "kcl args");
    }
    expect(kpm::hooks.len == 1, "kcl hook");
    if kpm::hooks.len == 1 {
        expect(kpm::hooks[0].events_n == 0, "star events mean all");
        expect(kpm::hooks[0].programs_n == 1, "hook program filter");
    }
    var body: u8[>..] = [];
    kpm::write_config(body);
    expect(kpm::load_config_text(body, err), "reload written kcl");
    if err.len > 0 { write_stderr(err); write_stderr("\n"); }
    expect(kpm::find_program("web") >= 0 && kpm::find_program("db") >= 0, "round trip names");
    expect(kpm::cfg_token == want, "round trip token");
    cfg.clear();
    cfg.append("program { command = \"/bin/echo\" }\n");
    expect(!kpm::load_config_text(cfg, err), "reject a program without a name");
    expect(kpm::programs.len == 0, "failed load resets programs");
}

fn check_ini() {
    kpm::reset_config();
    var ini: u8[>..] = [];
    ini.append("[program:demo]\n");
    ini.append("command=/bin/echo hi\n");
    ini.append("numprocs=2\n");
    ini.append("process_name=%(program_name)s_%(process_num)02d\n");
    ini.append("autostart=false\n");
    ini.append("startsecs=0\n");
    ini.append("environment=A=1,B=two\n");
    ini.append("\n[group:apps]\n");
    ini.append("programs=demo\n");
    var err: u8[>..] = [];
    let n = kpm::import_ini_text(ini, false, err);
    if n < 0 { write_stderr(err); write_stderr("\n"); }
    expect(n == 1, "ini imported one program");
    let pi = kpm::find_program("demo");
    expect(pi >= 0, "demo exists");
    if pi >= 0 {
        expect(kpm::programs[pi].nargs == 1, "echo has one arg");
        var arg: u8[>..] = [];
        kpm::nth_cstr(kpm::str_get(kpm::programs[pi].args_nul), 0, arg);
        expect(arg == "hi", "arg is hi");
        expect(kpm::programs[pi].numprocs == 2, "numprocs 2");
        expect(!kpm::programs[pi].autostart, "autostart off");
        expect(kpm::programs[pi].startsecs == 0, "startsecs 0");
        expect(kpm::str_eq(kpm::programs[pi].process_name, "{name}_{num}"), "process name");
        expect(kpm::str_eq(kpm::programs[pi].group, "apps"), "group apps");
        expect(kpm::cstr_has(kpm::str_get(kpm::programs[pi].env_nul), 2, "A=1"), "env A");
    }
}

fn fresh_root(out: u8[>..]&) {
    kpm::engine_reset();
    kpm::reset_config();
    out.clear();
    out.append(test_dir);
    if out.len == 0 || out[out.len - 1] != '/' { out.push('/'); }
    out.append("kpm-check-");
    out.append(str(getpid()));
    out.push('-');
    out.append(str(clock_ns()));
    kpm::mkdir_p(out);
    kpm::buf_set(kpm::root_dir, out);
}

fn add_cmd(name: u8[:], cmd: u8[:]) -> i64 {
    kpm::programs.push(kpm::blank_program());
    let pi = kpm::programs.len - 1;
    kpm::str_set(kpm::programs[pi].name, name);
    kpm::str_set(kpm::programs[pi].command, cmd);
    kpm::programs[pi].startsecs = 0;
    kpm::programs[pi].autostart = false;
    kpm::programs[pi].stopsecs = 1;
    kpm::programs[pi].backoff_ms = 50;
    return pi;
}

fn state_of(name: u8[:]) -> i64 {
    for i in kpm::workers.len {
        if !kpm::workers[i].removed && kpm::str_eq(kpm::workers[i].name, name) { return kpm::workers[i].state; }
    }
    return -1;
}

fn proc_of(name: u8[:]) -> i64 {
    for i in kpm::workers.len {
        if !kpm::workers[i].removed && kpm::str_eq(kpm::workers[i].name, name) { return kpm::workers[i].proc_id; }
    }
    return -1;
}

fn check_engine() {
    var root: u8[>..] = [];
    fresh_root(root);
    let hello = add_cmd("hello", "/bin/echo");
    kpm::str_append_cstr(kpm::programs[hello].args_nul, "hello-kpm");
    kpm::programs[hello].nargs = 1;
    let started = kpm::do_start_target("hello");
    if !started { write_stderr(kpm::last_error); write_stderr("\n"); }
    expect(started, "start echo");
    let echo_deadline = clock_ns() + 3000000000;
    while proc_of("hello") > 0 && clock_ns() < echo_deadline {
        kpm::tick();
        sleep_ms(10);
    }
    var log: u8[>..] = [];
    var err: u8[>..] = [];
    expect(kpm::collect_logs("hello", 20, log, err), "collect echo log");
    expect(kpm::contains_text(log, "hello-kpm"), "echo log text");
    expect(state_of("hello") == kpm::ST_EXITED, "echo exited");

    let db = add_cmd("db", "/bin/sleep");
    kpm::str_append_cstr(kpm::programs[db].args_nul, "30");
    kpm::programs[db].nargs = 1;
    let web = add_cmd("web", "/bin/sleep");
    kpm::str_append_cstr(kpm::programs[web].args_nul, "30");
    kpm::programs[web].nargs = 1;
    kpm::str_append_cstr(kpm::programs[web].deps_nul, "db");
    kpm::programs[web].ndeps = 1;
    let up = kpm::do_start_target("web");
    if !up { write_stderr(kpm::last_error); write_stderr("\n"); }
    expect(up, "start web with db");
    expect(state_of("db") == kpm::ST_RUNNING, "db running");
    expect(state_of("web") == kpm::ST_RUNNING, "web running");
    expect(kpm::do_stop_target("db"), "stop db and web");
    expect(state_of("db") == kpm::ST_STOPPED, "db stopped");
    expect(state_of("web") == kpm::ST_STOPPED, "web stopped");
    expect(proc_of("db") <= 0 && proc_of("web") <= 0, "sleeps are gone");

    kpm::engine_reset();
    kpm::reset_config();
    kpm::buf_set(kpm::root_dir, root);
    let held = add_cmd("db", "/bin/sleep");
    kpm::str_append_cstr(kpm::programs[held].args_nul, "30");
    kpm::programs[held].nargs = 1;
    kpm::programs[held].startsecs = 1;
    let held_web = add_cmd("web", "/bin/sleep");
    kpm::str_append_cstr(kpm::programs[held_web].args_nul, "30");
    kpm::programs[held_web].nargs = 1;
    kpm::programs[held_web].startsecs = 0;
    kpm::str_append_cstr(kpm::programs[held_web].deps_nul, "db");
    kpm::programs[held_web].ndeps = 1;
    let held_up = kpm::do_start_target("web");
    if !held_up { write_stderr(kpm::last_error); write_stderr("\n"); }
    expect(held_up, "start web after db survives startsecs");
    expect(state_of("db") == kpm::ST_RUNNING, "db running after startsecs");
    expect(state_of("web") == kpm::ST_RUNNING, "web running after db");
    expect(kpm::do_stop_target("db"), "stop held db and web");
    expect(proc_of("db") <= 0 && proc_of("web") <= 0, "held sleeps are gone");

    kpm::engine_reset();
    kpm::reset_config();
    kpm::buf_set(kpm::root_dir, root);
    let early = add_cmd("db", "/bin/sh");
    kpm::str_append_cstr(kpm::programs[early].args_nul, "-c");
    kpm::str_append_cstr(kpm::programs[early].args_nul, "sleep 0.2; exit 1");
    kpm::programs[early].nargs = 2;
    kpm::programs[early].startsecs = 1;
    let early_web = add_cmd("web", "/bin/sleep");
    kpm::str_append_cstr(kpm::programs[early_web].args_nul, "30");
    kpm::programs[early_web].nargs = 1;
    kpm::programs[early_web].startsecs = 1;
    kpm::str_append_cstr(kpm::programs[early_web].deps_nul, "db");
    kpm::programs[early_web].ndeps = 1;
    kpm::do_start_target("web");
    var race = 0;
    while race < 80 {
        kpm::tick();
        sleep_ms(20);
        race += 1;
    }
    expect(state_of("web") != kpm::ST_RUNNING && state_of("web") != kpm::ST_HEALTHY, "web not running before db stayed up");
    expect(state_of("web") != kpm::ST_STARTING, "web not starting before db stayed up");
    expect(proc_of("web") <= 0, "web was not spawned");
    expect(state_of("db") != kpm::ST_RUNNING && state_of("db") != kpm::ST_HEALTHY, "db never stayed up");
    kpm::engine_reset();

    kpm::reset_config();
    kpm::buf_set(kpm::root_dir, root);
    kpm::cfg_flap_threshold = 3;
    kpm::cfg_flap_window = 60;
    let flap = add_cmd("flap", "/bin/sh");
    kpm::str_append_cstr(kpm::programs[flap].args_nul, "-c");
    kpm::str_append_cstr(kpm::programs[flap].args_nul, "exit 1");
    kpm::programs[flap].nargs = 2;
    kpm::programs[flap].backoff_ms = 50;
    let began = kpm::do_start_target("flap");
    if !began { write_stderr(kpm::last_error); write_stderr("\n"); }
    expect(began, "start flap");
    var spins = 0;
    while spins < 200 && state_of("flap") != kpm::ST_FATAL {
        kpm::tick();
        sleep_ms(20);
        spins += 1;
    }
    expect(state_of("flap") == kpm::ST_FATAL, "flap reached FATAL");
    expect(proc_of("flap") <= 0, "flap left no child");
    kpm::engine_reset();
}

fn check_action_deadline() {
    kpm::engine_reset();
    kpm::reset_config();
    let pi = add_cmd("precheck", "/bin/echo");
    kpm::ensure_workers(pi);
    // A planned launch has been issued and is waiting for a pre-start result.
    kpm::workers[0].pre_task = 1;
    var action = kpm::ProcessAction { issued: true, scan: 1, step_deadline: 100 };
    var starting: i64[1] = [pi];
    var err: u8[>..] = [];
    expect(kpm::advance_action_at(action, [], starting, 99, err) == 0, "launch pending before its deadline");
    expect(kpm::advance_action_at(action, [], starting, 100, err) == -1 &&
           kpm::contains_text(err, "did not finish"), "launch timeout at its deadline");
    kpm::engine_reset();
}

fn drain_id(id: i64, out: u8[>..]&, err: u8[>..]&) {
    loop {
        let n = proc_read_out(id, out, 8192);
        if n <= 0 { break; }
    }
    loop {
        let n = proc_read_err(id, err, 8192);
        if n <= 0 { break; }
    }
}

fn spawn_wait(argv: u8[:], out: u8[>..]&, err: u8[>..]&, ms: i64) -> i32 {
    let id = proc_spawn_ex(argv, "", "", true, "", true, true);
    if id <= 0 { return -1; }
    let start = clock_ns();
    loop {
        let mask = proc_poll(id, 30);
        drain_id(id, out, err);
        if (mask & 4) != 0 { break; }
        if clock_ns() - start >= ms * 1000000 {
            proc_kill(id, 15);
            sleep_ms(40);
            proc_kill(id, 9);
            break;
        }
    }
    drain_id(id, out, err);
    let st = proc_wait(id);
    proc_close(id);
    return st;
}

fn stop_daemon() {
    if daemon_id <= 0 {
        daemon_id = -1;
        return;
    }
    proc_kill(daemon_id, 15);
    let start = clock_ns();
    var dead = false;
    while clock_ns() - start < 8000000000 {
        let mask = proc_poll(daemon_id, 30);
        drain_id(daemon_id, daemon_out, daemon_err);
        if (mask & 4) != 0 { dead = true; break; }
    }
    if !dead {
        proc_kill(daemon_id, 9);
        sleep_ms(50);
    }
    drain_id(daemon_id, daemon_out, daemon_err);
    proc_wait(daemon_id);
    proc_close(daemon_id);
    daemon_id = -1;
}

fn arg_add(argv: u8[>..]&, s: u8[:]) { kpm::append_cstr(argv, s); }

fn find_compiler(out: u8[>..]&) -> bool {
    out.clear();
    if env("KPM_K", out) && file_exists(out) { return true; }
    out.clear();
    let all = args();
    if all.len == 0 { return false; }
    var src: u8[>..] = [];
    src.append(all[0]);
    var dir: u8[>..] = [];
    kpm::parent_dir(src, dir);
    var repo: u8[>..] = [];
    kpm::parent_dir(dir, repo);
    var cand: u8[>..] = [];
    kpm::path_join(cand, repo, "build-release/k");
    if file_exists(cand) { kpm::buf_set(out, cand); return true; }
    kpm::path_join(cand, repo, "build/k");
    if file_exists(cand) { kpm::buf_set(out, cand); return true; }
    return false;
}

fn kpm_source(out: u8[>..]&) -> bool {
    let all = args();
    if all.len == 0 { return false; }
    var src: u8[>..] = [];
    src.append(all[0]);
    var dir: u8[>..] = [];
    kpm::parent_dir(src, dir);
    kpm::path_join(out, dir, "kpm.k");
    return file_exists(out);
}

fn find_text(hay: u8[:], needle: u8[:]) -> i64 {
    if needle.len == 0 || hay.len < needle.len { return -1; }
    var i = 0;
    let last = hay.len - needle.len;
    while i <= last {
        if hay[i..i + needle.len] == needle { return i; }
        i += 1;
    }
    return -1;
}

fn count_text(hay: u8[:], needle: u8[:]) -> i64 {
    if needle.len == 0 || hay.len < needle.len { return 0; }
    var n = 0;
    var i = 0;
    let last = hay.len - needle.len;
    while i <= last {
        if hay[i..i + needle.len] == needle {
            n += 1;
            i += needle.len;
        } else { i += 1; }
    }
    return n;
}

fn same_bytes(a: u8[:], b: u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len { if a[i] != b[i] { return false; } }
    return true;
}

fn swap_text(src: u8[:], old: u8[:], replacement: u8[:], out: u8[>..]&) -> bool {
    let at = find_text(src, old);
    if at < 0 { return false; }
    out.clear();
    out.append(src[..at]);
    out.append(replacement);
    out.append(src[at + old.len..]);
    return true;
}

fn must(ok: bool, msg: u8[:]) -> bool {
    if ok { expect(true, msg); return true; }
    if cli_out.len > 0 {
        write_stderr(cli_out);
        if cli_out[cli_out.len - 1] != '\n' { write_stderr("\n"); }
    }
    if cli_err.len > 0 {
        write_stderr(cli_err);
        if cli_err[cli_err.len - 1] != '\n' { write_stderr("\n"); }
    }
    if daemon_err.len > 0 { write_stderr(daemon_err); }
    flush_stderr();
    expect(false, msg);
    return false;
}

fn cli_argv(argv: u8[>..]&, token: u8[:], as_json: bool) {
    argv.clear();
    arg_add(argv, kpm_bin);
    arg_add(argv, "--root");
    arg_add(argv, e2e_root);
    if token.len > 0 {
        arg_add(argv, "--token");
        arg_add(argv, token);
    }
    if as_json { arg_add(argv, "--json"); }
}

fn add_lines(argv: u8[>..]&, lines: u8[:]) {
    var i = 0;
    while i < lines.len {
        let start = i;
        while i < lines.len && lines[i] != '\n' { i += 1; }
        if i > start { arg_add(argv, lines[start..i]); }
        if i < lines.len { i += 1; }
    }
}

fn cli_finish(argv: u8[>..]&, ms: i64) -> i32 {
    kpm::finish_argv(argv);
    cli_out.clear();
    cli_err.clear();
    return spawn_wait(argv, cli_out, cli_err, ms);
}

fn run_lines(token: u8[:], as_json: bool, lines: u8[:], ms: i64) -> i32 {
    var argv: u8[>..] = [];
    cli_argv(argv, token, as_json);
    add_lines(argv, lines);
    return cli_finish(argv, ms);
}

fn concurrent_cli(first: u8[:], second: u8[:]) -> bool {
    var argv: u8[>..] = [];
    cli_argv(argv, "", true);
    add_lines(argv, first);
    kpm::finish_argv(argv);
    let id = proc_spawn_ex(argv, "", "", true, "", true, true);
    if id <= 0 { return false; }
    let next = run_lines("", true, second, 12000);
    let deadline = clock_ns() + 5000000000;
    while (proc_poll(id, 20) & 4) == 0 && clock_ns() < deadline {}
    if (proc_poll(id, 0) & 4) == 0 { proc_kill(id, 9); }
    let previous = proc_wait(id);
    proc_close(id);
    return previous == 0 && next == 0;
}

fn kill_https() {
    if https_id <= 0 {
        https_id = -1;
        return;
    }
    proc_kill(https_id, 15);
    sleep_ms(40);
    proc_kill(https_id, 9);
    proc_wait(https_id);
    proc_close(https_id);
    https_id = -1;
}

fn ps_field(pid: i64, field: u8[:], out: i64&) -> bool {
    out = 0;
    if pid <= 1 { return false; }
    var argv: u8[>..] = [];
    arg_add(argv, "/bin/ps");
    arg_add(argv, "-p");
    arg_add(argv, str(pid));
    arg_add(argv, "-o");
    arg_add(argv, field);
    kpm::finish_argv(argv);
    var text: u8[>..] = [];
    var err: u8[>..] = [];
    if spawn_wait(argv, text, err, 5000) != 0 { return false; }
    let n, ok = kpm::parse_i64(trim(text));
    if !ok || n <= 0 { return false; }
    out = n;
    return true;
}

fn signal_pid(pid: i64, sig: i64) {
    var argv: u8[>..] = [];
    arg_add(argv, "/bin/kill");
    arg_add(argv, str("-", sig));
    arg_add(argv, str(pid));
    kpm::finish_argv(argv);
    var text: u8[>..] = [];
    var err: u8[>..] = [];
    spawn_wait(argv, text, err, 5000);
}

fn reap_detached() {
    let pid = read_os_pid();
    if pid <= 1 || pid == getpid() { return; }
    var alive: i64 = 0;
    if !ps_field(pid, "pid=", alive) { return; }
    signal_pid(pid, 15);
    let start = clock_ns();
    while clock_ns() - start < 2000000000 {
        var still: i64 = 0;
        if !ps_field(pid, "pid=", still) { return; }
        sleep_ms(30);
    }
    signal_pid(pid, 9);
}

fn new_root() {
    kill_https();
    stop_daemon();
    reap_detached();
    daemon_env.clear();
    daemon_os_pid = 0;
    daemon_out.clear();
    daemon_err.clear();
    cli_out.clear();
    cli_err.clear();
    e2e_token.clear();
    e2e_seq += 1;
    kpm::engine_reset();
    kpm::reset_config();
    e2e_root.clear();
    e2e_root.append(test_dir);
    if e2e_root.len == 0 || e2e_root[e2e_root.len - 1] != '/' { e2e_root.push('/'); }
    e2e_root.append("kpm-e2e-");
    e2e_root.append(str(getpid()));
    e2e_root.push('-');
    e2e_root.append(str(e2e_seq));
    kpm::mkdir_p(e2e_root);
    kpm::buf_set(kpm::root_dir, e2e_root);
}

fn write_kcl(body: u8[:]) -> bool {
    var path: u8[>..] = [];
    kpm::path_join(path, e2e_root, "kpm.kcl");
    return write_file(path, body);
}

fn read_kcl(out: u8[>..]&) -> bool {
    out.clear();
    var path: u8[>..] = [];
    kpm::path_join(path, e2e_root, "kpm.kcl");
    return read_file(path, out);
}

fn root_join(name: u8[:], out: u8[>..]&) { kpm::path_join(out, e2e_root, name); }

fn write_server(port: i64, token: u8[:], flap: i64) -> bool {
    var body: u8[>..] = [];
    body.append("server {\n    host = \"127.0.0.1\"\n    port = ");
    body.append(str(port));
    body.append("\n    token = \"");
    body.append(token);
    body.append("\"\n");
    if flap > 0 {
        body.append("    flapping_window = 60\n    flapping_threshold = ");
        body.append(str(flap));
        body.append("\n");
    }
    body.append("}\n");
    return write_kcl(body);
}

fn read_os_pid() -> i64 {
    var path: u8[>..] = [];
    kpm::path_join(path, e2e_root, "run/kpm.pid");
    var body: u8[>..] = [];
    if !read_file(path, body) { return 0; }
    let p, ok = kpm::parse_i64(trim(body));
    if !ok || p <= 0 { return 0; }
    return p;
}

fn sleep_pump(ms: i64) {
    let start = clock_ns();
    while clock_ns() - start < ms * 1000000 {
        if daemon_id > 0 {
            let mask = proc_poll(daemon_id, 30);
            drain_id(daemon_id, daemon_out, daemon_err);
            if (mask & 4) != 0 { return; }
        } else { sleep_ms(30); }
    }
}

fn start_daemon() -> bool {
    daemon_out.clear();
    daemon_err.clear();
    daemon_os_pid = 0;
    var argv: u8[>..] = [];
    arg_add(argv, kpm_bin);
    arg_add(argv, "--root");
    arg_add(argv, e2e_root);
    arg_add(argv, "daemon");
    kpm::finish_argv(argv);
    daemon_id = proc_spawn_ex(argv, "", daemon_env, true, "", true, true);
    if daemon_id <= 0 { expect(false, "spawn daemon"); return false; }
    let began = clock_ns();
    var port: i64 = 0;
    var dead = false;
    while clock_ns() - began < 30000000000 {
        let mask = proc_poll(daemon_id, 30);
        drain_id(daemon_id, daemon_out, daemon_err);
        if (mask & 4) != 0 { dead = true; break; }
        var path: u8[>..] = [];
        kpm::path_join(path, e2e_root, "run/port");
        var body: u8[>..] = [];
        if read_file(path, body) {
            let p, ok = kpm::parse_i64(trim(body));
            if ok && p > 0 { port = p; break; }
        }
    }
    if dead || port <= 0 {
        write_stderr(daemon_out);
        write_stderr(daemon_err);
        expect(false, "daemon published a port");
        stop_daemon();
        return false;
    }
    daemon_os_pid = read_os_pid();
    if daemon_os_pid <= 0 {
        expect(false, "daemon wrote a pid");
        stop_daemon();
        return false;
    }
    return true;
}

fn shutdown_daemon() -> bool {
    if daemon_id <= 0 { return true; }
    var argv: u8[>..] = [];
    cli_argv(argv, e2e_token, false);
    arg_add(argv, "shutdown");
    let st = cli_finish(argv, 15000);
    if st != 0 {
        must(false, "shutdown");
        stop_daemon();
        return false;
    }
    let start = clock_ns();
    var gone = false;
    while clock_ns() - start < 5000000000 {
        let mask = proc_poll(daemon_id, 30);
        drain_id(daemon_id, daemon_out, daemon_err);
        if (mask & 4) != 0 { gone = true; break; }
    }
    if !gone {
        stop_daemon();
        expect(false, "daemon exited after shutdown");
        return false;
    }
    drain_id(daemon_id, daemon_out, daemon_err);
    proc_wait(daemon_id);
    proc_close(daemon_id);
    daemon_id = -1;
    return true;
}

fn ps_children(ppid: i64, needle: u8[:], count: i64&, first: i64&) -> bool {
    count = 0;
    first = 0;
    var argv: u8[>..] = [];
    arg_add(argv, "/bin/ps");
    arg_add(argv, "-axww");
    arg_add(argv, "-o");
    arg_add(argv, "pid=,ppid=,command=");
    kpm::finish_argv(argv);
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    if spawn_wait(argv, out, err, 5000) != 0 { return false; }
    var i = 0;
    while i < out.len {
        let start = i;
        while i < out.len && out[i] != '\n' { i += 1; }
        let line = trim(out[start..i]);
        if i < out.len { i += 1; }
        if line.len == 0 { continue; }
        var j = 0;
        while j < line.len && line[j] != ' ' { j += 1; }
        if j == 0 || j >= line.len { continue; }
        let pid, ok1 = kpm::parse_i64(line[..j]);
        if !ok1 { continue; }
        while j < line.len && line[j] == ' ' { j += 1; }
        let s1 = j;
        while j < line.len && line[j] != ' ' { j += 1; }
        if j == s1 { continue; }
        let parent, ok2 = kpm::parse_i64(line[s1..j]);
        if !ok2 || parent != ppid { continue; }
        if kpm::contains_text(line, "kpm-unix ") { continue; }
        if needle.len > 0 && !kpm::contains_text(line, needle) { continue; }
        count += 1;
        if first == 0 { first = pid; }
    }
    return true;
}

fn wait_info(name: u8[:], needle: u8[:], ms: i64) -> bool {
    let start = clock_ns();
    while clock_ns() - start < ms * 1000000 {
        if daemon_id > 0 {
            let mask = proc_poll(daemon_id, 0);
            drain_id(daemon_id, daemon_out, daemon_err);
            if (mask & 4) != 0 { return false; }
        }
        var argv: u8[>..] = [];
        cli_argv(argv, e2e_token, true);
        arg_add(argv, "info");
        if name.len > 0 { arg_add(argv, name); }
        if cli_finish(argv, 10000) == 0 && kpm::contains_text(cli_out, needle) { return true; }
        sleep_ms(150);
    }
    return false;
}

fn wait_file(path: u8[:], needle: u8[:], ms: i64) -> bool {
    let start = clock_ns();
    while clock_ns() - start < ms * 1000000 {
        if daemon_id > 0 {
            let mask = proc_poll(daemon_id, 0);
            drain_id(daemon_id, daemon_out, daemon_err);
            if (mask & 4) != 0 { return false; }
        }
        var body: u8[>..] = [];
        if read_file(path, body) && kpm::contains_text(body, needle) { return true; }
        sleep_ms(150);
    }
    return false;
}

fn supervisor_ini(out: u8[>..]&) -> bool {
    var src: u8[>..] = [];
    if !kpm_source(src) { return false; }
    var dir: u8[>..] = [];
    kpm::parent_dir(src, dir);
    kpm::path_join(out, dir, "examples/supervisor.ini");
    return file_exists(out);
}

fn build_kpm() -> bool {
    kpm::path_join(kpm_bin, test_dir, "kpm");
    var from: u8[>..] = [];
    if env("KPM_BIN", from) && file_exists(from) {
        var body: u8[>..] = [];
        if !read_file(from, body) || !write_file(kpm_bin, body) || !chmod(kpm_bin, 448) {
            expect(false, "copy prebuilt kpm into the test directory");
            return false;
        }
        return compile_helpers();
    }
    var kbin: u8[>..] = [];
    if !find_compiler(kbin) { expect(false, "find k compiler"); return false; }
    var src: u8[>..] = [];
    if !kpm_source(src) { expect(false, "find kpm.k"); return false; }
    var argv: u8[>..] = [];
    arg_add(argv, kbin);
    arg_add(argv, "build");
    arg_add(argv, "--offline");
    arg_add(argv, "-O1");
    arg_add(argv, "-o");
    arg_add(argv, kpm_bin);
    arg_add(argv, src);
    kpm::finish_argv(argv);
    var bout: u8[>..] = [];
    var berr: u8[>..] = [];
    let bst = spawn_wait(argv, bout, berr, 180000);
    if bst != 0 || !file_exists(kpm_bin) {
        write_stderr(bout);
        write_stderr(berr);
        expect(false, "build kpm");
        return false;
    }
    return compile_helpers();
}

fn compile_one(dir: u8[:], src_name: u8[:], out_name: u8[:]) -> bool {
    var cfile: u8[>..] = [];
    kpm::path_join(cfile, dir, src_name);
    var bindir: u8[>..] = [];
    kpm::parent_dir(kpm_bin, bindir);
    var outp: u8[>..] = [];
    kpm::path_join(outp, bindir, out_name);
    var argv: u8[>..] = [];
    arg_add(argv, "/usr/bin/cc");
    arg_add(argv, "-O2");
    arg_add(argv, "-o");
    arg_add(argv, outp);
    arg_add(argv, cfile);
    kpm::finish_argv(argv);
    var bout: u8[>..] = [];
    var berr: u8[>..] = [];
    let st = spawn_wait(argv, bout, berr, 60000);
    if st != 0 || !file_exists(outp) {
        write_stderr(bout);
        write_stderr(berr);
        expect(false, str("compile ", out_name));
        return false;
    }
    return true;
}

fn compile_helpers() -> bool {
    var src: u8[>..] = [];
    if !kpm_source(src) { expect(false, "find kpm sources"); return false; }
    var dir: u8[>..] = [];
    kpm::parent_dir(src, dir);
    if !compile_one(dir, "runas.c", "kpm-runas") { return false; }
    if !compile_one(dir, "detach.c", "kpm-detach") { return false; }
    return true;
}

fn scene_port() {
    new_root();
    let st = run_lines("", false, "doctor", 10000);
    let listen_ok = kpm::contains_text(cli_out, "listen: 127.0.0.1:10086");
    let token_ok = kpm::contains_text(cli_out, "token: empty");
    let down_ok = kpm::contains_text(cli_out, "daemon: not running");
    let zero_ok = kpm::contains_text(cli_out, "programs: 0");
    if !must(st == 0, "doctor on an empty root") { return; }
    if !must(listen_ok, "doctor listen is 127.0.0.1:10086") { return; }
    if !must(token_ok, "doctor token is empty") { return; }
    if !must(down_ok, "doctor daemon is not running") { return; }
    if !must(zero_ok, "doctor programs is 0") { return; }
    var body: u8[>..] = [];
    if !must(read_kcl(body), "read the doctor config") { return; }
    if !must(kpm::contains_text(body, "port = 10086"), "file stores port 10086") { return; }
    var err: u8[>..] = [];
    if !must(kpm::load_config_text(body, err), "reread kpm.kcl") { return; }
    if !must(kpm::cfg_port == 10086, "reread port is 10086") { return; }
    if !start_daemon() { return; }
    let status = run_lines("", true, "status", 10000);
    let port_ok = kpm::contains_text(cli_out, "\"port\":10086");
    let ver_ok = kpm::contains_text(cli_out, "0.1.0");
    let ok_ok = kpm::contains_text(cli_out, "\"ok\":true");
    if !must(status == 0 && ok_ok, "status ok on port 10086") { return; }
    if !must(port_ok, "status port is 10086") { return; }
    if !must(ver_ok, "status version is 0.1.0") { return; }
    let second = run_lines("", false, "daemon", 10000);
    let already = kpm::contains_text(cli_err, "already running") || kpm::contains_text(cli_out, "already running");
    if !must(second != 0, "second daemon fails") { return; }
    if !must(already, "second daemon reports already running") { return; }
    if !shutdown_daemon() { return; }
    if !start_daemon() { return; }
    let again = run_lines("", true, "status", 10000);
    if !must(again == 0 && kpm::contains_text(cli_out, "\"port\":10086"), "daemon can start after the first exits") { return; }
    shutdown_daemon();
}

fn scene_offline() {
    new_root();
    if !must(write_server(0, "", 0), "write offline server block") { return; }
    let added = run_lines("", false, "add\n--name\ndb\n--startsecs\n0\n--priority\n1\n--\n/bin/sleep\n30", 10000);
    let added_text = kpm::contains_text(cli_out, "added db");
    if !must(added == 0 && added_text, "offline add db") { return; }
    var body: u8[>..] = [];
    if !must(read_kcl(body), "read config after add db") { return; }
    if !must(kpm::contains_text(body, "program \"db\""), "file contains program db") { return; }
    let web = run_lines("", false, "add\n--name\nweb\n--depends\ndb\n--priority\n20\n--group\nedge\n--\n/bin/sleep\n30", 10000);
    if !must(web == 0 && kpm::contains_text(cli_out, "added web"), "offline add web") { return; }
    if !must(read_kcl(body), "read config after add web") { return; }
    if !must(kpm::contains_text(body, "program \"web\""), "file contains program web") { return; }
    if !must(kpm::contains_text(body, "depends_on = [\"db\"]"), "file contains the dependency") { return; }
    if !must(kpm::contains_text(body, "group = \"edge\""), "file contains the group") { return; }
    if !must(kpm::contains_text(body, "priority = 20"), "file contains priority 20") { return; }
    if !must(kpm::contains_text(body, "priority = 1\n"), "file contains priority 1") { return; }
    let checked = run_lines("", false, "check", 10000);
    let db_at = find_text(cli_out, "db");
    let web_at = find_text(cli_out, "web");
    if !must(checked == 0 && db_at >= 0 && web_at > db_at, "check prints db before web") { return; }
    let updated = run_lines("", false, "update\ndb\n--startsecs\n0", 10000);
    if !must(updated == 0 && kpm::contains_text(cli_out, "saved; restart to apply"), "offline update") { return; }
    if !must(read_kcl(body), "read config after update") { return; }
    if !must(kpm::contains_text(body, "startsecs = 0\n"), "file startsecs is 0") { return; }
    let removed = run_lines("", false, "remove\nweb", 10000);
    if !must(removed == 0 && kpm::contains_text(cli_out, "removed web"), "offline remove web") { return; }
    if !must(read_kcl(body), "read config after remove") { return; }
    if !must(!kpm::contains_text(body, "program \"web\""), "file no longer contains web") { return; }
    if !must(kpm::contains_text(body, "program \"db\""), "file still contains db") { return; }
    var bad: u8[>..] = [];
    bad.append("{{{ not-kcl\n");
    if !must(write_kcl(bad), "write a broken config") { return; }
    let doctor = run_lines("", false, "doctor", 10000);
    let doctor_out = kpm::contains_text(cli_out, "config: ok") || kpm::contains_text(cli_out, "programs: 0");
    if !must(doctor != 0, "doctor rejects broken kcl") { return; }
    if !must(!doctor_out, "doctor does not treat broken kcl as an empty config") { return; }
    if !must(read_kcl(body), "broken file is still readable") { return; }
    if !must(kpm::contains_text(body, "not-kcl"), "broken file was not replaced") { return; }
    var err: u8[>..] = [];
    if !must(!kpm::load_config_text(body, err), "broken kcl does not load") { return; }
}

fn scene_token() {
    new_root();
    e2e_token.append("secret");
    if !must(write_server(0, "secret", 0), "write token config") { return; }
    if !start_daemon() { return; }
    let missing = run_lines("", true, "list", 10000);
    let missing_text = kpm::contains_text(cli_out, "unauthorized") || kpm::contains_text(cli_err, "unauthorized");
    if !must(missing != 0 && missing_text, "missing token is unauthorized") { return; }
    let wrong = run_lines("nope", true, "list", 10000);
    let wrong_text = kpm::contains_text(cli_out, "unauthorized") || kpm::contains_text(cli_err, "unauthorized");
    if !must(wrong != 0 && wrong_text, "wrong token is unauthorized") { return; }
    let status = run_lines(e2e_token, true, "status", 10000);
    if !must(status == 0 && kpm::contains_text(cli_out, "\"ok\":true") && kpm::contains_text(cli_out, "0.1.0"), "status with the token") { return; }
    let doctor = run_lines("", false, "doctor", 10000);
    let running = kpm::contains_text(cli_out, "daemon: running");
    let set = kpm::contains_text(cli_out, "token: set");
    if !must(doctor == 0 && running && set, "doctor sees the daemon and the token") { return; }
    let listed = run_lines(e2e_token, false, "list", 10000);
    let denied = kpm::contains_text(cli_out, "unauthorized") || kpm::contains_text(cli_err, "unauthorized");
    if !must(listed == 0 && !denied, "empty list succeeds") { return; }
    let port = control_port();
    var page: u8[>..] = [];
    if !must(http_get(port, page) && kpm::contains_text(page, "401 Unauthorized"), "dashboard requires authorization") { return; }
    if !must(http_get(port, page, e2e_token) && kpm::contains_text(page, "200 OK"), "dashboard accepts the bearer token") { return; }
    shutdown_daemon();
}

fn scene_echo() {
    new_root();
    var user: u8[>..] = [];
    if !must(host_user(user), "read the current user") { return; }
    if !must(write_server(0, "", 0), "write echo server block") { return; }
    if !start_daemon() { return; }
    var add: u8[>..] = [];
    add.append("add\n--name\nhello\n--startsecs\n0\n--no-autostart\n--user\n");
    add.append(user);
    add.append("\n--\n/bin/echo\nhello-kpm");
    let added = run_lines("", false, add, 10000);
    if !must(added == 0, "add hello") { return; }
    var body: u8[>..] = [];
    if !must(read_kcl(body), "read hello config") { return; }
    if !must(kpm::contains_text(body, "program \"hello\""), "file contains hello") { return; }
    if !must(kpm::contains_text(body, "autostart = false"), "hello autostart is false") { return; }
    var recorded: u8[>..] = [];
    recorded.append("user = \"");
    recorded.append(user);
    recorded.append("\"");
    if !must(kpm::contains_text(body, recorded), "file records user") { return; }
    let started = run_lines("", false, "start\nhello", 10000);
    if !must(started == 0, "start hello") { return; }
    if !must(wait_info("hello", "\"state\":\"EXITED\"", 5000), "hello exited") { return; }
    var shown: u8[>..] = [];
    shown.append("\"user\":\"");
    shown.append(user);
    shown.append("\"");
    if !must(kpm::contains_text(cli_out, shown), "info reads user back") { return; }
    let logs = run_lines("", false, "logs\nhello", 10000);
    if !must(logs == 0 && kpm::contains_text(cli_out, "hello-kpm"), "logs contain hello-kpm") { return; }
    let logs_json = run_lines("", true, "logs\nhello", 10000);
    if !must(logs_json == 0 && kpm::contains_text(cli_out, "hello-kpm"), "json logs contain hello-kpm") { return; }
    var log_path: u8[>..] = [];
    root_join("logs/hello.log", log_path);
    var log_body: u8[>..] = [];
    if !must(read_file(log_path, log_body) && kpm::contains_text(log_body, "hello-kpm"), "log file contains hello-kpm") { return; }
    let stopped = run_lines("", false, "stop\nhello", 10000);
    if !must(stopped == 0, "stop hello") { return; }
    var n: i64 = 0;
    var first: i64 = 0;
    if !must(ps_children(daemon_os_pid, "/bin/echo", n, first) && n == 0, "hello left no child") { return; }
    let listed = run_lines("", true, "list", 10000);
    if !must(listed == 0 && kpm::contains_text(cli_out, "hello"), "list still shows hello") { return; }
    shutdown_daemon();
}

fn scene_deps() {
    new_root();
    if !must(write_server(0, "", 0), "write deps server block") { return; }
    let db = run_lines("", false, "add\n--name\ndb\n--startsecs\n1\n--priority\n1\n--group\nedge\n--stopsecs\n1\n--no-autostart\n--\n/bin/sleep\n30", 10000);
    if !must(db == 0, "add db") { return; }
    let web = run_lines("", false, "add\n--name\nweb\n--depends\ndb\n--startsecs\n0\n--group\nedge\n--stopsecs\n1\n--no-autostart\n--\n/bin/sleep\n30", 10000);
    if !must(web == 0, "add web") { return; }
    let worker = run_lines("", false, "add\n--name\nworker\n--numprocs\n2\n--process-name\n{name}-{num}\n--no-autostart\n--stopsecs\n1\n--\n/bin/sleep\n30", 10000);
    if !must(worker == 0, "add worker") { return; }
    if !start_daemon() { return; }
    let started = run_lines("", false, "start\nweb", 20000);
    if !must(started == 0, "start web") { return; }
    if !must(wait_info("db", "\"state\":\"RUNNING\"", 3000), "db is RUNNING after startsecs") { return; }
    if !must(wait_info("web", "\"state\":\"RUNNING\"", 3000), "web is RUNNING") { return; }
    let stopped = run_lines("", false, "stop\n@edge", 15000);
    if !must(stopped == 0, "stop the edge group") { return; }
    if !must(wait_info("db", "\"state\":\"STOPPED\"", 3000), "db is STOPPED") { return; }
    if !must(wait_info("web", "\"state\":\"STOPPED\"", 3000), "web is STOPPED") { return; }
    var n: i64 = 0;
    var first: i64 = 0;
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && n == 0, "group stop left no sleep") { return; }
    let workers = run_lines("", false, "start\nworker", 10000);
    if !must(workers == 0, "start worker") { return; }
    if !must(wait_info("worker", "worker-0", 3000), "info shows worker-0") { return; }
    if !must(kpm::contains_text(cli_out, "worker-1"), "info shows worker-1") { return; }
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && n == 2, "worker has two sleeps") { return; }
    let stop_workers = run_lines("", false, "stop\nworker", 10000);
    if !must(stop_workers == 0, "stop worker") { return; }
    if !must(wait_info("worker", "\"state\":\"STOPPED\"", 3000), "workers are STOPPED") { return; }
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && n == 0, "worker stop left no sleep") { return; }
    shutdown_daemon();
}

fn scene_deps_fail() {
    new_root();
    if !must(write_server(0, "", 0), "write failing-dep server block") { return; }
    let db = run_lines("", false, "add\n--name\ndb\n--startsecs\n1\n--stopsecs\n1\n--no-autostart\n--\n/bin/sh\n-c\nsleep 0.2; exit 1", 10000);
    if !must(db == 0, "add failing db") { return; }
    let web = run_lines("", false, "add\n--name\nweb\n--depends\ndb\n--startsecs\n0\n--stopsecs\n1\n--no-autostart\n--\n/bin/sleep\n30", 10000);
    if !must(web == 0, "add web that depends on db") { return; }
    if !start_daemon() { return; }
    run_lines("", false, "start\nweb", 20000);
    sleep_pump(1200);
    let web_info = run_lines("", true, "info\nweb", 10000);
    let web_up = kpm::contains_text(cli_out, "\"state\":\"RUNNING\"") || kpm::contains_text(cli_out, "\"state\":\"STARTING\"") || kpm::contains_text(cli_out, "\"state\":\"HEALTHY\"");
    if !must(web_info == 0 && kpm::contains_text(cli_out, "\"ok\":true") && !web_up, "web was not started") { return; }
    let db_info = run_lines("", true, "info\ndb", 10000);
    if !must(db_info == 0 && !kpm::contains_text(cli_out, "\"state\":\"RUNNING\""), "db is not RUNNING") { return; }
    var n: i64 = 0;
    var first: i64 = 0;
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && n == 0, "failed dependency left no sleep") { return; }
    shutdown_daemon();
}

fn scene_restart() {
    new_root();
    if !must(write_server(0, "", 0), "write restart server block") { return; }
    let added = run_lines("", false, "add\n--name\njob\n--startsecs\n5\n--stopsecs\n1\n--no-autostart\n--\n/bin/sleep\n30", 10000);
    if !must(added == 0, "add job") { return; }
    if !start_daemon() { return; }
    let started = run_lines("", false, "start\njob", 15000);
    if !must(started == 0, "start job") { return; }
    if !must(wait_info("job", "\"state\":\"RUNNING\"", 8000), "job is RUNNING") { return; }
    var n: i64 = 0;
    var first: i64 = 0;
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && first > 0, "job has a sleep") { return; }
    let old_pid = first;
    let restarted = run_lines("", false, "restart\njob", 15000);
    if !must(restarted == 0, "restart job") { return; }
    if !must(wait_info("job", "\"state\":\"RUNNING\"", 8000), "job is RUNNING after restart") { return; }
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && first > 0 && first != old_pid, "restart left a sleep") { return; }
    let live = first;
    let updated = run_lines("", false, "update\njob\n--startsecs\n0", 10000);
    if !must(updated == 0 && kpm::contains_text(cli_out, "saved; restart to apply"), "update while the daemon is up") { return; }
    var body: u8[>..] = [];
    if !must(read_kcl(body) && kpm::contains_text(body, "startsecs = 0\n"), "file has the new startsecs") { return; }
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && first == live, "live child kept the old process") { return; }
    let info = run_lines("", true, "info\njob", 10000);
    if !must(info == 0 && kpm::contains_text(cli_out, "\"state\":\"RUNNING\""), "child still RUNNING after update") { return; }
    let again = run_lines("", false, "restart\njob", 15000);
    if !must(again == 0, "restart applies the update") { return; }
    let applied = run_lines("", true, "info\njob", 10000);
    if !must(applied == 0 && kpm::contains_text(cli_out, "\"state\":\"RUNNING\"") && !kpm::contains_text(cli_out, "\"state\":\"STARTING\""), "new startsecs is RUNNING immediately") { return; }
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && first > 0 && first != live, "restart replaced the child") { return; }
    let removed = run_lines("", false, "remove\njob", 10000);
    if !must(removed == 0, "remove job") { return; }
    if !must(read_kcl(body) && !kpm::contains_text(body, "program \"job\""), "file no longer contains job") { return; }
    let gone = run_lines("", true, "info\njob", 10000);
    if !must(gone != 0, "info of a removed program fails") { return; }
    let missing = run_lines("", false, "start\nmissing", 10000);
    if !must(missing != 0, "start of an unknown name fails") { return; }
    shutdown_daemon();
}

fn scene_flap() {
    new_root();
    if !must(write_server(0, "", 3), "write flap config") { return; }
    let added = run_lines("", false, "add\n--name\nboom\n--autorestart\nunexpected\n--exitcodes\n0\n--startsecs\n0\n--backoff-ms\n50\n--no-autostart\n--\n/bin/sh\n-c\nexit 1", 10000);
    if !must(added == 0, "add flap program") { return; }
    if !start_daemon() { return; }
    let started = run_lines("", false, "start\nboom", 10000);
    if !must(started == 0, "start flap program") { return; }
    if !must(wait_info("boom", "\"state\":\"FATAL\"", 10000), "flap reaches FATAL") { return; }
    sleep_pump(200);
    var n: i64 = 0;
    var first: i64 = 0;
    if !must(ps_children(daemon_os_pid, "", n, first) && n == 0, "flap left no child") { return; }
    shutdown_daemon();
}

fn scene_hold() {
    new_root();
    if !must(write_server(0, "", 3), "write hold config") { return; }
    let added = run_lines("", false, "add\n--name\nboom\n--autorestart\nfalse\n--exitcodes\n0\n--startsecs\n0\n--backoff-ms\n50\n--no-autostart\n--\n/bin/sh\n-c\nexit 1", 10000);
    if !must(added == 0, "add program that does not restart") { return; }
    if !start_daemon() { return; }
    let started = run_lines("", false, "start\nboom", 10000);
    if !must(started == 0, "start the held program") { return; }
    if !must(wait_info("boom", "\"state\":\"EXITED\"", 5000), "held program exited") { return; }
    sleep_pump(1000);
    let info = run_lines("", true, "info\nboom", 10000);
    let exited = kpm::contains_text(cli_out, "\"state\":\"EXITED\"");
    let fatal = kpm::contains_text(cli_out, "\"state\":\"FATAL\"");
    let once = kpm::contains_text(cli_out, "\"restarts\":0");
    if !must(info == 0 && exited && !fatal && once, "held program stays EXITED") { return; }
    shutdown_daemon();
}

fn scene_hooks() {
    new_root();
    var events: u8[>..] = [];
    root_join("events.log", events);
    var hook_cmd: u8[>..] = [];
    hook_cmd.append("/bin/sh -c \"cat >> ");
    hook_cmd.append(events);
    hook_cmd.append("\"");
    var body: u8[>..] = [];
    body.append("server {\n    host = \"127.0.0.1\"\n    port = 0\n    token = \"\"\n}\n\n");
    body.append("event_hook {\n    command = ");
    kpm::kcl_quote(body, hook_cmd);
    body.append("\n    events = [\"*\"]\n    programs = [\"*\"]\n}\n");
    if !must(write_kcl(body), "write hook config") { return; }
    let health = run_lines("", false, "add\n--name\nhealth\n--health-cmd\n/usr/bin/true\n--health-every\n1\n--startsecs\n0\n--stopsecs\n1\n--no-autostart\n--\n/bin/sleep\n30", 10000);
    if !must(health == 0, "add health program") { return; }
    let tick = run_lines("", false, "add\n--name\ntick\n--every-secs\n1\n--autorestart\nfalse\n--no-autostart\n--\n/bin/echo\ntick-kpm", 10000);
    if !must(tick == 0, "add interval program") { return; }
    var pre_path: u8[>..] = [];
    root_join("pre.txt", pre_path);
    var post_path: u8[>..] = [];
    root_join("post.txt", post_path);
    var precmd: u8[>..] = [];
    precmd.append("/bin/sh -c \"echo pre-kpm > ");
    precmd.append(pre_path);
    precmd.append("\"");
    var postcmd: u8[>..] = [];
    postcmd.append("/bin/sh -c \"echo post-kpm > ");
    postcmd.append(post_path);
    postcmd.append("\"");
    var user: u8[>..] = [];
    if !must(host_user(user), "read the current user") { return; }
    var argv: u8[>..] = [];
    cli_argv(argv, "", false);
    var hook_add: u8[>..] = [];
    hook_add.append("add\n--name\nhooked\n--startsecs\n0\n--stopsecs\n1\n--no-autostart\n--user\n");
    hook_add.append(user);
    hook_add.append("\n--pre-start");
    add_lines(argv, hook_add);
    arg_add(argv, precmd);
    arg_add(argv, "--post-stop");
    arg_add(argv, postcmd);
    add_lines(argv, "--\n/bin/sleep\n30");
    if !must(cli_finish(argv, 10000) == 0, "add hooked program") { return; }
    if !start_daemon() { return; }
    let started = run_lines("", false, "start\nhealth", 10000);
    if !must(started == 0, "start health program") { return; }
    if !must(wait_info("health", "\"state\":\"HEALTHY\"", 8000), "health becomes HEALTHY") { return; }
    var tick_log: u8[>..] = [];
    root_join("logs/tick.log", tick_log);
    if !must(wait_file(tick_log, "tick-kpm", 8000), "interval fired without start") { return; }
    let stop_tick = run_lines("", false, "stop\ntick", 10000);
    if !must(stop_tick == 0, "stop the interval") { return; }
    sleep_pump(1500);
    let tick_info = run_lines("", true, "info\ntick", 10000);
    if !must(tick_info == 0 && kpm::contains_text(cli_out, "\"state\":\"STOPPED\"") && !kpm::contains_text(cli_out, "\"state\":\"RUNNING\""), "interval stays stopped") { return; }
    let start_hook = run_lines("", false, "start\nhooked", 10000);
    if !must(start_hook == 0, "start hooked program") { return; }
    var pre_body: u8[>..] = [];
    if !must(read_file(pre_path, pre_body) && kpm::contains_text(pre_body, "pre-kpm"), "pre_start wrote its file") { return; }
    let info = run_lines("", true, "info\nhooked", 10000);
    var shown: u8[>..] = [];
    shown.append("\"user\":\"");
    shown.append(user);
    shown.append("\"");
    if !must(info == 0 && kpm::contains_text(cli_out, shown), "info reads the hooked user") { return; }
    let stop_hook = run_lines("", false, "stop\nhooked", 10000);
    if !must(stop_hook == 0, "stop hooked program") { return; }
    if !must(wait_file(post_path, "post-kpm", 3000), "post_stop wrote its file") { return; }
    if !must(wait_file(events, "hooked", 3000), "event hook recorded the program") { return; }
    shutdown_daemon();
}

fn scene_reload() {
    new_root();
    if !must(write_server(0, "", 0), "write reload server block") { return; }
    let added = run_lines("", false, "add\n--name\nkeep\n--stopsecs\n1\n--no-autostart\n--\n/bin/sleep\n30", 10000);
    if !must(added == 0, "add keep") { return; }
    var ini: u8[>..] = [];
    if !must(supervisor_ini(ini), "find supervisor.ini") { return; }
    var before: u8[>..] = [];
    if !must(read_kcl(before), "snapshot config before dry-run") { return; }
    var argv: u8[>..] = [];
    cli_argv(argv, "", false);
    arg_add(argv, "import");
    arg_add(argv, "supervisor");
    arg_add(argv, ini);
    arg_add(argv, "--dry-run");
    let dry = cli_finish(argv, 10000);
    let dry_demo = kpm::contains_text(cli_out, "program \"demo\"");
    let dry_n = kpm::contains_text(cli_out, "numprocs = 2\n");
    let dry_a = kpm::contains_text(cli_out, "A = \"1\"");
    let dry_b = kpm::contains_text(cli_out, "B = \"two\"");
    if !must(dry == 0 && dry_demo && dry_n && dry_a && dry_b, "dry-run prints the imported KCL") { return; }
    var after: u8[>..] = [];
    if !must(read_kcl(after) && same_bytes(before, after), "dry-run does not change kpm.kcl") { return; }
    if !start_daemon() { return; }
    let started = run_lines("", false, "start\nkeep", 10000);
    if !must(started == 0, "start keep") { return; }
    if !must(wait_info("keep", "\"state\":\"RUNNING\"", 5000), "keep is RUNNING") { return; }
    let busy = run_lines("", true, "reload", 10000);
    if !must(busy != 0 && kpm::contains_text(cli_out, "busy"), "reload is busy while a child is live") { return; }
    if !must(wait_info("keep", "\"state\":\"RUNNING\"", 3000), "keep is still RUNNING") { return; }
    let stopped = run_lines("", false, "stop\nkeep", 10000);
    if !must(stopped == 0, "stop keep") { return; }
    let reloaded = run_lines("", false, "reload", 10000);
    if !must(reloaded == 0, "reload while idle") { return; }
    if !must(read_kcl(after), "read config before adding extra") { return; }
    after.append("\nprogram \"extra\" {\n    command = \"/bin/echo\"\n    args = [\"extra-kpm\"]\n    autostart = false\n}\n");
    if !must(write_kcl(after), "append extra to kpm.kcl") { return; }
    let seen = run_lines("", false, "reload", 10000);
    if !must(seen == 0, "reload sees the edited file") { return; }
    let listed = run_lines("", true, "list", 10000);
    if !must(listed == 0 && kpm::contains_text(cli_out, "extra"), "list shows the reloaded program") { return; }
    argv.clear();
    cli_argv(argv, "", false);
    arg_add(argv, "import");
    arg_add(argv, "supervisor");
    arg_add(argv, ini);
    let imported = cli_finish(argv, 10000);
    if !must(imported == 0 && kpm::contains_text(cli_out, "imported 1 programs"), "import through the daemon") { return; }
    if !must(read_kcl(after) && kpm::contains_text(after, "program \"demo\""), "import wrote demo") { return; }
    var swapped: u8[>..] = [];
    if !must(swap_text(after, "user = \"nobody\"", "user = \"other\"", swapped), "mark demo for replace") { return; }
    if !must(write_kcl(swapped), "write the marked config") { return; }
    if !must(run_lines("", false, "reload", 10000) == 0, "reload the external config change") { return; }
    argv.clear();
    cli_argv(argv, "", false);
    arg_add(argv, "import");
    arg_add(argv, "supervisor");
    arg_add(argv, ini);
    let skipped = cli_finish(argv, 10000);
    if !must(skipped == 0, "import skips an existing name") { return; }
    if !must(read_kcl(after), "read config after the skipped import") { return; }
    if !must(kpm::contains_text(after, "user = \"other\"") && count_text(after, "program \"demo\"") == 1, "existing demo was not duplicated") { return; }
    argv.clear();
    cli_argv(argv, "", false);
    arg_add(argv, "import");
    arg_add(argv, "supervisor");
    arg_add(argv, ini);
    arg_add(argv, "--replace");
    let replaced = cli_finish(argv, 10000);
    if !must(replaced == 0 && kpm::contains_text(cli_out, "imported 1 programs"), "replace import through the daemon") { return; }
    if !must(read_kcl(after), "read config after replace") { return; }
    if !must(kpm::contains_text(after, "user = \"nobody\"") && !kpm::contains_text(after, "user = \"other\"") && count_text(after, "program \"demo\"") == 1, "replace updates the same program") { return; }
    let keep_ok = run_lines("", true, "info\nkeep", 10000);
    if !must(keep_ok == 0 && kpm::contains_text(cli_out, "\"ok\":true"), "keep is still in the table") { return; }
    let extra_ok = run_lines("", true, "info\nextra", 10000);
    if !must(extra_ok == 0 && kpm::contains_text(cli_out, "\"ok\":true"), "extra is still in the table") { return; }
    var backup: u8[>..] = [];
    if !must(read_kcl(backup), "backup the valid config") { return; }
    var bad: u8[>..] = [];
    bad.append("{{{ not-kcl\n");
    if !must(write_kcl(bad), "write illegal kcl") { return; }
    let failed = run_lines("", true, "reload", 10000);
    if !must(failed != 0 && !kpm::contains_text(cli_out, "\"ok\":true"), "illegal reload fails") { return; }
    let keep_still = run_lines("", true, "info\nkeep", 10000);
    if !must(keep_still == 0 && kpm::contains_text(cli_out, "\"ok\":true") && !kpm::contains_text(cli_out, "unknown program"), "old program table remains") { return; }
    let extra_still = run_lines("", true, "info\nextra", 10000);
    if !must(extra_still == 0 && !kpm::contains_text(cli_out, "unknown program"), "extra remains after the failed reload") { return; }
    if !must(write_kcl(backup), "restore the valid config") { return; }
    var changed_port: u8[>..] = [];
    if !must(swap_text(backup, "port = 0", "port = 9200", changed_port), "make a config that changes the listener") { return; }
    if !must(write_kcl(changed_port), "publish a candidate listener change") { return; }
    let needs_restart = run_lines("", true, "reload", 10000);
    if !must(needs_restart != 0 && kpm::contains_text(cli_out, "restart the daemon"), "listener changes require a restart") { return; }
    if !must(run_lines("", true, "status", 10000) == 0, "CLI still reaches daemon through its published endpoint") { return; }
    if !must(write_kcl(backup), "restore the original listener configuration") { return; }
    if !shutdown_daemon() { return; }
    let offline = run_lines("", false, "reload", 10000);
    if !must(offline == 0 && kpm::contains_text(cli_out, "daemon is not running; the config loads on the next start"), "reload while the daemon is down") { return; }
}

fn scene_config_transactions() {
    new_root();
    var source: u8[>..] = [];
    source.append("# Preserve this comment\nserver { port = 0 }\n");
    source.append("storage { log_dir = concat(\"log\", \"s\") }\n");
    source.append("program \"keep\" {\n");
    source.append("    command = \"/bin/echo\"\n");
    source.append("    autostart = false\n");
    source.append("    env { INHERITED = env(\"KPM_CHECK_CONFIG_EXPRESSION\") }\n}\n");
    if !must(write_kcl(source), "write a hand-edited config") { return; }
    if !start_daemon() { return; }
    let changed = run_lines("", false, "update\nkeep\n--startsecs\n0\n--env\nEXTRA=1", 10000);
    if !must(changed == 0, "update selected program fields through the daemon") { return; }
    var committed: u8[>..] = [];
    if !must(read_kcl(committed), "read the committed update") { return; }
    let preserved = kpm::contains_text(committed, "# Preserve this comment") &&
                    kpm::contains_text(committed, "concat(\"log\", \"s\")") &&
                    kpm::contains_text(committed, "env(\"KPM_CHECK_CONFIG_EXPRESSION\")") &&
                    kpm::contains_text(committed, "EXTRA = \"1\"");
    if !must(preserved, "preserve unevaluated expressions and unrelated comments") { return; }
    if getuid() != 0 {
        if !must(chmod(e2e_root, 320), "make the test root temporarily read-only") { return; }
        let added = run_lines("", true, "add\n--name\nmissing\n--no-autostart\n--\n/bin/echo", 10000);
        if !must(chmod(e2e_root, 448), "restore write access to the test root") { return; }
        if !must(added != 0 && kpm::contains_text(cli_out, "cannot save config"), "write failure is reported") { return; }
        if !must(run_lines("", true, "info\nmissing", 10000) != 0, "failed add was rolled back in memory") { return; }
    }
    source.clear();
    source.append(committed);
    source.append("\n# An external edit\n");
    if !must(write_kcl(source), "write from outside the daemon") { return; }
    let conflict = run_lines("", true, "remove\nkeep", 10000);
    if !must(conflict != 0 && kpm::contains_text(cli_out, "cannot save config"), "an external edit blocks a stale commit") { return; }
    if !must(run_lines("", true, "info\nkeep", 10000) == 0, "failed removal keeps the active config") { return; }
    var disk: u8[>..] = [];
    if !must(read_kcl(disk) && same_bytes(disk, source), "external edit was not overwritten") { return; }
    shutdown_daemon();
}

fn scene_concurrent_root() {
    new_root();
    if !must(write_server(0, "", 0), "write config for concurrent root operations") { return; }
    let one = "add\n--name\none\n--no-autostart\n--\n/bin/echo\none";
    let two = "add\n--name\ntwo\n--no-autostart\n--\n/bin/echo\ntwo";
    if !must(concurrent_cli(one, two), "concurrent offline edits succeed") { return; }
    var body: u8[>..] = [];
    if !must(read_kcl(body) && kpm::contains_text(body, "program \"one\"") &&
             kpm::contains_text(body, "program \"two\""), "both concurrent edits are persisted") { return; }
    if !must(concurrent_cli("status", "status"), "concurrent clients auto-start the daemon") { return; }
    let pid = read_os_pid();
    if !must(pid > 1 && run_lines("", true, "status", 5000) == 0 &&
             kpm::contains_text(cli_out, str("\"pid\":", pid)), "both clients reach the root's published daemon") { return; }
    if !must(run_lines("", false, "shutdown", 10000) == 0, "shutdown the concurrently started daemon") { return; }
    let deadline = clock_ns() + 5000000000;
    var alive: i64 = 0;
    while ps_field(pid, "pid=", alive) && clock_ns() < deadline { sleep_ms(20); }
    expect(!ps_field(pid, "pid=", alive), "auto-started daemon was reaped");
}

fn scene_instance_plan() {
    new_root();
    if !must(write_server(0, "", 0), "write lifecycle config") { return; }
    let db = "add\n--name\ndb\n--startsecs\n0\n--no-autostart\n--\n/bin/sleep\n31";
    let web = "add\n--name\nweb\n--depends\ndb\n--numprocs\n2\n--startsecs\n0\n--no-autostart\n--\n/bin/sleep\n32";
    let pool = "add\n--name\npool\n--group\nedge\n--numprocs\n3\n--startsecs\n0\n--no-autostart\n--\n/bin/sleep\n33";
    if !must(run_lines("", false, db, 10000) == 0 &&
             run_lines("", false, web, 10000) == 0 &&
             run_lines("", false, pool, 10000) == 0, "configure a dependency and a three-instance pool") { return; }
    if !start_daemon() { return; }
    if !must(run_lines("", true, "info\n@edge", 10000) == 0 &&
             count_text(cli_out, "\"state\":\"STOPPED\"") == 3, "group info shows all cold instances") { return; }
    if !must(run_lines("", false, "restart\nweb", 10000) == 0 &&
             wait_info("db", "\"state\":\"RUNNING\"", 2000), "restart starts the missing upstream dependency") { return; }
    if !must(run_lines("", false, "stop\nweb-0", 10000) == 0 &&
             run_lines("", false, "restart\ndb", 10000) == 0, "restart an upstream with one paused downstream instance") { return; }
    if !must(wait_info("web-0", "\"state\":\"STOPPED\"", 2000) &&
             wait_info("web-1", "\"state\":\"RUNNING\"", 2000), "dependency restart restores only active downstream instances") { return; }
    if !must(run_lines("", false, "start\npool", 10000) == 0, "start all three pool instances") { return; }
    if !must(run_lines("", false, "stop\npool-0", 10000) == 0, "stop one instance by name") { return; }
    if !must(run_lines("", true, "info\npool", 10000) == 0 &&
             count_text(cli_out, "\"state\":\"STOPPED\"") == 1 &&
             count_text(cli_out, "\"state\":\"RUNNING\"") == 2, "other instances remain running") { return; }
    if !must(run_lines("", false, "update\npool\n--numprocs\n1\n--process-name\nrenamed-{num}", 10000) == 0, "save a pool shrink and rename") { return; }
    if !must(run_lines("", true, "info\npool", 10000) == 0 &&
             kpm::contains_text(cli_out, "\"config_version\":1,\"desired_version\":2"), "running instances retain their configuration version") { return; }
    if !must(run_lines("", false, "restart\npool", 10000) == 0, "restart applies pending pool configuration") { return; }
    if !must(run_lines("", true, "info\npool", 10000) == 0 &&
             count_text(cli_out, "\"state\":\"RUNNING\"") == 1 &&
             kpm::contains_text(cli_out, "renamed-0") &&
             !kpm::contains_text(cli_out, "pool-0"), "one renamed instance remains") { return; }
    if !must(run_lines("", false, "update\npool\n--priority\n17", 10000) == 0 &&
             run_lines("", false, "restart\nrenamed-0", 10000) == 0 &&
             wait_info("renamed-0", "\"config_version\":3,\"desired_version\":3", 2000),
             "an individual restart applies a pending config without changing the layout") { return; }
    if !must(run_lines("", false, "remove\ndb", 10000) != 0 &&
             kpm::contains_text(cli_err, "--cascade"), "dependent removal requires explicit cascade") { return; }
    if !must(run_lines("", false, "remove\ndb\n--cascade", 10000) == 0 &&
             run_lines("", true, "info\nweb", 10000) != 0, "explicit cascade removes the downstream program") { return; }
    shutdown_daemon();
}

fn scene_log_history() {
    new_root();
    if !must(write_server(0, "", 0), "write log history config") { return; }
    var cmd: u8[>..] = [];
    cmd.append("add\n--name\nhistory\n--no-autostart\n--autorestart\nfalse\n--\n");
    cmd.append("/usr/bin/awk\nBEGIN { for (i = 0; i < 12000; i++) printf \"%05d %094d\\n\", i, i }");
    if !must(run_lines("", false, cmd, 10000) == 0, "configure a finite log producer") { return; }
    if !start_daemon() { return; }
    if !must(run_lines("", false, "start\nhistory", 10000) == 0 &&
             wait_info("history", "\"state\":\"EXITED\"", 15000), "producer writes enough lines to rotate") { return; }
    var rotated: u8[>..] = [];
    root_join("logs/history.log.1", rotated);
    if !must(file_exists(rotated), "log has a rotated file") { return; }
    if !must(run_lines("", false, "logs\nhistory\n--tail\n3500", 10000) == 0 &&
             count_text(cli_out, "\n") == 3501 &&
             kpm::contains_text(cli_out, "08500 ") &&
             kpm::contains_text(cli_out, "11999 "), "tail reads 3500 lines across the rotation boundary") { return; }
    if !must(run_lines("", false, "logs\nall\n--tail\n1", 10000) == 0 &&
             kpm::contains_text(cli_out, "11999 "), "logs accepts the all target") { return; }
    shutdown_daemon();
}

fn scene_import_values() {
    new_root();
    if !must(write_server(0, "", 0), "write config for quoted Supervisor import") { return; }
    var path: u8[>..] = [];
    root_join("quoted.ini", path);
    var ini: u8[>..] = [];
    ini.append("[program:quoted]\n");
    ini.append("command=/bin/sh -c 'printf \"%s|%s|%s|%s|%s\\n\" \"$#\" \"$1\" \"$A\" \"$B\" \"$2\"' shell 'two words' '' ; note\n");
    ini.append("environment=A=\"a,b\", B='semi;# value' # note\nautostart=off\n");
    if !must(write_file(path, ini), "write quoted commands and environment values") { return; }
    if !start_daemon() { return; }
    if !must(run_lines("", false, str("import\nsupervisor\n", path), 10000) == 0, "import quoted config through the daemon") { return; }
    if !must(run_lines("", false, "start\nquoted", 10000) == 0, "start the imported command") { return; }
    var log: u8[>..] = [];
    root_join("logs/quoted.log", log);
    if !must(wait_file(log, "2|two words|a,b|semi;# value|\n", 5000), "the process received exact imported arguments and environment") { return; }
    var before: u8[>..] = [];
    if !must(read_kcl(before), "read config before malformed replacement") { return; }
    if !must(write_file(path, "[program:quoted]\ncommand=/bin/false\nenvironment=A='unterminated\n"), "write malformed replacement") { return; }
    let invalid = run_lines("", true, str("import\nsupervisor\n", path, "\n--replace"), 10000);
    if !must(invalid != 0 && kpm::contains_text(cli_out, "invalid environment assignment"), "malformed import reports the invalid field") { return; }
    var after: u8[>..] = [];
    if !must(read_kcl(after) && same_bytes(before, after), "failed import preserves the previous config") { return; }
    if !must(run_lines("", false, "add\n--env\nINVALID\n--\n/bin/echo", 5000) == 2 &&
             kpm::contains_text(cli_err, "KEY=VALUE"), "CLI rejects an invalid environment flag") { return; }
    shutdown_daemon();
}

fn scene_live_schedule() {
    new_root();
    if !must(write_server(0, "", 0), "write live scheduling config") { return; }
    if !start_daemon() { return; }
    let interval = "add\n--name\nonline-interval\n--every-secs\n1\n--no-autostart\n--\n/bin/echo\ninterval-due";
    if !must(run_lines("", false, interval, 5000) == 0, "register an interval with a running daemon") { return; }
    var interval_log: u8[>..] = [];
    root_join("logs/online-interval.log", interval_log);
    if !must(wait_file(interval_log, "interval-due", 5000), "online interval runs without a manual start") { return; }
    if !must(run_lines("", false, "stop\nonline-interval", 5000) == 0, "pause the online interval") { return; }
    let cron = "add\n--name\nonline-cron\n--cron\n* * * * * *\n--no-autostart\n--\n/bin/echo\nsix-field-slot";
    if !must(run_lines("", false, cron, 5000) == 0, "register a six-field Cron") { return; }
    var cron_log: u8[>..] = [];
    root_join("logs/online-cron.log", cron_log);
    if !must(wait_file(cron_log, "six-field-slot", 5000), "the six-field Cron consumed a slot") { return; }
    var body: u8[>..] = [];
    var changed: u8[>..] = [];
    var updated: u8[>..] = [];
    if !must(read_kcl(body) && swap_text(body, "* * * * * *", "* * * * *", changed) &&
             swap_text(changed, "six-field-slot", "five-field-slot", updated) && write_kcl(updated),
             "edit the Cron and its output before reload") { return; }
    let second = (time_ns() / 1000000000) % 60;
    if second >= 53 { sleep_pump((61 - second) * 1000); }
    let slot = time_ns() / 60000000000;
    let deadline = clock_ns() + 5000000000;
    var reloaded = false;
    while clock_ns() < deadline {
        let result = run_lines("", true, "reload", 1000);
        if result == 0 { reloaded = true; break; }
        if !kpm::contains_text(cli_out, "busy") { break; }
        sleep_pump(30);
    }
    if !must(reloaded, "load the five-field Cron while idle") { return; }
    if !must(wait_file(cron_log, "five-field-slot", 5000), "changed Cron uses a fresh time slot") { return; }
    if !must(wait_info("online-cron", "\"state\":\"EXITED\"", 3000) &&
             swap_text(updated, "* * * * *", "*/1 * * * *", changed) &&
             swap_text(changed, "five-field-slot", "next-minute-slot", body) && write_kcl(body) &&
             run_lines("", true, "reload", 3000) == 0, "reload another five-field expression") { return; }
    if !must(!wait_file(cron_log, "next-minute-slot", 500) && time_ns() / 60000000000 == slot,
             "editing an expression keeps an already consumed time slot") { return; }
    shutdown_daemon();
}

fn scene_binary_log() {
    new_root();
    if !must(write_server(0, "", 0), "write binary log config") { return; }
    let add = "add\n--name\nbytes\n--no-autostart\n--pre-start\n/bin/sh -c 'exit 0'\n--\n/usr/bin/printf\nvalid ü 😀\\n\\377\\n";
    if !must(run_lines("", false, add, 5000) == 0, "register byte output with a single-quoted hook") { return; }
    if !start_daemon() { return; }
    if !must(run_lines("", false, "start\nbytes\nextra", 5000) == 2 &&
             wait_info("bytes", "\"state\":\"STOPPED\"", 1000), "extra arguments do not start a process") { return; }
    if !must(run_lines("", false, "start\nbytes", 5000) == 0 &&
             wait_info("bytes", "\"state\":\"EXITED\"", 3000), "run the single-quoted hook and byte output command") { return; }
    let logs = run_lines("", true, "logs\nbytes", 5000);
    if !must(logs == 0 && kpm::contains_text(cli_out, "valid ü 😀\\n�\\n"), "JSON logs preserve Unicode and replace only invalid bytes") { return; }
    var path: u8[>..] = [];
    var raw: u8[>..] = [];
    root_join("logs/bytes.log", path);
    if !must(read_file(path, raw) && raw.len >= 2 && raw[raw.len - 2] == 255, "disk log preserves the original byte") { return; }
    shutdown_daemon();
}

fn scene_control_progress() {
    new_root();
    if !must(write_server(0, "", 0), "write control scheduling config") { return; }
    let slow = "add\n--name\nslow\n--pre-start\n/bin/sleep 2\n--startsecs\n0\n--no-autostart\n--\n/bin/sleep\n39";
    let invalid = "add\n--name\ninvalid\n--no-autostart\n--\n/no-such-kpm-executable";
    if !must(run_lines("", false, slow, 10000) == 0 &&
             run_lines("", false, invalid, 10000) == 0, "configure a slow pre-start hook and a missing executable") { return; }
    if !start_daemon() { return; }
    let port = control_port();
    let sock = net::connect_tcp("127.0.0.1", port as i32, 2000);
    if !must(sock > 0, "connect a dashboard peer") { return; }
    defer net::close(sock);
    net::set_timeout(sock, 1000, 1000);
    if !must(net::write_all(sock, "GET / HTTP/1.1\r\nHost: localhost\r\n"), "send first part of dashboard headers") { return; }
    let started = clock_ns();
    if !must(run_lines("", true, "--async\nstart\nslow", 10000) == 0 &&
             kpm::contains_text(cli_out, "\"state\":\"pending\""), "start returns a queryable pending operation") { return; }
    if !must(run_lines("", true, "operation", 2000) == 0 &&
             kpm::contains_text(cli_out, "\"state\":\"pending\"") &&
             clock_ns() - started < 1500000000, "a pending hook leaves the control loop responsive") { return; }
    if !must(net::write_all(sock, "\r\n"), "finish dashboard headers") { return; }
    var reply: u8[>..] = [];
    if !must(read_line_sock(sock, reply) && kpm::contains_text(reply, "200 OK"), "dashboard request finishes independently") { return; }
    if !must(wait_info("slow", "\"state\":\"RUNNING\"", 5000), "hook finishes and the process starts") { return; }
    if !must(run_lines("", true, "operation", 2000) == 0 &&
             kpm::contains_text(cli_out, "\"state\":\"succeeded\""), "operation exposes its final result") { return; }
    if !must(run_lines("", true, "start\ninvalid", 4000) != 0 &&
             kpm::contains_text(cli_out, "cannot execute command"), "exec failure is reported by start") { return; }
    shutdown_daemon();
}

fn scene_shutdown_deadline() {
    new_root();
    if !must(write_kcl("server { port = 0 shutdown_timeout = 1 }\n"), "set a one-second shutdown deadline") { return; }
    var cmd: u8[>..] = [];
    cmd.append("add\n--name\nstubborn\n--no-autostart\n--startsecs\n0\n--stopsecs\n30\n--\n/bin/sh\n-c\n");
    cmd.append("trap '' TERM; printf 'ready\\n'; exec /bin/sleep 53");
    if !must(run_lines("", false, cmd, 10000) == 0, "configure a process with a long SIGTERM grace period") { return; }
    if !start_daemon() { return; }
    if !must(run_lines("", false, "start\nstubborn", 10000) == 0, "start the process") { return; }
    var path: u8[>..] = [];
    root_join("logs/stubborn.log", path);
    if !must(wait_file(path, "ready", 5000), "the child installed its signal behavior") { return; }
    var children: i64 = 0;
    var child: i64 = 0;
    if !must(ps_children(daemon_os_pid, "/bin/sleep", children, child) && children == 1, "identify the managed child") { return; }
    let started = clock_ns();
    let result = run_lines("", true, "shutdown", 7000);
    if !must(result != 0 && kpm::contains_text(cli_out, "shutdown deadline reached") &&
             clock_ns() - started < 4000000000, "global timeout forces termination before stopsecs") { return; }
    let until = clock_ns() + 3000000000;
    var alive: i64 = 0;
    while ps_field(child, "pid=", alive) && clock_ns() < until { sleep_ms(20); }
    expect(!ps_field(child, "pid=", alive), "forced shutdown left no managed child");
    stop_daemon();
}

fn scene_down() {
    new_root();
    if !must(write_server(0, "", 0), "write shutdown server block") { return; }
    let added = run_lines("", false, "add\n--name\nsleeper\n--startsecs\n0\n--stopsecs\n1\n--no-autostart\n--\n/bin/sleep\n47", 10000);
    if !must(added == 0, "add sleeper") { return; }
    if !start_daemon() { return; }
    let started = run_lines("", false, "start\nsleeper", 10000);
    if !must(started == 0, "start sleeper") { return; }
    if !must(wait_info("sleeper", "\"state\":\"RUNNING\"", 3000), "sleeper is RUNNING") { return; }
    var pid_path: u8[>..] = [];
    root_join("run/kpm.pid", pid_path);
    if !must(file_exists(pid_path), "pid file exists") { return; }
    if !shutdown_daemon() { return; }
    if !must(!file_exists(pid_path), "shutdown deletes the pid file") { return; }
    var snap: u8[>..] = [];
    var err: u8[>..] = [];
    var argv: u8[>..] = [];
    arg_add(argv, "/bin/ps");
    arg_add(argv, "-axww");
    arg_add(argv, "-o");
    arg_add(argv, "command=");
    kpm::finish_argv(argv);
    if !must(spawn_wait(argv, snap, err, 5000) == 0, "list processes after shutdown") { return; }
    if !must(!kpm::contains_text(snap, "sleep 47"), "shutdown left no sleep") { return; }
    let doctor = run_lines("", false, "doctor", 10000);
    if !must(doctor == 0 && kpm::contains_text(cli_out, "daemon: not running"), "doctor reports the daemon is down") { return; }
}

fn host_user(out: u8[>..]&) -> bool {
    var argv: u8[>..] = [];
    arg_add(argv, "/usr/bin/id");
    arg_add(argv, "-un");
    kpm::finish_argv(argv);
    var err: u8[>..] = [];
    out.clear();
    if spawn_wait(argv, out, err, 3000) != 0 { return false; }
    let name = trim(out);
    var copy: u8[>..] = [];
    copy.append(name);
    out.clear();
    out.append(copy);
    return out.len > 0;
}

fn account_uid(user: u8[:], uid: i64&) -> bool {
    var argv: u8[>..] = [];
    arg_add(argv, "/usr/bin/id");
    arg_add(argv, "-u");
    arg_add(argv, user);
    kpm::finish_argv(argv);
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    if spawn_wait(argv, out, err, 3000) != 0 { return false; }
    let n, ok = kpm::parse_i64(trim(out));
    if !ok || n < 0 { return false; }
    uid = n;
    return true;
}

fn proc_uid(pid: i64, uid: i64&) -> bool {
    var argv: u8[>..] = [];
    arg_add(argv, "/bin/ps");
    arg_add(argv, "-o");
    arg_add(argv, "uid=");
    arg_add(argv, "-p");
    arg_add(argv, str(pid));
    kpm::finish_argv(argv);
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    if spawn_wait(argv, out, err, 3000) != 0 { return false; }
    let n, ok = kpm::parse_i64(trim(out));
    if !ok || n < 0 { return false; }
    uid = n;
    return true;
}

fn control_port() -> i64 {
    var path: u8[>..] = [];
    root_join("run/port", path);
    var body: u8[>..] = [];
    if !read_file(path, body) { return 0; }
    let p, ok = kpm::parse_i64(trim(body));
    if !ok || p <= 0 { return 0; }
    return p;
}

fn read_line_sock(sock: i64, out: u8[>..]&) -> bool {
    out.clear();
    var buf: u8[>..] = [];
    while buf.len < 1048576 {
        let before = buf.len;
        let n = net::read(sock, buf, 1024);
        if n <= 0 { return false; }
        var i = before;
        while i < buf.len {
            if buf[i] == '\n' {
                var end = i;
                if end > 0 && buf[end - 1] == '\r' { end -= 1; }
                out.append(buf[..end]);
                return true;
            }
            i += 1;
        }
    }
    return false;
}

fn exchange(unix_path: u8[:], port: i64, line: u8[:], reply: u8[>..]&) -> bool {
    var sock: i64 = -1;
    if unix_path.len > 0 {
        var tries = 0;
        while tries < 40 && sock <= 0 {
            sock = net::connect_unix(unix_path);
            if sock > 0 { break; }
            sleep_pump(100);
            tries += 1;
        }
    } else {
        if port <= 0 { return false; }
        sock = net::connect_tcp("127.0.0.1", port as i32, 2000);
    }
    if sock <= 0 { return false; }
    net::set_timeout(sock, 5000, 5000);
    var msg: u8[>..] = [];
    msg.append(line);
    if msg.len == 0 || msg[msg.len - 1] != '\n' { msg.push('\n'); }
    if !net::write_all(sock, msg) {
        net::close(sock);
        return false;
    }
    let ok = read_line_sock(sock, reply);
    net::close(sock);
    return ok;
}

fn http_get(port: i64, out: u8[>..]&, token: u8[:] = "") -> bool {
    let sock = net::connect_tcp("127.0.0.1", port as i32, 2000);
    if sock <= 0 { return false; }
    net::set_timeout(sock, 3000, 3000);
    var request: u8[>..] = [];
    request.append("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n");
    if token.len > 0 { request.append(str("Authorization: Bearer ", token, "\r\n")); }
    request.append("\r\n");
    if !net::write_all(sock, request) {
        net::close(sock);
        return false;
    }
    out.clear();
    var buf: u8[>..] = [];
    let start = clock_ns();
    while clock_ns() - start < 3000000000 {
        let before = buf.len;
        let n = net::read(sock, buf, 4096);
        if n > 0 {
            out.append(buf[before..]);
            continue;
        }
        break;
    }
    net::close(sock);
    return out.len > 0;
}

fn ws_take(sock: i64, out: u8[>..]&, needle: u8[:], ms: i64) -> bool {
    var buf: u8[>..] = [];
    let start = clock_ns();
    while clock_ns() - start < ms * 1000000 {
        if needle.len > 0 && kpm::contains_text(out, needle) { return true; }
        let before = buf.len;
        let n = net::read(sock, buf, 2048);
        if n > 0 {
            out.append(buf[before..]);
            if needle.len == 0 && kpm::contains_text(out, "\r\n\r\n") { return true; }
            continue;
        }
        if n == 0 { break; }
        sleep_ms(30);
    }
    if needle.len == 0 { return kpm::contains_text(out, "\r\n\r\n"); }
    return kpm::contains_text(out, needle);
}

fn scene_user() {
    new_root();
    var user: u8[>..] = [];
    if !must(host_user(user), "read the current user") { return; }
    var uid: i64 = 0;
    if !must(account_uid(user, uid), "read the account uid") { return; }
    if !must(write_server(0, "", 0), "write uid server block") { return; }
    var add: u8[>..] = [];
    add.append("add\n--name\nselfjob\n--startsecs\n0\n--stopsecs\n1\n--no-autostart\n--user\n");
    add.append(user);
    add.append("\n--\n/bin/sleep\n30");
    if !must(run_lines("", false, add, 10000) == 0, "add selfjob") { return; }
    if !start_daemon() { return; }
    if !must(run_lines("", false, "start\nselfjob", 10000) == 0, "start selfjob") { return; }
    if !must(wait_info("selfjob", "\"state\":\"RUNNING\"", 4000), "selfjob is RUNNING") { return; }
    var shown: u8[>..] = [];
    shown.append("\"user\":\"");
    shown.append(user);
    shown.append("\"");
    if !must(kpm::contains_text(cli_out, shown), "info keeps the switched user") { return; }
    var n: i64 = 0;
    var first: i64 = 0;
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && n == 1 && first > 0, "selfjob has one sleep") { return; }
    var got: i64 = 0;
    if !must(proc_uid(first, got) && got == uid, "sleep uid is the account uid") { return; }
    if !must(run_lines("", false, "add\n--name\nnojob\n--startsecs\n0\n--stopsecs\n1\n--no-autostart\n--user\nnobody\n--\n/bin/sleep\n30", 10000) == 0, "add nobody program") { return; }
    let refused = run_lines("", false, "start\nnojob", 10000);
    let refused_text = kpm::contains_text(cli_err, "cannot switch user") || kpm::contains_text(cli_out, "cannot switch user");
    if !must(refused != 0 && refused_text, "nobody start is refused") { return; }
    var n2: i64 = 0;
    var first2: i64 = 0;
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n2, first2) && n2 == 1 && first2 == first, "refused start left no extra sleep") { return; }
    var still: i64 = 0;
    if !must(proc_uid(first2, still) && still == uid, "remaining sleep is still the account uid") { return; }
    if !must(run_lines("", false, "add\n--name\nghost\n--startsecs\n0\n--no-autostart\n--user\nkpm-nosuch\n--\n/bin/sleep\n30", 10000) == 0, "add an unknown user") { return; }
    if !must(run_lines("", false, "start\nghost", 10000) != 0, "unknown user does not start") { return; }
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n2, first2) && n2 == 1 && first2 == first, "unknown user left no child") { return; }
    add.clear();
    add.append("add\n--name\nexit127\n--no-autostart\n--autorestart\nfalse\n--startsecs\n0\n--user\n");
    add.append(user);
    add.append("\n--\n/bin/sh\n-c\nexit 127");
    if !must(run_lines("", false, add, 10000) == 0 &&
             run_lines("", false, "start\nexit127", 10000) == 0 &&
             wait_info("exit127", "\"state\":\"EXITED\"", 3000), "an executed program may legitimately exit 127") { return; }
    shutdown_daemon();
}

fn scene_cron() {
    new_root();
    if !must(write_server(0, "", 0), "write cron server block") { return; }
    let bad = run_lines("", false, "add\n--name\nbadcron\n--no-autostart\n--cron\nnot a cron\n--\n/bin/echo\nx", 10000);
    let bad_text = kpm::contains_text(cli_err, "invalid cron") || kpm::contains_text(cli_out, "invalid cron");
    if !must(bad != 0 && bad_text, "invalid cron is rejected") { return; }
    if !must(run_lines("", false, "add\n--name\ncron-echo\n--startsecs\n0\n--no-autostart\n--cron\n* * * * * *\n--\n/bin/echo\ncron-kpm-fired", 10000) == 0, "add cron echo") { return; }
    if !must(run_lines("", false, "add\n--name\ncron-sleep\n--startsecs\n0\n--stopsecs\n1\n--numprocs\n1\n--no-autostart\n--cron\n* * * * * *\n--\n/bin/sleep\n30", 10000) == 0, "add cron sleep") { return; }
    if !start_daemon() { return; }
    var log_path: u8[>..] = [];
    root_join("logs/cron-echo.log", log_path);
    if !must(wait_file(log_path, "cron-kpm-fired", 8000), "cron launched the echo without start") { return; }
    var n: i64 = 0;
    var first: i64 = 0;
    let began = clock_ns();
    var saw = false;
    while clock_ns() - began < 8000000000 {
        if ps_children(daemon_os_pid, "/bin/sleep", n, first) && n == 1 { saw = true; break; }
        sleep_pump(150);
    }
    if !must(saw, "cron launched one sleep without start") { return; }
    sleep_pump(2500);
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && n == 1, "cron overlap stayed at one sleep") { return; }
    if !must(wait_info("cron-sleep", "\"state\":\"RUNNING\"", 3000), "cron sleep is RUNNING") { return; }
    if !must(run_lines("", false, "stop\ncron-echo", 10000) == 0, "stop pauses a cron program") { return; }
    let size = stat_size(log_path, true);
    sleep_pump(2200);
    if !must(stat_size(log_path, true) == size, "cron remains paused across multiple due times") { return; }
    if !must(run_lines("", false, "start\ncron-echo", 10000) == 0, "start resumes a cron program") { return; }
    sleep_pump(1500);
    if !must(stat_size(log_path, true) > size, "resumed cron writes again") { return; }
    shutdown_daemon();
}

fn scene_sock() {
    new_root();
    if !must(write_server(0, "", 0), "write socket server block") { return; }
    if !must(run_lines("", false, "add\n--name\npagejob\n--startsecs\n0\n--stopsecs\n1\n--no-autostart\n--\n/bin/sleep\n30", 10000) == 0, "add pagejob") { return; }
    if !must(run_lines("", false, "add\n--name\nstreamjob\n--startsecs\n0\n--no-autostart\n--\n/bin/echo\nstream-kpm", 10000) == 0, "add streamjob") { return; }
    if !start_daemon() { return; }
    if !must(run_lines("", false, "start\npagejob", 10000) == 0, "start pagejob") { return; }
    if !must(wait_info("pagejob", "\"state\":\"RUNNING\"", 3000), "pagejob is RUNNING") { return; }
    let port = control_port();
    if !must(port > 0, "control port is published") { return; }
    var sock_path: u8[>..] = [];
    root_join("run/k.sock", sock_path);
    if !must(sock_path.len > 0 && sock_path.len < 104, "unix socket path fits") { return; }
    let line = "{\"cmd\":\"info\",\"target\":\"pagejob\"}";
    var ureply: u8[>..] = [];
    if !must(exchange(sock_path, 0, line, ureply) && kpm::contains_text(ureply, "pagejob"), "unix socket reply contains the program") { return; }
    if !must((stat_mode(sock_path, false) & 511) == 384, "unix socket is private to its owner") { return; }
    var treply: u8[>..] = [];
    if !must(exchange("", port, line, treply) && kpm::contains_text(treply, "pagejob"), "tcp reply contains the program") { return; }
    var page: u8[>..] = [];
    if !must(http_get(port, page) && kpm::contains_text(page, "pagejob") && kpm::contains_text(page, "RUNNING"), "dashboard shows the program and RUNNING") { return; }
    let ws = net::connect_tcp("127.0.0.1", port as i32, 2000);
    if !must(ws > 0, "open the log stream") { return; }
    net::set_timeout(ws, 5000, 5000);
    if !net::write_all(ws, "GET /logs/streamjob HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n") {
        net::close(ws);
        must(false, "write the websocket handshake");
        return;
    }
    var headers: u8[>..] = [];
    if !must(ws_take(ws, headers, "", 3000) && kpm::contains_text(headers, "101") && kpm::contains_text(headers, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="), "websocket handshake") {
        net::close(ws);
        return;
    }
    if !must(run_lines("", false, "remove\npagejob", 10000) == 0, "remove another program while holding a log subscription") {
        net::close(ws);
        return;
    }
    if !must(run_lines("", false, "start\nstreamjob", 10000) == 0, "start streamjob after subscribe") {
        net::close(ws);
        return;
    }
    if !must(ws_take(ws, headers, "stream-kpm", 4000), "stream received stdout written after subscribe") {
        net::close(ws);
        return;
    }
    net::close(ws);
    shutdown_daemon();
}

fn write_https_script(path: u8[:]) -> bool {
    var body: u8[>..] = [];
    body.append("import http.server, ssl, sys\n");
    body.append("cert, key, root = sys.argv[1], sys.argv[2], sys.argv[3]\n");
    body.append("class H(http.server.SimpleHTTPRequestHandler):\n");
    body.append("    def __init__(self, *a, **k):\n");
    body.append("        super().__init__(*a, directory=root, **k)\n");
    body.append("    def log_message(self, fmt, *args):\n");
    body.append("        return\n");
    body.append("    def do_GET(self):\n");
    body.append("        if self.path == '/oversized':\n");
    body.append("            self.send_response(200)\n");
    body.append("            self.send_header('Content-Length', str(65 * 1024 * 1024))\n");
    body.append("            self.end_headers()\n");
    body.append("            return\n");
    body.append("        super().do_GET()\n");
    body.append("httpd = http.server.HTTPServer((\"127.0.0.1\", 0), H)\n");
    body.append("ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)\n");
    body.append("ctx.load_cert_chain(certfile=cert, keyfile=key)\n");
    body.append("httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)\n");
    body.append("print(\"PORT %d\" % httpd.server_address[1], flush=True)\n");
    body.append("httpd.serve_forever()\n");
    return write_file(path, body);
}

fn start_https(script: u8[:], cert: u8[:], key: u8[:], web: u8[:], port: i64&) -> bool {
    var argv: u8[>..] = [];
    arg_add(argv, "/usr/bin/python3");
    arg_add(argv, script);
    arg_add(argv, cert);
    arg_add(argv, key);
    arg_add(argv, web);
    kpm::finish_argv(argv);
    https_id = proc_spawn_ex(argv, "", "", true, "", true, false);
    if https_id <= 0 { return false; }
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    let start = clock_ns();
    while clock_ns() - start < 5000000000 {
        let mask = proc_poll(https_id, 30);
        drain_id(https_id, out, err);
        if kpm::contains_text(out, "PORT ") { break; }
        if (mask & 4) != 0 { break; }
    }
    let at = find_text(out, "PORT ");
    if at < 0 { return false; }
    let rest = out[at + 5..];
    var digits: u8[>..] = [];
    var i = 0;
    while i < rest.len && (rest[i] == ' ' || rest[i] == '\n' || rest[i] == '\r') { i += 1; }
    while i < rest.len && rest[i] >= '0' && rest[i] <= '9' {
        digits.push(rest[i]);
        i += 1;
    }
    let p, ok = kpm::parse_i64(digits);
    if !ok || p <= 0 { return false; }
    port = p;
    return true;
}

fn scene_ota() {
    new_root();
    if !must(write_server(0, "", 0), "write ota server block") { return; }
    if !must(run_lines("", false, "add\n--name\nsleeper\n--startsecs\n0\n--stopsecs\n1\n--no-autostart\n--\n/bin/sleep\n30", 10000) == 0, "add ota sleeper") { return; }
    let offline = run_lines("", false, "ota\nhttp://127.0.0.1/nope", 10000);
    let offline_text = kpm::contains_text(cli_err, "rejected url") || kpm::contains_text(cli_out, "rejected url");
    if !must(offline != 0 && offline_text, "offline ota rejects http") { return; }
    var cert_dir: u8[>..] = [];
    root_join("certs", cert_dir);
    if !must(kpm::mkdir_p(cert_dir), "make the cert directory") { return; }
    var web: u8[>..] = [];
    root_join("web", web);
    if !must(kpm::mkdir_p(web), "make the web directory") { return; }
    var payload: u8[>..] = [];
    root_join("web/payload", payload);
    if !must(write_file(payload, "kpm-ota-ok\n"), "write the ota payload") { return; }
    var cert: u8[>..] = [];
    root_join("certs/cert.pem", cert);
    var key: u8[>..] = [];
    root_join("certs/key.pem", key);
    var argv: u8[>..] = [];
    arg_add(argv, "/usr/bin/openssl");
    arg_add(argv, "req");
    arg_add(argv, "-x509");
    arg_add(argv, "-newkey");
    arg_add(argv, "rsa:2048");
    arg_add(argv, "-keyout");
    arg_add(argv, key);
    arg_add(argv, "-out");
    arg_add(argv, cert);
    arg_add(argv, "-days");
    arg_add(argv, "1");
    arg_add(argv, "-nodes");
    arg_add(argv, "-subj");
    arg_add(argv, "/CN=127.0.0.1");
    arg_add(argv, "-addext");
    arg_add(argv, "subjectAltName=DNS:127.0.0.1,IP:127.0.0.1");
    kpm::finish_argv(argv);
    var cout: u8[>..] = [];
    var cerr: u8[>..] = [];
    if !must(spawn_wait(argv, cout, cerr, 20000) == 0 && file_exists(cert), "create the ota certificate") {
        write_stderr(cerr);
        return;
    }
    daemon_env.clear();
    var env_line: u8[>..] = [];
    env_line.append("KPM_OTA_CA=");
    env_line.append(cert);
    kpm::append_cstr(daemon_env, env_line);
    if !start_daemon() { return; }
    if !must(run_lines("", false, "start\nsleeper", 10000) == 0, "start ota sleeper") { return; }
    if !must(wait_info("sleeper", "\"state\":\"RUNNING\"", 3000), "ota sleeper is RUNNING") { return; }
    var n: i64 = 0;
    var first: i64 = 0;
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n, first) && n == 1, "ota sleeper is the only sleep") { return; }
    let rejected = run_lines("", false, "ota\nhttp://127.0.0.1/nope", 10000);
    let rejected_text = kpm::contains_text(cli_err, "rejected url") || kpm::contains_text(cli_out, "rejected url");
    if !must(rejected != 0 && rejected_text, "daemon rejects a non-https ota url") { return; }
    if !must(wait_info("sleeper", "\"state\":\"RUNNING\"", 3000), "rejected ota left the child RUNNING") { return; }
    var n2: i64 = 0;
    var first2: i64 = 0;
    if !must(ps_children(daemon_os_pid, "/bin/sleep", n2, first2) && n2 == 1 && first2 == first, "rejected ota left the same child") { return; }
    var script: u8[>..] = [];
    root_join("https.py", script);
    if !must(write_https_script(script), "write the https fixture") { return; }
    var port: i64 = 0;
    if !must(start_https(script, cert, key, web, port) && port > 0, "https fixture is listening") { return; }
    var url: u8[>..] = [];
    url.append("ota\nhttps://127.0.0.1:");
    url.append(str(port));
    url.append("/payload");
    if !must(run_lines("", false, url, 30000) == 0, "permitted ota fetch") { return; }
    let status = run_lines("", true, "status", 10000);
    if !must(status == 0 && kpm::contains_text(cli_out, "\"ok\":true"), "status succeeds after ota") { return; }
    var fetched: u8[>..] = [];
    root_join("run/ota.fetch", fetched);
    var got: u8[>..] = [];
    if !must(read_file(fetched, got) && kpm::contains_text(got, "kpm-ota-ok"), "ota saved the payload") { return; }
    url.clear();
    url.append(str("ota\nhttps://127.0.0.1:", port, "/missing"));
    if !must(run_lines("", false, url, 30000) != 0, "a failed download reports failure") { return; }
    var after: u8[>..] = [];
    if !must(read_file(fetched, after) && same_bytes(got, after), "a failed download preserves the previous payload") { return; }
    url.clear();
    url.append(str("ota\nhttps://127.0.0.1:", port, "/oversized"));
    let oversized = run_lines("", false, url, 30000);
    if !must(oversized != 0 && kpm::contains_text(cli_err, "Maximum file size"), "an oversized download hits the configured limit") { return; }
    after.clear();
    if !must(read_file(fetched, after) && same_bytes(got, after), "size rejection preserves the previous payload") { return; }
    url.clear();
    url.append(str("--async\nota\nhttps://127.0.0.1:", port, "/payload"));
    if !must(run_lines("", true, url, 3000) == 0 && kpm::contains_text(cli_out, "\"state\":\"pending\""),
             "OTA returns an operation id before the download completes") { return; }
    let until = clock_ns() + 5000000000;
    var completed = false;
    while clock_ns() < until {
        if run_lines("", true, "operation", 2000) == 0 && kpm::contains_text(cli_out, "\"state\":\"succeeded\"") {
            completed = true;
            break;
        }
        sleep_pump(30);
    }
    if !must(completed, "the OTA operation remains queryable after the client disconnects") { return; }
    if !must(wait_info("sleeper", "\"state\":\"RUNNING\"", 3000), "ota left the child RUNNING") { return; }
    shutdown_daemon();
    kill_https();
}

fn scene_bg() {
    new_root();
    if !must(write_server(0, "", 0), "write background server block") { return; }
    let added = run_lines("", false, "add\n--name\nbgjob\n--startsecs\n0\n--stopsecs\n1\n--no-autostart\n--\n/bin/sleep\n30", 10000);
    if !must(added == 0, "add bgjob without a daemon") { return; }
    let started = run_lines("", false, "start\nbgjob", 20000);
    if !must(started == 0, "start brings the daemon up") { return; }
    let pid = read_os_pid();
    if !must(pid > 1 && pid != getpid(), "background daemon wrote a pid") { return; }
    var ppid: i64 = 0;
    var pgid: i64 = 0;
    if !must(ps_field(pid, "ppid=", ppid) && ppid == 1, "background daemon is reparented") { return; }
    if !must(ps_field(pid, "pgid=", pgid) && pgid == pid, "background daemon leads its own process group") { return; }
    daemon_os_pid = pid;
    var count: i64 = 0;
    var first: i64 = 0;
    if !must(ps_children(pid, "/bin/sleep", count, first) && count == 1, "background start left one sleep") { return; }
    if !must(wait_info("bgjob", "\"state\":\"RUNNING\"", 3000), "bgjob is RUNNING") { return; }
    var logp: u8[>..] = [];
    root_join("run/daemon.log", logp);
    var log: u8[>..] = [];
    if !must(read_file(logp, log) && kpm::contains_text(log, "listening"), "background log has listening") { return; }
    let again = run_lines("", false, "status", 10000);
    let pid2 = read_os_pid();
    if !must(again == 0 && pid2 == pid, "status reused the background daemon") { return; }
    let stopped = run_lines("", false, "shutdown", 15000);
    if !must(stopped == 0, "shutdown the background daemon") { return; }
    let began = clock_ns();
    var gone = false;
    while clock_ns() - began < 5000000000 {
        var still: i64 = 0;
        if !ps_field(pid, "pid=", still) { gone = true; break; }
        sleep_ms(30);
    }
    if !must(gone, "background daemon exited") { return; }
    let doctor = run_lines("", false, "doctor", 10000);
    if !must(doctor == 0 && kpm::contains_text(cli_out, "daemon: not running"), "doctor sees the background daemon down") { return; }
}

fn scene_sweep() {
    stop_daemon();
    var mark: u8[>..] = [];
    mark.append("kpm-e2e-");
    mark.append(str(getpid()));
    mark.append("-");
    var argv: u8[>..] = [];
    arg_add(argv, "/bin/ps");
    arg_add(argv, "-axww");
    arg_add(argv, "-o");
    arg_add(argv, "command=");
    kpm::finish_argv(argv);
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    if spawn_wait(argv, out, err, 5000) != 0 { expect(false, "list processes"); return; }
    if kpm::contains_text(out, mark) {
        write_stderr(out);
        expect(false, "leftover kpm daemon");
    }
}

fn check_e2e() {
    if !build_kpm() { return; }
    scene_port();
    scene_offline();
    scene_token();
    scene_echo();
    scene_deps();
    scene_deps_fail();
    scene_restart();
    scene_flap();
    scene_hold();
    scene_hooks();
    scene_reload();
    scene_config_transactions();
    scene_concurrent_root();
    scene_instance_plan();
    scene_log_history();
    scene_import_values();
    scene_live_schedule();
    scene_binary_log();
    scene_control_progress();
    scene_down();
    scene_shutdown_deadline();
    scene_user();
    scene_cron();
    scene_sock();
    scene_ota();
    scene_bg();
    stop_daemon();
    reap_detached();
    kill_https();
    scene_sweep();
}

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

fn main() {
    if !create_test_dir() {
        write_stderr("cannot create isolated kpm test directory\n");
        exit(1);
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
    if fails == 0 { check_e2e(); }
    else { kpm::engine_reset(); }
    stop_daemon();
    clean_test_dir();
    if fails == 0 {
        write_stdout("ok\n");
        flush_stdout();
        exit(0);
    }
    write_stderr(str(fails, " failed\n"));
    flush_stderr();
    exit(1);
}
