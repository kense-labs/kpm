// Program specifications, worker state labels, and execution policies.

import std;
import shared.text;
import domain.schedule;
import domain.restart;

namespace kpm;

let ST_STOPPED: i64 = 0;
let ST_STARTING: i64 = 1;
let ST_RUNNING: i64 = 2;
let ST_HEALTHY: i64 = 3;
let ST_STOPPING: i64 = 4;
let ST_BACKOFF: i64 = 5;
let ST_EXITED: i64 = 6;
let ST_FATAL: i64 = 7;

struct Program {
    id: i64 = 0,
    version: i64 = 1,
    name: Str = Str {},
    command: Str = Str {},
    args_nul: Str = Str {},
    nargs: i64 = 0,
    cwd: Str = Str {},
    env_nul: Str = Str {},
    autostart: bool = true,
    autorestart: i64 = POLICY_UNEXPECTED,
    exitcodes: i64[8] = [0; 8],
    nexit: i64 = 1,
    startsecs: i64 = 1,
    stopsecs: i64 = 5,
    numprocs: i64 = 1,
    process_name: Str = Str {},
    group: Str = Str {},
    deps_nul: Str = Str {},
    ndeps: i64 = 0,
    retry_limit: i64 = 0,
    pre_start: Str = Str {},
    post_start: Str = Str {},
    post_stop: Str = Str {},
    every_secs: i64 = 0,
    health_cmd: Str = Str {},
    health_every: i64 = 5,
    backoff_ms: i64 = 1000,
    priority: i64 = 999,
    stdout_logfile: Str = Str {},
    user_name: Str = Str {},
    cron: Str = Str {},
    cron_spec: CronSpec = CronSpec {},
    removed: bool = false,
}

struct Hook {
    command: Str = Str {},
    events_nul: Str = Str {},
    events_n: i64 = 0,
    programs_nul: Str = Str {},
    programs_n: i64 = 0,
    timeout_ms: i64 = 5000,
}

fn state_name(s: i64) -> const u8[:] {
    if s == ST_STOPPED { return "STOPPED"; }
    if s == ST_STARTING { return "STARTING"; }
    if s == ST_RUNNING { return "RUNNING"; }
    if s == ST_HEALTHY { return "HEALTHY"; }
    if s == ST_STOPPING { return "STOPPING"; }
    if s == ST_BACKOFF { return "BACKOFF"; }
    if s == ST_EXITED { return "EXITED"; }
    if s == ST_FATAL { return "FATAL"; }
    return "UNKNOWN";
}

fn blank_program() -> Program { return Program {}; }

fn valid_name(s: u8[:]) -> bool {
    if s.len == 0 || s.len > 128 { return false; }
    if s == "all" { return false; }
    for i in s.len {
        let c = s[i];
        let ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.';
        if !ok { return false; }
    }
    return true;
}

fn copy_program(dst: Program&, src: Program&) {
    dst.id = src.id;
    dst.version = src.version;
    dst.name = src.name;
    dst.command = src.command;
    dst.args_nul = src.args_nul;
    dst.nargs = src.nargs;
    dst.cwd = src.cwd;
    dst.env_nul = src.env_nul;
    dst.autostart = src.autostart;
    dst.autorestart = src.autorestart;
    for i in 8 { dst.exitcodes[i] = src.exitcodes[i]; }
    dst.nexit = src.nexit;
    dst.startsecs = src.startsecs;
    dst.stopsecs = src.stopsecs;
    dst.numprocs = src.numprocs;
    dst.process_name = src.process_name;
    dst.group = src.group;
    dst.deps_nul = src.deps_nul;
    dst.ndeps = src.ndeps;
    dst.retry_limit = src.retry_limit;
    dst.pre_start = src.pre_start;
    dst.post_start = src.post_start;
    dst.post_stop = src.post_stop;
    dst.every_secs = src.every_secs;
    dst.health_cmd = src.health_cmd;
    dst.health_every = src.health_every;
    dst.backoff_ms = src.backoff_ms;
    dst.priority = src.priority;
    dst.stdout_logfile = src.stdout_logfile;
    dst.user_name = src.user_name;
    dst.cron = src.cron;
    dst.cron_spec = src.cron_spec;
    dst.removed = src.removed;
}

fn render_proc_name(spec: Program&, num: i64, total: i64, out: Str&) {
    if spec.process_name.n == 0 {
        var built: u8[>..] = [];
        built.append(str_get(spec.name));
        if total > 1 {
            built.push('-');
            built.append(str(num));
        }
        str_set(out, built);
        return;
    }
    expand_name(str_get(spec.process_name), str_get(spec.name), num, total, str_get(spec.group), out);
}

// Replace {name} {num} {total} {group}.
fn expand_name(tmpl: u8[:], name: u8[:], num: i64, total: i64, group: u8[:], out: Str&) {
    var a: u8[>..] = [];
    var b: u8[>..] = [];
    a.append(tmpl);
    format_replaced(b, a, "{name}", name);
    let num_s = str(num);
    a.clear();
    format_replaced(a, b, "{num}", num_s);
    let total_s = str(total);
    b.clear();
    format_replaced(b, a, "{total}", total_s);
    a.clear();
    format_replaced(a, b, "{group}", group);
    str_set(out, a);
}
