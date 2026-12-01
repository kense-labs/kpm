// Exercise kpm without joining the repo `k test` suite (that suite only
// collects *_test.k / test_*.k). Run: k run kpm/check.k

import std;
import os;
import .engine;

var fails: i64 = 0;
var daemon_id: i64 = -1;

fn expect(ok: bool, msg: u8[:]) {
    if ok { return; }
    fails += 1;
    write_stderr("FAIL ");
    write_stderr(msg);
    write_stderr("\n");
    flush_stderr();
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
    cfg.append("{\"programs\":[");
    cfg.append("{\"name\":\"web\",\"command\":\"/bin/echo\",\"priority\":10,\"depends_on\":[\"db\"]},");
    cfg.append("{\"name\":\"db\",\"command\":\"/bin/echo\",\"priority\":1}");
    cfg.append("]}");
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
    cfg.append("{\"programs\":[");
    cfg.append("{\"name\":\"a\",\"command\":\"/bin/echo\",\"depends_on\":[\"b\"]},");
    cfg.append("{\"name\":\"b\",\"command\":\"/bin/echo\",\"depends_on\":[\"a\"]}");
    cfg.append("]}");
    expect(kpm::load_config_text(cfg, err), "load cycle");
    seeds.clear();
    kpm::collect_seeds("all", seeds);
    order.clear();
    expect(!kpm::order_programs(seeds, false, order, err), "cycle fails");
    expect(kpm::contains_text(err, "cycle"), "cycle message");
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
    var tmp: u8[>..] = [];
    temp_dir(tmp);
    out.clear();
    out.append(tmp);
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
    if daemon_id <= 0 { return; }
    proc_kill(daemon_id, 15);
    sleep_ms(150);
    proc_kill(daemon_id, 9);
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    drain_id(daemon_id, out, err);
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

fn check_daemon() {
    var root: u8[>..] = [];
    fresh_root(root);
    kpm::cfg_port = 0;
    kpm::listen_port = 0;
    kpm::buf_set(kpm::cfg_token, "secret");
    kpm::buf_set(kpm::cfg_host, "127.0.0.1");
    expect(kpm::save_config(), "write daemon config");

    var bin: u8[>..] = [];
    if env("KPM_BIN", bin) && file_exists(bin) {
    } else {
        bin.clear();
        var kbin: u8[>..] = [];
        if !find_compiler(kbin) { expect(false, "find k compiler"); return; }
        var src: u8[>..] = [];
        if !kpm_source(src) { expect(false, "find kpm.k"); return; }
        var tmp: u8[>..] = [];
        temp_dir(tmp);
        bin.append(tmp);
        if bin.len == 0 || bin[bin.len - 1] != '/' { bin.push('/'); }
        bin.append("kpm-bin-");
        bin.append(str(getpid()));
        var argv: u8[>..] = [];
        arg_add(argv, kbin);
        arg_add(argv, "build");
        arg_add(argv, "--offline");
        arg_add(argv, "-O1");
        arg_add(argv, "-o");
        arg_add(argv, bin);
        arg_add(argv, src);
        kpm::finish_argv(argv);
        var bout: u8[>..] = [];
        var berr: u8[>..] = [];
        let bst = spawn_wait(argv, bout, berr, 180000);
        if bst != 0 || !file_exists(bin) {
            write_stderr(bout);
            write_stderr(berr);
            expect(false, "build kpm");
            return;
        }
    }

    var argv: u8[>..] = [];
    arg_add(argv, bin);
    arg_add(argv, "--root");
    arg_add(argv, root);
    arg_add(argv, "daemon");
    kpm::finish_argv(argv);
    daemon_id = proc_spawn_ex(argv, "", "", true, "", true, true);
    expect(daemon_id > 0, "spawn daemon");
    if daemon_id <= 0 { return; }
    var dout: u8[>..] = [];
    var derr: u8[>..] = [];
    var port: i64 = 0;
    let began = clock_ns();
    var dead = false;
    while clock_ns() - began < 30000000000 {
        let mask = proc_poll(daemon_id, 30);
        drain_id(daemon_id, dout, derr);
        if (mask & 4) != 0 { dead = true; break; }
        var path: u8[>..] = [];
        kpm::run_path("port", path);
        var body: u8[>..] = [];
        if read_file(path, body) {
            let p, ok = kpm::parse_i64(trim(body));
            if ok && p > 0 { port = p; break; }
        }
    }
    if dead || port <= 0 {
        write_stderr(dout);
        write_stderr(derr);
        expect(false, "daemon published a port");
        stop_daemon();
        return;
    }

    argv.clear();
    arg_add(argv, bin);
    arg_add(argv, "--root");
    arg_add(argv, root);
    arg_add(argv, "--token");
    arg_add(argv, "nope");
    arg_add(argv, "--json");
    arg_add(argv, "list");
    kpm::finish_argv(argv);
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    let bad = spawn_wait(argv, out, err, 10000);
    expect(bad != 0, "wrong token is rejected");
    expect(kpm::contains_text(out, "unauthorized") || kpm::contains_text(err, "unauthorized"), "unauthorized text");

    argv.clear();
    arg_add(argv, bin);
    arg_add(argv, "--root");
    arg_add(argv, root);
    arg_add(argv, "--token");
    arg_add(argv, "secret");
    arg_add(argv, "--json");
    arg_add(argv, "status");
    kpm::finish_argv(argv);
    out.clear();
    err.clear();
    let st = spawn_wait(argv, out, err, 10000);
    if st != 0 { write_stderr(out); write_stderr(err); }
    expect(st == 0 && kpm::contains_text(out, "\"ok\":true"), "status ok");
    expect(kpm::contains_text(out, "0.1.0"), "status version");

    argv.clear();
    arg_add(argv, bin);
    arg_add(argv, "--root");
    arg_add(argv, root);
    arg_add(argv, "--token");
    arg_add(argv, "secret");
    arg_add(argv, "add");
    arg_add(argv, "--name");
    arg_add(argv, "hello");
    arg_add(argv, "--startsecs");
    arg_add(argv, "0");
    arg_add(argv, "--no-autostart");
    arg_add(argv, "--");
    arg_add(argv, "/bin/echo");
    arg_add(argv, "hello-kpm");
    kpm::finish_argv(argv);
    out.clear();
    err.clear();
    let added = spawn_wait(argv, out, err, 10000);
    if added != 0 { write_stderr(out); write_stderr(err); }
    expect(added == 0, "add hello");

    argv.clear();
    arg_add(argv, bin);
    arg_add(argv, "--root");
    arg_add(argv, root);
    arg_add(argv, "--token");
    arg_add(argv, "secret");
    arg_add(argv, "start");
    arg_add(argv, "hello");
    kpm::finish_argv(argv);
    out.clear();
    err.clear();
    let ran = spawn_wait(argv, out, err, 10000);
    if ran != 0 { write_stderr(out); write_stderr(err); }
    expect(ran == 0, "start hello");

    argv.clear();
    arg_add(argv, bin);
    arg_add(argv, "--root");
    arg_add(argv, root);
    arg_add(argv, "--token");
    arg_add(argv, "secret");
    arg_add(argv, "--json");
    arg_add(argv, "logs");
    arg_add(argv, "hello");
    kpm::finish_argv(argv);
    out.clear();
    err.clear();
    let logged = spawn_wait(argv, out, err, 10000);
    if logged != 0 || !kpm::contains_text(out, "hello-kpm") {
        write_stderr(out);
        write_stderr(err);
    }
    expect(logged == 0 && kpm::contains_text(out, "hello-kpm"), "logs contain hello-kpm");

    argv.clear();
    arg_add(argv, bin);
    arg_add(argv, "--root");
    arg_add(argv, root);
    arg_add(argv, "--token");
    arg_add(argv, "secret");
    arg_add(argv, "stop");
    arg_add(argv, "hello");
    kpm::finish_argv(argv);
    out.clear();
    err.clear();
    let stopped = spawn_wait(argv, out, err, 10000);
    if stopped != 0 { write_stderr(out); write_stderr(err); }
    expect(stopped == 0, "stop hello");

    argv.clear();
    arg_add(argv, bin);
    arg_add(argv, "--root");
    arg_add(argv, root);
    arg_add(argv, "--token");
    arg_add(argv, "secret");
    arg_add(argv, "shutdown");
    kpm::finish_argv(argv);
    out.clear();
    err.clear();
    let shut = spawn_wait(argv, out, err, 10000);
    if shut != 0 { write_stderr(out); write_stderr(err); }
    expect(shut == 0, "shutdown");

    let wait_start = clock_ns();
    var gone = false;
    while clock_ns() - wait_start < 5000000000 {
        let mask = proc_poll(daemon_id, 30);
        drain_id(daemon_id, dout, derr);
        if (mask & 4) != 0 { gone = true; break; }
    }
    if !gone { stop_daemon(); expect(false, "daemon exited after shutdown"); return; }
    drain_id(daemon_id, dout, derr);
    proc_wait(daemon_id);
    proc_close(daemon_id);
    daemon_id = -1;
}

fn main() {
    check_policy();
    check_template();
    check_order();
    check_ini();
    check_engine();
    if fails == 0 { check_daemon(); }
    else { kpm::engine_reset(); }
    if fails == 0 {
        write_stdout("ok\n");
        flush_stdout();
        exit(0);
    }
    write_stderr(str(fails, " failed\n"));
    flush_stderr();
    exit(1);
}
