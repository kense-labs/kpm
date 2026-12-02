#!/usr/bin/env python3
"""Measure log admission, retained sequence integrity, and control under log load."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from hashlib import sha256
import json
import os
from pathlib import Path
import platform
from select import select
import socket
import sys
from threading import Event
from time import CLOCK_MONOTONIC, clock_gettime_ns, monotonic, sleep

from benchmark_lifecycle import Program, python_markers, sample_phase, trial, write_config


RECORD_SIZE = 4096
FILL = b"x" * (RECORD_SIZE - 11)
HISTORY = "".join(f"{i:04d} " + "x" * 995 + "\n" for i in range(900))
WRITER = """\
import json
import os
from pathlib import Path
from time import CLOCK_MONOTONIC, clock_gettime_ns, sleep


def publish(path, text):
    staged = path.with_suffix('.pending')
    staged.write_text(text)
    staged.replace(path)


name = os.environ['KPM_PROCESS_NAME']
publish(Path(name), f"{os.getpid()} {clock_gettime_ns(CLOCK_MONOTONIC)}\\n")
if os.environ['KPM_PROGRAM'] == 'writer':
    gate = Path('../write-plan.json')
    while not gate.exists():
        sleep(0.005)
    plan = json.loads(gate.read_text())
    size = plan['record_size']
    fill = b'x' * (size - 11)
    sequence = 0
    start = plan['start_ns']
    for phase in plan['phases']:
        records = phase['total_bytes_per_writer'] // size
        for slot in range(records):
            due = start + phase['duration_ns'] * slot // records
            sleep(max(0, (due - clock_gettime_ns(CLOCK_MONOTONIC)) / 1e9))
            data = memoryview(f"{sequence:09d} ".encode() + fill + b'\\n')
            while data:
                data = data[os.write(1, data):]
            sequence += 1
        start += phase['duration_ns']
    publish(Path('../finished') / name, json.dumps({
        'records': sequence, 'finished_ns': clock_gettime_ns(CLOCK_MONOTONIC),
    }))
while True:
    sleep(3600)
