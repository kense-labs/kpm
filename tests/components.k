// Domain and component checks for the KPM supervisor.

import std;
import os;
import .assertions;
import kpm_core.domain.catalog;
import kpm_core.domain.restart;
import kpm_core.domain.schedule;
import kpm_core.infrastructure.config.repository;
import kpm_core.infrastructure.config.supervisor_ini;
import kpm_core.infrastructure.logs.store;
import kpm_core.infrastructure.ota;
import kpm_core.application.supervisor;
import kpm_core.application.lifecycle;
import kpm_core.adapters.control.server;
import kpm_core.adapters.control.sha1;

namespace kpm_test;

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
    var history = kpm::RestartHistory {};
    expect(!kpm::record_restart_attempt(history, 100, 10, 2), "first restart is below the threshold");
    expect(kpm::record_restart_attempt(history, 110, 10, 2), "restart exactly on the window boundary counts");
    expect(!kpm::record_restart_attempt(history, 121, 10, 2), "expired restarts leave the window");
    expect(!kpm::record_restart_attempt(history, 122, 10, 0), "threshold zero disables flapping detection");
    expect(kpm::restart_backoff_ms(1000, 1) == 1000 && kpm::restart_backoff_ms(1000, 9) == 16000,
           "restart backoff grows for the first five attempts");
    expect(kpm::restart_backoff_ms(5000, 9) == 30000, "restart backoff is capped at 30 seconds");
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

fn check_log_ring() {
    kpm::reset_log_storage();
    defer kpm::reset_log_storage();
    var log = kpm::WorkerLog {};
    var missing: u8[>..] = [];
    kpm::path_join(missing, test_dir, "no-log-file");
    kpm::str_set(log.path, missing);
    var first: u8[32767] = [65; 32767];
    var crossing: u8[4] = [66, 67, 68, 69];
    kpm::buffer_log(log, first);
    kpm::buffer_log(log, crossing);
    var tail: u8[>..] = [];
    expect(kpm::read_worker_tail(log, 1, 6, tail) && tail == "AABCDE",
           "in-memory log tail preserves byte order across a wrap");

    var longer: u8[32771] = [80; 32771];
    longer[2] = 'X';
    longer[3] = 'Y';
    longer[32770] = 'Z';
    kpm::buffer_log(log, longer);
    expect(kpm::read_worker_tail(log, 1, kpm::LOG_RING_SIZE, tail) &&
           tail.len == kpm::LOG_RING_SIZE && tail[0] == 'Y' && tail[1] == 'P' &&
           tail[tail.len - 1] == 'Z', "in-memory log tail keeps the suffix of an oversized chunk");
}

fn check_overdue_control_wait() {
    var waiting = kpm::LaunchWait {};
    kpm::wait_control(-1, 0, -1, waiting);
    expect(waiting.process_ready, "overdue control waits check the process event queue on the next pass");
    kpm::wait_control(-1, -1, -1, waiting);
    expect(!waiting.process_ready, "overdue control waits clear the event flag on the polling backend");
}
