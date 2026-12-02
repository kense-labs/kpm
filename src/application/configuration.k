// Apply desired configuration and reconcile the daemon's live catalog.

import std;
import dictionary;
import shared.text;
import domain.catalog;
import application.supervisor;
import infrastructure.config.repository;
import infrastructure.logs.store;
import infrastructure.logs.websocket;

namespace kpm;

fn reload_config(err: u8[>..]&) -> bool {
    var body: u8[>..] = [];
    if !read_config_file(body, err) { return false; }
    if cfg_source_loaded && cfg_source[..] == body[..] { return true; }
    var previous: Program[>..<] = [];
    var previous_hooks: Hook[>..<] = [];
    for pi in programs.len { previous.push(programs[pi]); }
    for hi in hooks.len { previous_hooks.push(hooks[hi]); }
    var host: u8[>..] = [];
    var token: u8[>..] = [];
    var log_dir: u8[>..] = [];
    var source: u8[>..] = [];
    host.append(cfg_host);
    token.append(cfg_token);
    log_dir.append(cfg_log_dir);
    source.append(cfg_source);
    let source_loaded = cfg_source_loaded;
    let port = cfg_port;
    let bound_port = listen_port;
    let shutdown = cfg_shutdown;
    let flap_window = cfg_flap_window;
    let flap_threshold = cfg_flap_threshold;
    let arena_mark = text.len;
    reset_config(true);
    var ok = parse_config_text(body, err);
    if ok && (cfg_host[..] != host[..] || cfg_port != port) {
        buf_set(err, "listen address changed; restart the daemon to apply");
        ok = false;
    }
    if ok && !loopback_host(cfg_host) && cfg_token.len == 0 {
        buf_set(err, "a token is required for non-loopback control");
        ok = false;
    }
    listen_port = bound_port;
    if !ok {
        programs.clear();
        for pi in previous.len { programs.push(previous[pi]); }
        rebuild_program_index();
        hooks.clear();
        for hi in previous_hooks.len { hooks.push(previous_hooks[hi]); }
        text.resize(arena_mark);
        buf_set(cfg_host, host);
        buf_set(cfg_token, token);
        buf_set(cfg_log_dir, log_dir);
        buf_set(cfg_source, source);
        cfg_source_loaded = source_loaded;
        cfg_port = port;
        cfg_shutdown = shutdown;
        cfg_flap_window = flap_window;
        cfg_flap_threshold = flap_threshold;
        return false;
    }
    for old in previous.len {
        let pi = find_program(str_get(previous[old].name));
        if pi < 0 || previous[old].removed { continue; }
        programs[pi].id = previous[old].id;
        programs[pi].version = previous[old].version + 1;
    }
    for wi in workers.len {
        let old = workers[wi].prog;
        workers[wi].prog = if old >= 0 && old < previous.len {
            find_program(str_get(previous[old].name))
        } else { -1 };
    }
    compact_config();
    materialize_stopped();
    arm_intervals();
    return true;
}

fn compact_config() {
    var next: Program[>..<] = [];
    var map: i64[>..<] = [];
    for i in programs.len {
        if programs[i].removed {
            var live = false;
            for wi in workers.len {
                if workers[wi].prog == i && workers[wi].proc_id > 0 { live = true; break; }
            }
            if !live { map.push(-1); continue; }
        }
        map.push(next.len);
        next.push(blank_program());
        copy_program(next[next.len - 1], programs[i]);
    }
    for wi in workers.len {
        if workers[wi].removed || workers[wi].prog < 0 || workers[wi].prog >= map.len || map[workers[wi].prog] < 0 {
            workers[wi].removed = true;
        } else {
            workers[wi].prog = map[workers[wi].prog];
        }
    }
    programs.clear();
    for i in next.len {
        programs.push(blank_program());
        copy_program(programs[programs.len - 1], next[i]);
    }
    var kept: Worker[>..<] = [];
    for wi in workers.len {
        if workers[wi].removed && workers[wi].proc_id <= 0 {
            release_log(workers[wi].log);
            continue;
        }
        kept.push(workers[wi]);
    }
    workers.clear();
    for i in kept.len { workers.push(kept[i]); }
    rebuild_program_index();
    rebuild_worker_index();
    prune_log_subs();
}

fn relocate_text(value: Str&, packed: u8[>..]&, moved: dictionary<u64, i64>&) {
    if value.n == 0 { return; }
    let key = ((value.at as u64) << 32) | (value.n as u64);
    let hit = dict_probe(moved, key);
    if hit >= 0 {
        value.at = moved.slots[hit].val;
        return;
    }
    let original = str_get(value);
    value.at = packed.len;
    packed.append(original);
    insert(moved, key, value.at);
}

fn relocate_program(p: Program&, packed: u8[>..]&, moved: dictionary<u64, i64>&) {
    relocate_text(p.name, packed, moved);
    relocate_text(p.command, packed, moved);
    relocate_text(p.args_nul, packed, moved);
    relocate_text(p.cwd, packed, moved);
    relocate_text(p.env_nul, packed, moved);
    relocate_text(p.process_name, packed, moved);
    relocate_text(p.group, packed, moved);
    relocate_text(p.deps_nul, packed, moved);
    relocate_text(p.pre_start, packed, moved);
    relocate_text(p.post_start, packed, moved);
    relocate_text(p.post_stop, packed, moved);
    relocate_text(p.health_cmd, packed, moved);
    relocate_text(p.stdout_logfile, packed, moved);
    relocate_text(p.user_name, packed, moved);
    relocate_text(p.cron, packed, moved);
}

fn collect_config_text() {
    if text.len < text_collection_at { return; }
    var packed: u8[>..] = [];
    var moved: dictionary<u64, i64> = dictionary<u64, i64> {};
    for pi in programs.len { relocate_program(programs[pi], packed, moved); }
    for hi in hooks.len {
        relocate_text(hooks[hi].command, packed, moved);
        relocate_text(hooks[hi].events_nul, packed, moved);
        relocate_text(hooks[hi].programs_nul, packed, moved);
    }
    for wi in workers.len {
        relocate_program(workers[wi].spec, packed, moved);
        relocate_text(workers[wi].name, packed, moved);
        relocate_text(workers[wi].log.path, packed, moved);
    }
    text.clear();
    text.append(packed);
    text_collection_at = max(2097152, packed.len * 2 + 1048576);
    trim_memory();
}
