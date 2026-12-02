// Restart policy and recent restart attempts for one worker.

import std;

namespace kpm;

let POLICY_UNEXPECTED: i64 = 0;
let POLICY_TRUE: i64 = 1;
let POLICY_FALSE: i64 = 2;

struct RestartHistory {
    times: i64[64] = [0; 64],
    count: i64 = 0,
}

fn restart_wanted(policy: i64, code: i64, codes: i64[:]) -> bool {
    if policy == POLICY_FALSE { return false; }
    if policy == POLICY_TRUE { return true; }
    for c in codes { if c == code { return false; } }
    return true;
}

fn record_restart_attempt(history: RestartHistory&, now: i64, window: i64, threshold: i64) -> bool {
    let slot = history.count % history.times.len;
    history.times[slot] = now;
    history.count += 1;
    var recent = 0;
    for past in history.times {
        if past != 0 && now - past <= window { recent += 1; }
    }
    return threshold > 0 && recent >= threshold;
}

fn restart_backoff_ms(base: i64, restarts: i64) -> i64 {
    var multiplier: i64 = 1;
    var step: i64 = 1;
    while step < restarts && step < 5 { multiplier *= 2; step += 1; }
    return max(0, min(30000, base * multiplier));
}