"""


class Archive:
    """Retain an open descriptor for each observed worker log generation."""

    def __init__(self, directory, names, stack):
        self.directory = directory
        self.names = names
        self.stack = stack
        self.files = {name: [] for name in names}
        self.seen = set()

    def capture(self):
        for name in self.names:
            for suffix in (".log.1", ".log"):
                try:
                    stream = (self.directory / (name + suffix)).open("rb")
                except FileNotFoundError:
                    continue
                stats = os.fstat(stream.fileno())
                identity = (stats.st_dev, stats.st_ino)
                if identity in self.seen:
                    stream.close()
                    continue
                self.seen.add(identity)
                self.files[name].append(self.stack.enter_context(stream))

    def verify(self, name, expected):
        tail = b""
        sequence = 0
        valid = 0
        invalid = 0
        gaps = 0
        bytes_read = 0
        for stream in self.files[name]:
            for block in iter(lambda: stream.read(1 << 16), b""):
                bytes_read += len(block)
                *lines, tail = (tail + block).split(b"\n")
                for line in lines:
                    if len(line) != RECORD_SIZE - 1 or line[9:10] != b" " or line[10:] != FILL or not line[:9].isdigit():
                        invalid += 1
                        continue
                    observed = int(line[:9])
                    if observed != sequence:
                        gaps += 1
                    sequence = observed + 1
                    valid += 1
        return {"worker": name, "generations": len(self.files[name]), "written_records": expected,
                "archived_bytes": bytes_read, "valid_records": valid, "invalid_records": invalid,
                "sequence_discontinuities": gaps, "last_sequence": sequence - 1,
                "trailing_bytes": len(tail),
                "complete": valid == expected and sequence == expected and not (invalid or gaps or tail)}


@contextmanager
def record_generations(archive, interval=0.02):
    end = Event()
    def collect():
        while not end.is_set():
            archive.capture()
            end.wait(interval)
        archive.capture()

    with ThreadPoolExecutor(max_workers=1) as pool:
        observer = pool.submit(collect)
        try:
            yield
        finally:
            end.set()
            observer.result()


def check_slow_reader(port):
    started = monotonic()
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(4)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        sock.connect(("127.0.0.1", port))
        sock.sendall(b'{"cmd":"logs","target":"history","tail":900}\n')
        if not select([sock], [], [], 4)[0]:
            raise RuntimeError("large log reply did not start")
        sleep(0.3)
        with sock.makefile("rb") as stream:
            reply = json.loads(stream.readline(2 * len(HISTORY)))
        if not reply.get("ok") or reply["text"] != "== history ==\n" + HISTORY:
            raise RuntimeError("slow log reply did not match the seeded history")
    return round((monotonic() - started) * 1000, 2)


def wait_finished(root, names):
    expires = monotonic() + 20
    while monotonic() < expires:
        try:
            return {name: json.loads((root / "finished" / name).read_text()) for name in names}
        except FileNotFoundError:
            sleep(0.02)
    missing = [name for name in names if not (root / "finished" / name).is_file()]
    raise RuntimeError(f"log producers did not finish: {missing}")


def trial_rate(binary, rate, args):
    writer_names = [f"writer-{i}" for i in range(args.writers)] if args.writers > 1 else ["writer"]
    programs = [Program("writer", args.writers), Program("history")]
    idle = args.workers - args.writers - 1
    programs.extend(Program(f"idle-{i:03}", min(25, idle - i)) for i in range(0, idle, 25))
    durations = [args.seconds] if not args.burst_rate else [args.seconds / 3] * 3
    rates = [rate] if not args.burst_rate else [rate, args.burst_rate, rate]
    phases = [{"duration_ns": round(seconds * 1e9),
               "total_bytes_per_writer": round(seconds * rate_value / (args.writers * RECORD_SIZE)) * RECORD_SIZE}
              for rate_value, seconds in zip(rates, durations)]
    with trial(binary) as (root, child, daemon):
        child.write_text(WRITER, encoding="utf-8")
        (root / "finished").mkdir()
        logs = root / "logs"
        logs.mkdir()
        (logs / "history.log").write_text(HISTORY)
        write_config(root, programs, sys.executable, [child])
        daemon.start()
        daemon.wait_workers(programs, python_markers)
        with ExitStack() as stack:
            archive = Archive(logs, writer_names, stack)
            with record_generations(archive):
                with ThreadPoolExecutor(max_workers=1) as pool:
                    slow = pool.submit(check_slow_reader, daemon.port)
                    start_ns = clock_gettime_ns(CLOCK_MONOTONIC) + 200_000_000
                    staged = root / "write-plan.pending"
                    staged.write_text(json.dumps({"start_ns": start_ns, "record_size": RECORD_SIZE, "phases": phases}))
                    staged.replace(root / "write-plan.json")
                    control = sample_phase(daemon, args.workers, args.seconds, args.control_rate, 20)
                    slow_ms = slow.result()
                done = wait_finished(root, writer_names)
                # Let the supervisor drain the bounded stdout pipes before taking the log barrier.
                sleep(0.1)
                daemon.request("logs", timeout=20, target="writer", tail=1)
                final_status = daemon.request("status")
                final_workers = daemon.request("list")["workers"]
            written = sum(entry["records"] * RECORD_SIZE for entry in done.values())
            finished_ns = max(entry["finished_ns"] for entry in done.values())
            archived = [archive.verify(name, done[name]["records"]) for name in writer_names]
    errors = Counter({row["name"]: row["log_write_errors"] for row in final_workers if row["log_write_errors"]})
    return {"rate_bytes_per_s": rate, "burst_rate_bytes_per_s": args.burst_rate,
            "scheduled_bytes": args.writers * sum(p["total_bytes_per_writer"] for p in phases),
            "bytes_written_to_worker_pipes": written,
            "producer_completion_s": round((finished_ns - start_ns) / 1e9, 3),
            "slow_log_reply_ms": slow_ms, "control": control, "worker_log_errors": dict(errors),
            "status_log_counters": {k: v for k, v in final_status.items() if k.startswith("log_")},
            "logs": archived,
            "health_pass": not (errors or final_status["log_disk_errors"] or control["errors"] or control["missed"])
            and all(entry["complete"] for entry in archived)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--rates", type=int, nargs="+", default=(100_000, 2_000_000, 10_000_000))
    parser.add_argument("--burst-rate", type=int, default=0, help="rate in the middle third of each trial")
    parser.add_argument("--workers", type=int, default=100)
    parser.add_argument("--writers", type=int, default=10)
    parser.add_argument("--seconds", type=int, default=6)
    parser.add_argument("--control-rate", type=int, default=200)
    parser.add_argument("--require-no-loss", action="store_true", help="fail on any incomplete log or control trial")
    args = parser.parse_args()
    if not 1 <= args.writers <= 64 or not args.writers < args.workers <= 4096:
        parser.error("provide 1–64 writers and at least one additional worker")
    if min(args.seconds, args.control_rate, *args.rates) <= 0 or args.burst_rate < 0:
        parser.error("rates and duration must be positive")
    binary = args.binary.resolve(strict=True)
    data = {"platform": platform.platform(), "python": sys.version.split()[0],
            "binary_sha256": sha256(binary.read_bytes()).hexdigest(),
            "options": {k: v for k, v in vars(args).items() if k not in {"binary", "output"}},
            "trials": []}
    for rate in args.rates:
        result = trial_rate(binary, rate, args)
        data["trials"].append(result)
        args.output.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
        print(json.dumps({k: v for k, v in result.items() if k != "logs"}), flush=True)
    if args.require_no_loss and not all(lane["health_pass"] for lane in data["trials"]):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
