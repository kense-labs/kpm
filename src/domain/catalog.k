// Desired program inventory, dependency ordering, and topology validation.

import std;
import dictionary;
import shared.text;
import domain.program;
import domain.schedule;

namespace kpm;

let MAX_INSTANCES: i64 = 4096;

var programs: Program[>..<] = [];
var hooks: Hook[>..<] = [];
var program_index: dictionary<u64, i64> = dictionary<u64, i64> {};

fn find_program(name: u8[:]) -> i64 {
    let hit = dict_probe(program_index, hash(name));
    if hit >= 0 {
        let i = program_index.slots[hit].val;
        if i < programs.len && !programs[i].removed && str_eq(programs[i].name, name) { return i; }
    }
    for i in programs.len {
        if !programs[i].removed && str_eq(programs[i].name, name) { return i; }
    }
    return -1;
}

fn rebuild_program_index() {
    clear(program_index);
    for i in programs.len {
        if !programs[i].removed { insert(program_index, hash(str_get(programs[i].name)), i); }
    }
}

fn count_live_programs() -> i64 {
    var n = 0;
    for i in programs.len { if !programs[i].removed { n += 1; } }
    return n;
}

fn validate_programs(err: u8[>..]&) -> bool {
    if !validate_program_fields(err) { return false; }
    var seeds: i64[>..<] = [];
    collect_seeds("all", seeds);
    var order: i64[>..<] = [];
    if !order_programs(seeds, false, order, err) { return false; }

    let mark = text.len;
    defer text.resize(mark);
    var names: dictionary<u8[..128], bool> = dictionary<u8[..128], bool> {};
    for pi in order {
        let total = programs[pi].numprocs;
        for num in total {
            var name = Str {};
            render_proc_name(programs[pi], num, total, name);
            if !valid_name(str_get(name)) {
                err.append(str("invalid process name for ", str_get(programs[pi].name)));
                return false;
            }
            let owner = find_program(str_get(name));
            if owner >= 0 && owner != pi {
                err.append(str("process name conflicts with program ", str_get(name)));
                return false;
            }
            var key: u8[..128] = [];
            key.append(str_get(name));
            if !insert(names, key, true) {
                err.append(str("duplicate process name ", str_get(name)));
                return false;
            }
        }
    }
    return true;
}

fn validate_program_fields(err: u8[>..]&) -> bool {
    var instances = 0;
    for i in programs.len {
        if programs[i].removed { continue; }
        if !valid_name(str_get(programs[i].name)) {
            err.clear();
            err.append(str("invalid program name '", str_get(programs[i].name), "'"));
            return false;
        }
        if programs[i].command.n == 0 {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " has no command"));
            return false;
        }
        if programs[i].numprocs < 1 || programs[i].numprocs > 64 {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " numprocs must be 1..64"));
            return false;
        }
        instances += programs[i].numprocs;
        if instances > MAX_INSTANCES {
            err.append(str("configuration exceeds ", MAX_INSTANCES, " process instances"));
            return false;
        }
        if programs[i].nexit < 1 || programs[i].nexit > 8 {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " needs 1..8 exitcodes"));
            return false;
        }
        if programs[i].startsecs < 0 || programs[i].stopsecs < 0 || programs[i].backoff_ms < 0 ||
           programs[i].every_secs < 0 || programs[i].health_every < 0 || programs[i].retry_limit < 0 {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " has a negative timing field"));
            return false;
        }
        if programs[i].startsecs > 86400 || programs[i].stopsecs > 86400 || programs[i].backoff_ms > 86400000 ||
           programs[i].every_secs > 31536000 || programs[i].health_every > 31536000 {
            err.append(str("timing field out of range for ", str_get(programs[i].name)));
            return false;
        }
        if programs[i].cron.n > 0 && !cron_parse(str_get(programs[i].cron), programs[i].cron_spec) {
            err.clear();
            err.append(str("program ", str_get(programs[i].name), " has an invalid cron expression"));
            return false;
        }
        if find_program(str_get(programs[i].name)) != i {
            err.clear();
            err.append(str("duplicate program ", str_get(programs[i].name)));
            return false;
        }
    }
    for i in programs.len {
        if programs[i].removed { continue; }
        var d = 0;
        while d < programs[i].ndeps {
            var nm: u8[>..] = [];
            if !nth_cstr(str_get(programs[i].deps_nul), d, nm) || !valid_name(nm) || find_program(nm) < 0 {
                err.clear();
                err.append(str("program ", str_get(programs[i].name), " depends on unknown '", nm, "'"));
                return false;
            }
            d += 1;
        }
    }
    return true;
}

