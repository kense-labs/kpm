#!/usr/bin/env python3
"""Compare kpm and OxMgr v0.6.0 on matching worker and native roster workloads."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import platform
import shlex
import signal
import socket
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event
from time import monotonic, sleep
from typing import NamedTuple


WORKER = """\
import os
from pathlib import Path
import sys
import time

name, output, folder = sys.argv[1:]
pid = os.getpid()
marker = Path(folder, name)
staged = marker.with_suffix(f".{pid}")
staged.write_text(str(pid))
staged.replace(marker)
if output == "idle":
    while True:
        time.sleep(3600)
for sequence in range(1_000_000_000):
    prefix = f"{name} {pid} {sequence:09} ".encode()
    os.write(1, prefix.ljust(199, b"x") + b"\\n")
    time.sleep(0.02)
"""


class Reply(NamedTuple):
    rows: list
    milliseconds: float
    size: int


class Manager:
    def __init__(self, kind, binary, root, names, writers, restart_delay, shutdown_timeout):
        self.kind = kind
        self.binary = binary
        self.root = root
        self.names = names
        self.writers = set(names[:writers])
        self.restart_delay = restart_delay
        self.shutdown_timeout = shutdown_timeout
        self.port = None
        self.daemon = None
        self.processes = set()
        self.started_pids = {}
        self.env = os.environ.copy()
        for name in (
            "KPM_ROOT", "KPM_RUNAS", "KPM_DETACH",
            "OXMGR_HOME", "OXMGR_DAEMON_ADDR", "OXMGR_API_ADDR", "OXMGR_DASHBOARD",
            "OXMGR_LOG_MAX_SIZE_MB", "OXMGR_LOG_MAX_FILES", "OXMGR_LOG_MAX_DAYS",
        ):
            self.env.pop(name, None)
        self.env["NO_COLOR"] = "1"
        self.root.joinpath("ready").mkdir()
        self.root.joinpath("logs").mkdir()
        self.root.joinpath("child.py").write_text(WORKER)
        self.write_config()

    def child_args(self, name):
        return [
            str(self.root / "child.py"), name,
            "stdout" if name in self.writers else "idle",
            str(self.root / "ready"),
        ]

    def write_config(self):
        if self.kind == "kpm":
            blocks = ["server { port = 0 }"]
            for name in self.names:
                blocks.append(
                    f'program "{name}" {{\n'
                    f'    command = {json.dumps(sys.executable)}\n'
                    f'    args = {json.dumps(self.child_args(name))}\n'
                    "    startsecs = 0\n"
                    "    stopsecs = 2\n"
                    f"    backoff_ms = {self.restart_delay * 1000}\n"
                    '    autorestart = "unexpected"\n'
                    "}"
                )
            self.config = self.root / "kpm.kcl"
        else:
            blocks = [
                'version = 1\n\n[defaults]\nrestart_policy = "on_failure"\n'
                f"stop_timeout_secs = 2\nrestart_delay_secs = {self.restart_delay}"
            ]
            for name in self.names:
                command = shlex.join([sys.executable, *self.child_args(name)])
                output = self.root / "logs" / (name + ".log")
                blocks.append(
                    f'[[apps]]\nname = "{name}"\ncommand = {json.dumps(command)}\n'
                    f'logs = {{combined = {json.dumps(str(output))}}}'
                )
            self.config = self.root / "oxfile.toml"
        self.config.write_text("\n\n".join(blocks) + "\n")

    def start(self):
        if self.kind == "kpm":
            argv = [self.binary, "--root", self.root, "daemon"]
        else:
            self.port = free_port()
            self.env.update(
                OXMGR_HOME=str(self.root / "state"),
                OXMGR_DAEMON_ADDR=f"127.0.0.1:{self.port}",
                OXMGR_API_ADDR="127.0.0.1:0",
                OXMGR_LOG_MAX_SIZE_MB="1",
                OXMGR_LOG_MAX_FILES="1",
            )
            argv = [self.binary, "daemon", "run"]
        started = monotonic()
        with self.root.joinpath("daemon.log").open("wb") as output:
            self.daemon = subprocess.Popen(
                argv, cwd=self.root, env=self.env, stdin=subprocess.DEVNULL,
                stdout=output, stderr=subprocess.STDOUT,
            )
        self.wait_endpoint()
        ready_socket = monotonic()
        if self.kind == "oxmgr":
            applied = subprocess.run(
                [self.binary, "apply", self.config], cwd=self.root, env=self.env,
                capture_output=True, timeout=90,
            )
            (self.root / "apply.log").write_bytes(applied.stdout + applied.stderr)
            if applied.returncode:
                raise RuntimeError(f"oxmgr apply exited {applied.returncode}: {applied.stderr[-800:]!r}")
        processes = self.wait_ready(self.names)
        ready = monotonic()
        self.processes.update(processes.values())
        self.started_pids = processes
        return {
            "socket_ready_s": round(ready_socket - started, 3),
            "workers_ready_s": round(ready - started, 3),
        }

    def wait_endpoint(self):
        expires = monotonic() + 20
        while monotonic() < expires:
            if self.daemon.poll() is not None:
                raise RuntimeError(f"daemon exited {self.daemon.returncode}")
            try:
                if self.kind == "kpm" and self.port is None:
                    self.port = int(self.root.joinpath("run", "port").read_text())
                self.request("list")
                return
            except (FileNotFoundError, OSError, ValueError, RuntimeError):
                sleep(0.02)
        raise RuntimeError("daemon did not publish a working endpoint")

    def request(self, operation, **payload):
        key = "cmd" if self.kind == "kpm" else "type"
        query = json.dumps({key: operation, **payload}).encode() + b"\n"
        started = monotonic()
        with socket.create_connection(("127.0.0.1", self.port), timeout=3) as stream:
            stream.sendall(query)
            with stream.makefile("rb") as channel:
                body = channel.readline(16 * 1024 * 1024)
                milliseconds = (monotonic() - started) * 1000
        if not body.endswith(b"\n"):
            raise RuntimeError("incomplete JSON response")
        value = json.loads(body)
        if value.get("ok") is not True:
            raise RuntimeError(f"{operation} failed: {value.get('message', value.get('error'))}")
        return value, milliseconds, len(body)

    def roster(self):
        value, milliseconds, size = self.request("list")
        try:
            if self.kind == "kpm":
                rows = [
                    (row["name"], row["pid"], row["state"] in {"RUNNING", "HEALTHY"})
                    for row in value["workers"]
                ]
                if any(row.get("log_write_errors", 0) for row in value["workers"]):
                    raise RuntimeError("kpm reported log write errors")
            else:
                rows = [
                    (row["name"], row["pid"], row["status"] == "running")
                    for row in value["processes"]
                ]
        except (KeyError, TypeError) as error:
            raise RuntimeError("unexpected native list response schema") from error
        return Reply(rows, milliseconds, size)

    def wait_ready(self, names, replaced=None):
        expires = monotonic() + (15 if replaced else 30)
        while monotonic() < expires:
            observed = {}
            for name, pid, active in self.roster().rows:
                if name not in names or not active or not pid:
                    continue
                if replaced and name == replaced[0] and pid == replaced[1]:
                    continue
                try:
                    marker = int(self.root.joinpath("ready", name).read_text())
                except (FileNotFoundError, ValueError):
                    continue
                if marker == pid and alive(pid):
                    observed[name] = pid
            if set(observed) == set(names):
                return observed
            sleep(0.015)
        raise RuntimeError(f"workers failed readiness: {sorted(set(names) - set(observed))}")

    def crash_worker(self, index):
        name = self.names[index % len(self.names)]
        pid = self.wait_ready([name])[name]
        self.processes.add(pid)
        started = monotonic()
        os.kill(pid, signal.SIGKILL)
        replacement = self.wait_ready([name], replaced=(name, pid))[name]
        self.processes.add(replacement)
        return {
            "worker": name, "old_pid": pid, "new_pid": replacement,
            "recovery_ms": round((monotonic() - started) * 1000, 2),
        }

    def log_state(self):
        missing = []
        retained = 0
        rotations = 0
        observed_lines = 0
        max_active_bytes = 0
        max_worker_bytes = 0
        invalid_lines = 0
        sequence_gaps = 0
        for name in sorted(self.writers):
            active_name = name + ".log"
            files = [path for path in self.root.joinpath("logs").glob(active_name + "*") if path.is_file()]
            files.sort(key=lambda path: -int(path.name[len(active_name) + 1:]) if path.name != active_name else 0)
            chunks = [path.read_bytes() for path in files]
            worker_bytes = sum(map(len, chunks))
            retained += worker_bytes
            max_worker_bytes = max(max_worker_bytes, worker_bytes)
            active_file = self.root.joinpath("logs", active_name)
            if active_file.is_file():
                max_active_bytes = max(max_active_bytes, active_file.stat().st_size)
            worker_rotations = sum(1 for path in files if path.name != active_name)
            rotations += worker_rotations
            records = b"".join(chunks).splitlines()
            seen = {}
            count = 0
            for line_index, line in enumerate(records):
                fields = line.split(b" ", 3)
                if len(line) != 199 or len(fields) != 4 or fields[0] != name.encode() or not all(
                    field.isdigit() for field in fields[1:3]
                ):
                    if worker_rotations == 0 or line_index != 0:
                        invalid_lines += 1
                    continue
                pid, sequence = map(int, fields[1:3])
                if pid in seen and sequence != seen[pid] + 1:
                    sequence_gaps += 1
                seen[pid] = sequence
                count += 1
            if not count:
                missing.append(name)
            observed_lines += count
        if missing:
            raise RuntimeError(f"missing worker output from {missing}")
        return {
            "writers_with_valid_logs": len(self.writers),
            "retained_bytes": retained,
            "rotated_files": rotations,
            "max_active_log_file_bytes": max_active_bytes,
            "max_worker_retained_bytes": max_worker_bytes,
            "valid_retained_lines": observed_lines,
            "invalid_retained_log_lines": invalid_lines,
            "retained_log_sequence_gaps": sequence_gaps,
        }

    def shutdown(self):
        if self.daemon is None:
            return {"shutdown_mode": "unstarted"}
        started = monotonic()
        cleanup_mode = "already exited"
        cleanup_error = None
        for entry in self.root.joinpath("ready").glob("*"):
            if "." not in entry.name:
                try:
                    self.processes.add(int(entry.read_text()))
                except (FileNotFoundError, ValueError):
                    pass
        if self.daemon.poll() is None:
            try:
                self.request("shutdown")
                cleanup_mode = "native shutdown"
            except (ValueError, OSError, RuntimeError) as error:
                cleanup_error = str(error)
                cleanup_mode = "SIGTERM after rejected request"
                self.daemon.terminate()
            try:
                self.daemon.wait(timeout=self.shutdown_timeout)
            except subprocess.TimeoutExpired:
                cleanup_mode = "SIGKILL after outer timeout"
                self.daemon.kill()
                self.daemon.wait(timeout=5)
        measured = monotonic() - started
        leftovers = sorted(find_children(self.root / "child.py"))
        for pid in leftovers:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        if leftovers:
            deadline = monotonic() + 5
            while monotonic() < deadline and find_children(self.root / "child.py"):
                sleep(0.02)
        return {
            "shutdown_mode": cleanup_mode,
            "shutdown_request_error": cleanup_error,
            "shutdown_seconds": round(measured, 3),
            "shutdown_returncode": self.daemon.returncode,
            "orphan_pids": leftovers,
            "orphan_pids_after_cleanup": sorted(find_children(self.root / "child.py")) if leftovers else [],
            "known_worker_pids_alive_after_cleanup": sorted(pid for pid in self.processes if alive(pid)),
        }


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def find_children(child_script):
    result = subprocess.check_output(["ps", "-ww", "-o", "pid=,command=", "-A"], text=True)
    return [
        int(line.split(None, 1)[0]) for line in result.splitlines()
        if str(child_script) in line
    ]


def sample(pid):
    proc = Path("/proc") / str(pid)
    if proc.is_dir():
        fields = proc.joinpath("stat").read_text().rsplit(")", 1)[1].split()
        cpu = (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")
        return cpu, int(fields[21]) * os.sysconf("SC_PAGE_SIZE") // 1024
    time_text, rss = subprocess.check_output(
        ["ps", "-o", "time=,rss=", "-p", str(pid)], text=True,
    ).split()
    cpu = 0.0
    for unit in time_text.split(":"):
        cpu = cpu * 60 + float(unit)
    return cpu, int(rss)


def fd_count(pid):
    proc = Path("/proc") / str(pid) / "fd"
    if proc.is_dir():
        return len(list(proc.iterdir()))
    output = subprocess.check_output(["lsof", "-a", "-p", str(pid), "-Ff"])
    return sum(line[1:].isdigit() for line in output.splitlines() if line.startswith(b"f"))


def percentile(values, fraction):
    if values:
        return round(sorted(values)[math.ceil(len(values) * fraction) - 1], 2)
    return None


def progress(message):
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(f"{now} {message}", file=sys.stderr, flush=True)


def monitor(manager, options):
    stop = Event()
    fds_before = fd_count(manager.daemon.pid)
    cpu_start, rss_start = sample(manager.daemon.pid)
    start_time = monotonic() + 0.1
    end_time = start_time + options.seconds
    minimum_expected = set(manager.names)
    interval = 1 / options.hz

    def read_roster(index):
        deadline = start_time + index * interval / options.clients
        wire_latencies, decoded_latencies, dispatch_delays, sizes, errors = [], [], [], [], []
        while deadline < end_time:
            if stop.wait(max(0.0, deadline - monotonic())):
                break
            try:
                sent = monotonic()
                rows, latency, size = manager.roster()
                if len(rows) != len(minimum_expected) or {row[0] for row in rows} != minimum_expected:
                    raise RuntimeError("worker roster content changed")
                wire_latencies.append(latency)
                decoded_latencies.append((monotonic() - sent) * 1000)
                dispatch_delays.append((sent - deadline) * 1000)
                sizes.append(size)
            except (OSError, ValueError, RuntimeError) as error:
                errors.append(str(error))
            deadline += interval
        return wire_latencies, decoded_latencies, dispatch_delays, sizes, errors

    crashes = []
    rss_samples = [rss_start]
    next_crash = start_time + options.crash_every if options.crash_every else math.inf
    next_sample = start_time + min(2, max(0.25, options.seconds / 10))
    next_report = start_time + options.progress_every
    crash_periods = 0
    with ThreadPoolExecutor(max_workers=options.clients) as pool:
        clients = [pool.submit(read_roster, index) for index in range(options.clients)]
        try:
            while monotonic() < end_time:
                delay = max(0, min(next_crash, next_sample, end_time) - monotonic())
                if delay:
                    sleep(delay)
                now = monotonic()
                if next_crash <= now < end_time - 0.5:
                    crashes.append(manager.crash_worker(crash_periods))
                    crash_periods += 1
                    next_crash = start_time + (crash_periods + 1) * options.crash_every
                if next_sample <= now < end_time:
                    _, rss = sample(manager.daemon.pid)
                    rss_samples.append(rss)
                    next_sample = now + min(2, max(0.25, options.seconds / 10))
                if next_report <= now < end_time:
                    progress(
                        f"{manager.kind} load {now - start_time:.0f}/{options.seconds:g}s, "
                        f"{len(crashes)} injected crashes recovered, RSS {rss_samples[-1]} KiB"
                    )
                    next_report += options.progress_every
                if end_time - 0.5 <= now:
                    next_crash = math.inf
            responses = [client.result() for client in clients]
        finally:
            stop.set()
    measured = monotonic() - start_time
    cpu_end, rss_end = sample(manager.daemon.pid)
    rss_samples.append(rss_end)
    sleep(0.2)
    fds_after = fd_count(manager.daemon.pid)
    latencies = [number for reply in responses for number in reply[0]]
    decoded_latencies = [number for reply in responses for number in reply[1]]
    dispatch_delays = [number for reply in responses for number in reply[2]]
    sizes = [number for reply in responses for number in reply[3]]
    errors = Counter(error for reply in responses for error in reply[4])
    return {
        "measured_s": round(measured, 3),
        "roster_success_count": len(latencies),
        "roster_errors": dict(errors),
        "roster_p50_ms": percentile(latencies, 0.5),
        "roster_p95_ms": percentile(latencies, 0.95),
        "roster_p99_ms": percentile(latencies, 0.99),
        "roster_decoded_p95_ms": percentile(decoded_latencies, 0.95),
        "roster_decoded_p99_ms": percentile(decoded_latencies, 0.99),
        "roster_dispatch_delay_p95_ms": percentile(dispatch_delays, 0.95),
        "roster_reply_bytes_median": percentile(sizes, 0.5),
        "roster_request_rate": round(len(latencies) / measured, 2),
        "daemon_cpu_seconds": round(cpu_end - cpu_start, 3),
        "daemon_cpu_pct_of_one_core": round((cpu_end - cpu_start) / measured * 100, 2),
        "daemon_rss_initial_kib": rss_start,
        "daemon_rss_median_kib": percentile(rss_samples, 0.5),
        "daemon_rss_peak_kib": max(rss_samples),
        "daemon_rss_final_kib": rss_end,
        "daemon_fd_before": fds_before,
        "daemon_fd_after": fds_after,
        "crashes": crashes,
    }


def trial(label, kind, binary, options):
    names = [f"job-{index:03}" for index in range(options.workers)]
    with TemporaryDirectory(prefix="kpm-vs-ox-", dir="/tmp") as folder:
        root = Path(folder).resolve()
        manager = Manager(kind, binary, root, names, options.writers, options.restart_delay, options.shutdown_timeout)
        version = subprocess.check_output([binary, "--version"], text=True).strip()
        start = {}
        measurements = {}
        final_workers = {}
        diagnostics = {}
        phase_error = None
        progress(f"{label} is starting {len(names)} workers")
        try:
            start = manager.start()
            progress(f"{label} ready in {start['workers_ready_s']:.3f}s; starting {options.seconds:g}s load")
            measurements = monitor(manager, options)
            final_workers = manager.wait_ready(names)
            if kind == "kpm":
                status, _, _ = manager.request("status")
                diagnostics = {
                    name: status[name]
                    for name in ("tick_delay_p99_ms", "tick_delay_max_ms", "log_disk_errors",
                                 "log_queue_high_water_bytes", "log_queue_rejected_bytes", "process_events")
                    if name in status
                }
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            phase_error = str(error)
            if manager.daemon is not None:
                print(root.joinpath("daemon.log").read_text(errors="replace")[-8192:], file=sys.stderr)
        finally:
            progress(f"{label} is shutting down")
            shutdown = manager.shutdown()
        try:
            logs = manager.log_state()
        except (OSError, RuntimeError) as error:
            logs = {"log_error": str(error)}
        expected_pids = manager.started_pids.copy()
        for crash in measurements.get("crashes", []):
            expected_pids[crash["worker"]] = crash["new_pid"]
        unexpected = sorted(name for name, pid in final_workers.items() if expected_pids.get(name) != pid)
        result = {
            "manager": label, "version": version, "binary_sha256": sha256(binary.read_bytes()).hexdigest(),
            **start, **measurements, **diagnostics,
            "phase_error": phase_error,
            "workers_ready_after_load": len(final_workers),
            "unexpected_worker_pid_changes": unexpected,
            **shutdown, **logs,
        }
        expected_crashes = (
            math.ceil((options.seconds - 0.5) / options.crash_every) - 1
            if options.crash_every else 0
        )
        result["health_pass"] = bool(
            phase_error is None and final_workers and "log_error" not in logs
            and not unexpected and not logs["invalid_retained_log_lines"] and not logs["retained_log_sequence_gaps"]
            and not measurements["roster_errors"] and measurements["roster_success_count"]
            and measurements["daemon_fd_after"] <= measurements["daemon_fd_before"] + 4
            and len(measurements["crashes"]) == expected_crashes
            and shutdown["shutdown_mode"] == "native shutdown" and shutdown["shutdown_returncode"] == 0
            and not shutdown["orphan_pids"] and not shutdown["known_worker_pids_alive_after_cleanup"]
            and not diagnostics.get("log_disk_errors")
            and not diagnostics.get("log_queue_rejected_bytes")
            and (kind != "kpm" or logs["max_worker_retained_bytes"] <= 2 * 1024 * 1024)
        )
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kpm", required=True, type=Path)
    parser.add_argument("--oxmgr", required=True, type=Path)
    parser.add_argument("--candidate", type=Path)
    parser.add_argument("--order", default="kpm,oxmgr")
    parser.add_argument("--seconds", type=float, default=60)
    parser.add_argument("--workers", type=int, default=100)
    parser.add_argument("--writers", type=int, default=10)
    parser.add_argument("--clients", type=int, default=20)
    parser.add_argument("--hz", type=float, default=10)
    parser.add_argument("--crash-every", type=float, default=15)
    parser.add_argument("--restart-delay", type=int, default=0, help="Base restart delay in seconds for both managers")
    parser.add_argument("--shutdown-timeout", type=float, default=45)
    parser.add_argument("--progress-every", type=float, default=30)
    parser.add_argument("--output", type=Path)
    options = parser.parse_args()
    targets = {
        "kpm": ("kpm", options.kpm.resolve(strict=True)),
        "oxmgr": ("oxmgr", options.oxmgr.resolve(strict=True)),
    }
    if options.candidate:
        targets["candidate"] = ("kpm", options.candidate.resolve(strict=True))
    order = options.order.split(",")
    if (
        any(target not in targets for target in order)
        or not 1 <= options.writers <= options.workers
        or min(options.clients, options.hz, options.seconds, options.shutdown_timeout, options.progress_every) <= 0
        or min(options.crash_every, options.restart_delay) < 0
        or 0 < options.seconds - 0.5 <= options.crash_every
    ):
        parser.error("invalid workload or order")
    results = {
        "system": platform.platform(), "python": platform.python_version(),
        "harness_sha256": sha256(Path(__file__).read_bytes()).hexdigest(),
        "began_utc": datetime.now(timezone.utc).isoformat(),
        "parameters": {
            key: value for key, value in vars(options).items()
            if key not in {"kpm", "oxmgr", "candidate", "output"}
        },
        "trials": [],
    }
    for entry in order:
        result = trial(entry, *targets[entry], options)
        result["finished_utc"] = datetime.now(timezone.utc).isoformat()
        results["trials"].append(result)
        progress(f"{entry} {'passed' if result['health_pass'] else 'failed'} health checks")
        print(json.dumps(result, indent=2), flush=True)
        if options.output:
            options.output.write_text(json.dumps(results, indent=2) + "\n")
    return 0 if all(trial["health_pass"] for trial in results["trials"]) else 1


if __name__ == "__main__":
    sys.exit(main())
