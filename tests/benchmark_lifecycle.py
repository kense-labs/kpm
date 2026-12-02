#!/usr/bin/env python3
"""Measure kpm fresh-daemon starts and steady-state supervision on one host."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from hashlib import sha256
import json
import os
from pathlib import Path
import platform
import resource
import signal
import socket
from statistics import median
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import CLOCK_MONOTONIC, clock_gettime_ns, monotonic, sleep
from typing import NamedTuple

from compare_oxmgr import fd_count, find_children, percentile, sample


START_SHAPES = ("singletons", "replicas", "chain", "fanout")
RUNNING = {"RUNNING", "HEALTHY"}
WORKER = """\
import os
from pathlib import Path
from time import CLOCK_MONOTONIC, clock_gettime_ns, sleep

marker = Path(os.environ["KPM_PROCESS_NAME"])
stage = marker.with_suffix(".pending")
stage.write_text(f"{os.getpid()} {clock_gettime_ns(CLOCK_MONOTONIC)}\\n")
stage.replace(marker)
while True:
    sleep(3600)
"""


class Program(NamedTuple):
    name: str
    count: int = 1
    dependency: str = ""
    startsecs: int = 0


def startup_programs(shape):
    if shape == "replicas":
        return [Program(f"job-{n:03}", 25) for n in range(4)]
    names = [f"job-{n:03}" for n in range(100)]
    if shape == "chain":
        return [Program(name, dependency=names[i - 1] if i else "", startsecs=int(i == 0))
                for i, name in enumerate(names)]
    if shape == "fanout":
        return [Program(name, dependency=names[0] if i else "", startsecs=int(i == 0))
                for i, name in enumerate(names)]
    return [Program(name) for name in names]


def write_config(root, programs, command, args):
    blocks = ["server { port = 0 shutdown_timeout = 45 }"]
    for program in programs:
        fields = [
            f"command = {json.dumps(str(command))}",
            f"args = {json.dumps(list(map(str, args)))}",
            f"directory = {json.dumps(str(root / 'ready'))}",
            f"numprocs = {program.count}",
            f"startsecs = {program.startsecs}",
            "stopsecs = 2",
            'autorestart = "false"',
        ]
        if program.dependency:
            fields.append(f"depends_on = {json.dumps([program.dependency])}")
        blocks.append(f"program {json.dumps(program.name)} {{\n    " + "\n    ".join(fields) + "\n}")
    (root / "kpm.kcl").write_text("\n".join(blocks) + "\n", encoding="utf-8")


class Daemon:
    def __init__(self, binary, root, trace=False):
        self.binary = binary
        self.root = root
        self.port = None
        self.process = None
        self.started_ns = 0
        self.socket_ready_ms = 0
        self.trace = trace

    def request(self, cmd, timeout=3, **fields):
        packet = json.dumps({"cmd": cmd, **fields}).encode() + b"\n"
        with socket.create_connection(("127.0.0.1", self.port), timeout=timeout) as conn:
            conn.sendall(packet)
            with conn.makefile("rb") as reply:
                data = reply.readline(16 * 1024 * 1024)
        response = json.loads(data)
        if not data.endswith(b"\n") or not response.get("ok"):
            raise RuntimeError(f"{cmd} failed: {response!r}")
        return response

    def start(self):
        env = os.environ.copy()
        for key in ("KPM_ROOT", "KPM_RUNAS", "KPM_DETACH", "KPM_LIFECYCLE_TRACE"):
            env.pop(key, None)
        if self.trace:
            env["KPM_LIFECYCLE_TRACE"] = "1"
        with (self.root / "daemon.out").open("wb") as output:
            self.started_ns = clock_gettime_ns(CLOCK_MONOTONIC)
            self.process = subprocess.Popen(
                [self.binary, "--root", self.root, "daemon"], cwd=self.root, env=env,
                stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
            )
        expires = monotonic() + 45
        while monotonic() < expires:
            if self.process.poll() is not None:
                raise RuntimeError(f"daemon exited with {self.process.returncode}")
            try:
                self.port = int((self.root / "run" / "port").read_text())
                self.request("status")
            except (OSError, ValueError):
                sleep(0.005)
                continue
            self.socket_ready_ms = (clock_gettime_ns(CLOCK_MONOTONIC) - self.started_ns) / 1e6
            return
        raise RuntimeError("control endpoint did not become ready")

    def wait_workers(self, programs, markers):
        expected = {program.name: program.count for program in programs}
        dependencies = {program.name: program.dependency for program in programs if program.dependency}
        expires = monotonic() + 90
        while monotonic() < expires:
            if self.process.poll() is not None:
                raise RuntimeError(f"daemon exited with {self.process.returncode}")
            rows = self.request("list")["workers"]
            ready = [row for row in rows if row["state"] in RUNNING]
            counts = Counter(row["program"] for row in ready)
            for name, dependency in dependencies.items():
                if counts[name] and counts[dependency] != expected[dependency]:
                    raise RuntimeError(f"{name} ready before its dependency {dependency}")
            if any(row["state"] in {"FATAL", "EXITED", "BACKOFF"} for row in rows):
                raise RuntimeError(f"unexpected startup states: {Counter(row['state'] for row in rows)}")
            if len(rows) == sum(expected.values()) and counts == expected:
                acknowledged = markers(self.root / "ready", ready)
                if acknowledged is not None:
                    elapsed = (clock_gettime_ns(CLOCK_MONOTONIC) - self.started_ns) / 1e6
                    result = {"socket_ready_ms": round(self.socket_ready_ms, 2),
                              "workers_ready_ms": round(elapsed, 2), "workers": len(ready)}
                    if acknowledged:
                        result["first_worker_marker_ms"] = round((min(acknowledged) - self.started_ns) / 1e6, 2)
                        result["last_worker_marker_ms"] = round((max(acknowledged) - self.started_ns) / 1e6, 2)
                    return result
            sleep(0.005)
        raise RuntimeError(f"workers did not become ready: {counts!r}")

    def close(self, child_path):
        if self.process is None:
            return
        try:
            if self.process.poll() is None:
                if self.port is None:
                    raise RuntimeError("control endpoint was not available for shutdown")
                self.request("shutdown", timeout=47)
                if self.process.wait(timeout=5) != 0:
                    raise RuntimeError(f"daemon shutdown exited with {self.process.returncode}")
        finally:
            if self.process.poll() is None:
                self.process.kill()
                self.process.wait(timeout=5)
            leftovers = find_children(child_path)
            for pid in leftovers:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            if leftovers:
                raise RuntimeError(f"daemon did not clean up expected workers: {leftovers}")

    def lifecycle_events(self):
        events = []
        for line in (self.root / "daemon.out").read_text(errors="replace").splitlines():
            if not line.startswith("kpm-phase\t"):
                continue
            _, timestamp, phase, worker = line.split("\t", 3)
            events.append({"phase": phase, "worker": worker,
                           "since_daemon_spawn_ms": round((int(timestamp) - self.started_ns) / 1e6, 3)})
        return events


def python_markers(folder, rows):
    stamps = []
    for row in rows:
        try:
            pid, stamp = (folder / row["name"]).read_text().split()
        except (FileNotFoundError, ValueError):
            return None
        if int(pid) != row["pid"]:
            return None
        stamps.append(int(stamp))
    return stamps


def shell_markers(folder, rows):
    if not all((folder / f"{row['name']}.{row['pid']}").is_file() for row in rows):
        return None
    return []


@contextmanager
def trial(binary, trace=False):
    with TemporaryDirectory(prefix="kpm-bench-", dir="/tmp") as directory:
        root = Path(directory).resolve()
        (root / "ready").mkdir()
        child = root / "worker"
        daemon = Daemon(binary, root, trace)
        try:
            yield root, child, daemon
        except Exception:
            diagnostics = root / "daemon.out"
            if diagnostics.is_file():
                print(diagnostics.read_text(errors="replace")[-4096:], file=sys.stderr)
            raise
        finally:
            daemon.close(child)


def startup(binary, shape, trace):
    programs = startup_programs(shape)
    with trial(binary, trace) as (root, child, daemon):
        child.write_text(WORKER, encoding="utf-8")
        write_config(root, programs, sys.executable, [child])
        daemon.start()
        result = {"shape": shape, **daemon.wait_workers(programs, python_markers)}
        if trace:
            result["lifecycle_events"] = daemon.lifecycle_events()
        return result


def sample_phase(daemon, count, seconds, rate, clients):
    pid = daemon.process.pid
    fds_before = fd_count(pid)
    cpu_before, rss_before = sample(pid)
    start = monotonic() + 0.1
    offered = round(seconds * rate)

    def client(index):
        latency = []
        late = []
        errors = Counter()
        missed = 0
        for slot in range(index, offered, clients):
            due = start + slot / rate
            sleep(max(0, due - monotonic()))
            sent = monotonic()
            if sent - due > 1:
                missed += 1
                continue
            try:
                rows = daemon.request("list")["workers"]
                if len(rows) != count or any(row["state"] not in RUNNING for row in rows):
                    raise RuntimeError("unexpected workers in response")
            except (OSError, ValueError, RuntimeError) as error:
                errors[str(error)] += 1
                continue
            finished = monotonic()
            latency.append((finished - sent) * 1000)
            late.append((finished - due) * 1000)
        return latency, late, errors, missed

    if rate:
        with ThreadPoolExecutor(max_workers=clients) as pool:
            results = list(pool.map(client, range(clients)))
        latency = [value for batch, _, _, _ in results for value in batch]
        late = [value for _, batch, _, _ in results for value in batch]
        errors = sum((error for _, _, error, _ in results), Counter())
        missed = sum(value for _, _, _, value in results)
    else:
        latency, late, errors, missed = [], [], {}, 0
    sleep(max(0, start + seconds - monotonic()))
    measured = monotonic() - start
    cpu_after, rss_after = sample(pid)
    status = daemon.request("status")
    return {
        "seconds": round(measured, 3), "offered": offered, "completed": len(latency),
        "missed": missed, "errors": dict(errors),
        "response_p95_ms": percentile(latency, 0.95), "response_p99_ms": percentile(latency, 0.99),
        "scheduled_to_response_p99_ms": percentile(late, 0.99),
        "daemon_cpu_pct_one_core": round((cpu_after - cpu_before) * 100 / measured, 2),
        "daemon_rss_before_kib": rss_before, "daemon_rss_after_kib": rss_after,
        "daemon_fds_before": fds_before, "daemon_fds_after": fd_count(pid),
        "tick_delay_p99_ms": status["tick_delay_p99_ms"],
        "log_disk_errors": status["log_disk_errors"],
        "process_events": status.get("process_events"),
    }


def scale(binary, workers, args):
    programs = [Program(f"job-{i:03}", min(25, workers - i)) for i in range(0, workers, 25)]
    with trial(binary) as (root, child, daemon):
        child.symlink_to("/bin/sleep")
        write_config(root, programs, "/bin/sh", [
            "-c", ': > "$KPM_PROCESS_NAME.$$"; exec "$1" 3600', "sh", child,
        ])
        daemon.start()
        ready = daemon.wait_workers(programs, shell_markers)
        sleep(1)
        idle = sample_phase(daemon, workers, args.seconds, 0, args.clients)
        queried = sample_phase(daemon, workers, args.seconds, args.rate, args.clients)
        return {"workers": workers, "workers_ready_ms": ready["workers_ready_ms"],
                "idle": idle, "full_roster": queried}


def save(data, output, sample_result):
    data["trials"].append(sample_result)
    output.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(sample_result), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("mode", choices=("startup", "scale"))
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--shapes", nargs="+", choices=START_SHAPES, default=START_SHAPES)
    parser.add_argument("--repeat", type=int, default=5)
    parser.add_argument("--against", type=Path, help="interleave baseline and candidate startup runs")
    parser.add_argument("--trace", action="store_true", help="capture KPM lifecycle events in a separate startup run")
    parser.add_argument("--workers", nargs="+", type=int, default=(100, 400, 1000))
    parser.add_argument("--seconds", type=int, default=8)
    parser.add_argument("--rate", type=int, default=200)
    parser.add_argument("--clients", type=int, default=20)
    args = parser.parse_args()
    if min(args.repeat, args.seconds, args.rate, args.clients, *args.workers) < 1:
        parser.error("counts and durations must be positive")
    binary = args.binary.resolve(strict=True)
    if (args.trace or args.against) and args.mode != "startup":
        parser.error("--trace and --against apply to startup only")
    data = {"mode": args.mode, "platform": platform.platform(), "python": sys.version.split()[0],
            "trace_enabled": args.trace,
            "binary": str(binary), "binary_sha256": sha256(binary.read_bytes()).hexdigest(),
            "open_file_limit": resource.getrlimit(resource.RLIMIT_NOFILE), "trials": []}
    if args.mode == "startup":
        targets = (("baseline", binary),)
        if args.against:
            candidate = args.against.resolve(strict=True)
            data["candidate_binary"] = str(candidate)
            data["candidate_sha256"] = sha256(candidate.read_bytes()).hexdigest()
            targets += (("candidate", candidate),)
        for round_index in range(args.repeat):
            order = args.shapes if round_index % 2 == 0 else tuple(reversed(args.shapes))
            for shape in order:
                pair = targets if round_index % 2 == 0 else tuple(reversed(targets))
                for label, target in pair:
                    result = startup(target, shape, args.trace)
                    if args.against:
                        result["binary_role"] = label
                    save(data, args.output, result)
        medians = {label: {
            shape: median(item["workers_ready_ms"] for item in data["trials"]
                          if item.get("binary_role", "baseline") == label and item["shape"] == shape)
            for shape in args.shapes
        } for label, _ in targets}
        data["startup_median_ms"] = medians if args.against else medians["baseline"]
        args.output.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    else:
        data["options"] = {"seconds": args.seconds, "rate": args.rate, "clients": args.clients,
                           "process_poll_forced": os.environ.get("KPM_PROCESS_POLL") == "1"}
        for workers in args.workers:
            save(data, args.output, scale(binary, workers, args))


if __name__ == "__main__":
    main()
