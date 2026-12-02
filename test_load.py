#!/usr/bin/env python3
"""Run a repeatable local load and endurance test against a built kpm."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import math
from pathlib import Path
import shutil
import socket
import subprocess
import sys
from tempfile import TemporaryDirectory
import threading
import time


def request(port, cmd, **fields):
    body = json.dumps({"cmd": cmd, **fields}).encode() + b"\n"
    with socket.create_connection(("127.0.0.1", port), timeout=3) as conn:
        conn.sendall(body)
        with conn.makefile("rb") as source:
            reply = json.loads(source.readline(16 * 1024 * 1024))
    if not reply["ok"]:
        raise RuntimeError(f"{cmd}: {reply.get('error', reply)}")
    return reply


def port_ready(root, daemon):
    expires = time.monotonic() + 10
    while time.monotonic() < expires:
        if daemon.poll() is not None:
            raise RuntimeError(f"daemon exited with {daemon.returncode}")
        try:
            return int((root / "run" / "port").read_text())
        except (ValueError, FileNotFoundError):
            time.sleep(0.02)
    raise RuntimeError("daemon did not publish a port")


def wait_workers(port):
    expires = time.monotonic() + 30
    while time.monotonic() < expires:
        status = request(port, "list")["workers"]
        if len(status) == 100 and all(
            worker["state"] in {"RUNNING", "HEALTHY"} for worker in status
        ):
            return
        time.sleep(0.05)
    raise RuntimeError("100 workers did not reach RUNNING")


def sample_rss(pid):
    result = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)])
    return int(result.strip())


def count_fds(pid):
    proc_fds = Path("/proc") / str(pid) / "fd"
    if proc_fds.is_dir():
        return len(list(proc_fds.iterdir()))
    lsof = shutil.which("lsof")
    if not lsof:
        raise RuntimeError("FD measurement needs /proc or lsof")
    fields = subprocess.check_output([lsof, "-a", "-p", str(pid), "-Ff"]).splitlines()
    return sum(line[1:].isdigit() for line in fields if line.startswith(b"f"))


def config_text(seconds):
    generator = (
        "import time\n"
        "i = 0\n"
        "while True:\n"
        "    print(f'{i:09} ' + 'x' * 190, flush=True)\n"
        "    time.sleep(0.02)\n"
        "    i += 1\n"
    )
    duration = json.dumps(str(math.ceil(seconds + 120)))
    return f"""server {{ port = 0 }}
program "idle-a" {{
    command = "/bin/sleep"
    args = [{duration}]
    numprocs = 45
    startsecs = 0
    stopsecs = 1
}}
program "idle-b" {{
    command = "/bin/sleep"
    args = [{duration}]
    numprocs = 45
    startsecs = 0
    stopsecs = 1
}}
program "writer" {{
    command = {json.dumps(sys.executable)}
    args = ["-c", {json.dumps(generator)}]
    numprocs = 10
    startsecs = 0
    stopsecs = 1
}}
"""


def measure(port, pid, seconds):
    stop = threading.Event()
    barrier = threading.Barrier(21)

    def client():
        latencies = []
        barrier.wait()
        while not stop.is_set():
            started = time.monotonic()
            reply = request(port, "status")
            if reply["workers"] != 100:
                raise RuntimeError("worker table changed during the load test")
            latencies.append((time.monotonic() - started) * 1000)
            stop.wait(0.10)
        return latencies

    rss = []
    fd_before = count_fds(pid)
    with ThreadPoolExecutor(max_workers=20) as pool:
        clients = [pool.submit(client) for _ in range(20)]
        barrier.wait()
        started = time.monotonic()
        next_report = 60
        try:
            while time.monotonic() - started < seconds:
                for future in clients:
                    if future.done() and future.exception() is not None:
                        raise future.exception()
                if time.monotonic() - started >= min(5, seconds / 4):
                    rss.append(sample_rss(pid))
                elapsed = time.monotonic() - started
                if elapsed >= next_report:
                    print(
                        f"{elapsed:.0f}/{seconds:g}s, daemon RSS {rss[-1]} KiB",
                        file=sys.stderr,
                        flush=True,
                    )
                    next_report += 60
                remaining = seconds - (time.monotonic() - started)
                stop.wait(max(0.0, min(5, remaining)))
        finally:
            stop.set()
        latencies = sorted(ms for future in clients for ms in future.result())
    time.sleep(0.2)
    status = request(port, "status")
    return {
        "seconds": round(time.monotonic() - started, 2),
        "samples": len(latencies),
        "status_p95_ms": round(latencies[math.ceil(len(latencies) * 0.95) - 1], 2),
        "tick_p99_ms": status["tick_delay_p99_ms"],
        "tick_max_ms": status["tick_delay_max_ms"],
        "rss_growth_kib": max(rss) - min(rss) if rss else 0,
        "fds_before": fd_before,
        "fds_after": count_fds(pid),
        "log_disk_errors": status["log_disk_errors"],
    }


def run(args):
    binary = args.kpm.resolve(strict=True)
    if not (binary.parent / "kpm-runas").is_file():
        raise RuntimeError("build kpm-runas alongside kpm before testing")
    with TemporaryDirectory(prefix="kpm-load-", dir="/tmp") as directory:
        root = Path(directory)
        (root / "kpm.kcl").write_text(config_text(args.seconds))
        with (root / "daemon.out").open("w+") as output:
            with subprocess.Popen(
                [binary, "--root", root, "daemon"],
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=subprocess.STDOUT,
            ) as daemon:
                port = 0
                try:
                    port = port_ready(root, daemon)
                    wait_workers(port)
                    result = measure(port, daemon.pid, args.seconds)
                    request(port, "shutdown")
                    if daemon.wait(timeout=12) != 0:
                        raise RuntimeError("daemon did not shut down cleanly")
                except Exception:
                    output.seek(0)
                    print(output.read()[-8192:], file=sys.stderr)
                    raise
                finally:
                    if daemon.poll() is None:
                        daemon.terminate()
                        try:
                            daemon.wait(timeout=12)
                        except subprocess.TimeoutExpired:
                            daemon.kill()
                            daemon.wait()
    print(json.dumps(result, indent=2))
    if (
        result["status_p95_ms"] > 200
        or result["tick_p99_ms"] > 250
        or result["rss_growth_kib"] > 8192
        or result["fds_after"] > result["fds_before"] + 4
        or result["log_disk_errors"]
    ):
        return 1
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kpm", type=Path)
    parser.add_argument("--seconds", type=float, default=30)
    options = parser.parse_args()
    if options.seconds < 5:
        parser.error("--seconds must be at least 5")
    sys.exit(run(options))