// 1 = seeds filled, 0 = name not found, -1 = empty target, -2 = unknown group.
fn collect_seeds(target: u8[:], seeds: i64[>..<]&) -> i64 {
    seeds.clear();
    if target.len == 0 { return -1; }
    if target == "all" {
        for i in programs.len { if !programs[i].removed { seeds.push(i); } }
        return 1;
    }
    if target[0] == '@' {
        let g = target[1..];
        for i in programs.len {
            if !programs[i].removed && str_eq(programs[i].group, g) { seeds.push(i); }
        }
        if seeds.len == 0 { return -2; }
        return 1;
    }
    let pi = find_program(target);
    if pi < 0 { return 0; }
    seeds.push(pi);
    return 1;
}

struct DependencyEdge {
    program: i64,
    dependency: i64,
    next_dependency: i64,
    next_dependent: i64,
}

fn program_before(a: i64, b: i64) -> bool {
    let first = programs[a].priority;
    let second = programs[b].priority;
    return first < second || (first == second && a < b);
}

// Grow the selected set in either direction, then order the induced graph.
fn order_programs(seeds: i64[:], downstream: bool, order: i64[>..<]&, err: u8[>..]&) -> bool {
    order.clear();
    err.clear();
    var dependencies: i64[>..<] = [];
    var dependents: i64[>..<] = [];
    var indegree: i64[>..<] = [];
    var selected: bool[>..<] = [];
    dependencies.resize(programs.len, -1);
    dependents.resize(programs.len, -1);
    indegree.resize(programs.len, 0);
    selected.resize(programs.len, false);
    var edges: DependencyEdge[>..<] = [];
    for pi in programs.len {
        if programs[pi].removed { continue; }
        let names = str_get(programs[pi].deps_nul);
        var cursor = 0;
        while cursor < names.len {
            let from = cursor;
            while cursor < names.len && names[cursor] != 0 { cursor += 1; }
            let name = names[from..cursor];
            let dep = find_program(name);
            if dep < 0 {
                err.append(str("unknown dependency ", name, " of ", str_get(programs[pi].name)));
                return false;
            }
            let at = edges.len;
            edges.push(DependencyEdge {
                program: pi, dependency: dep,
                next_dependency: dependencies[pi], next_dependent: dependents[dep]
            });
            dependencies[pi] = at;
            dependents[dep] = at;
            cursor += 1;
        }
    }

    var closure: i64[>..<] = [];
    for pi in seeds {
        if pi >= 0 && pi < programs.len && !programs[pi].removed && !selected[pi] {
            selected[pi] = true;
            closure.push(pi);
        }
    }
    var current = 0;
    while current < closure.len {
        let pi = closure[current];
        var at = if downstream { dependents[pi] } else { dependencies[pi] };
        while at >= 0 {
            let next = if downstream { edges[at].program } else { edges[at].dependency };
            if !selected[next] {
                selected[next] = true;
                closure.push(next);
            }
            at = if downstream { edges[at].next_dependent } else { edges[at].next_dependency };
        }
        current += 1;
    }

    var ready: i64[>..<] = [];
    for pi in closure {
        var at = dependencies[pi];
        while at >= 0 {
            if selected[edges[at].dependency] { indegree[pi] += 1; }
            at = edges[at].next_dependency;
        }
        if indegree[pi] == 0 { heap_push(ready, pi) { a, b => program_before(a, b) }; }
    }
    while ready.len > 0 {
        let pi = heap_pop(ready) { a, b => program_before(a, b) };
        order.push(pi);
        var at = dependents[pi];
        while at >= 0 {
            let child = edges[at].program;
            if selected[child] {
                indegree[child] -= 1;
                if indegree[child] == 0 { heap_push(ready, child) { a, b => program_before(a, b) }; }
            }
            at = edges[at].next_dependent;
        }
    }
    if order.len == closure.len { return true; }
    err.append("dependency cycle");
    return false;
}
