#!/usr/bin/env python3
"""Exercise overlapping boot, dependency readiness, and launch backpressure."""

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import monotonic, sleep

from load import port_ready, request


def program(name, **fields):
    config = {"command": "/bin/sleep", "args": ["30"], "startsecs": 0, "stopsecs": 1}
    config.update(fields)
    lines = [f'program "{name}" {{']
    lines.extend(f"    {key} = {json.dumps(value)}" for key, value in config.items())
    return "\n".join(lines + ["}", ""])


@contextmanager
def daemon_session(binary, root, programs):
    (root / "kpm.kcl").write_text("server { port = 0 }\n" + "".join(programs))
    with (root / "daemon.out").open("w+") as output:
        daemon = subprocess.Popen(
            [binary, "--root", root, "daemon"],
            stdin=subprocess.DEVNULL,
            stdout=output,
            stderr=subprocess.STDOUT,
        )
        try:
            port = port_ready(root, daemon)
            yield port
            request(port, "shutdown")
            if daemon.wait(timeout=8) != 0:
                raise RuntimeError("daemon shutdown returned an error")
        except Exception:
            output.seek(0)
            print(output.read()[-8192:], file=sys.stderr)
            raise
        finally:
            if daemon.poll() is None:
                daemon.terminate()
                try:
                    daemon.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    daemon.kill()
                    daemon.wait()


def wait_for(predicate, description, timeout=4):
    end = monotonic() + timeout
    while monotonic() < end:
        result = predicate()
        if result:
            return result
        sleep(0.01)
    raise RuntimeError(f"timed out waiting for {description}")


def states(port):
    return {
        worker["name"]: worker["state"]
        for worker in request(port, "list")["workers"]
    }


def dependency_case(binary):
    with TemporaryDirectory(prefix="kpm-boot-deps-", dir="/tmp") as directory:
        root = Path(directory)
        held = root / "held"
        release = root / "release"
        hook = root / "hook.sh"
        hook.write_text(
            'if [ "$KPM_PROCESS_NUM" = 1 ]; then\n'
            '  touch "$1"\n'
            '  while [ ! -e "$2" ]; do sleep 0.02; done\n'
            'fi\n'
        )
        config = [
            program("upstream", priority=1, startsecs=1, numprocs=2, process_name="{name}-{num}",
                    command="/bin/sh",
                    args=["-c", 'touch "$1/exec-$KPM_PROCESS_NUM"; exec /bin/sleep 30', "fixture", str(root)],
                    pre_start=f"/bin/sh {hook} {held} {release}"),
            program("downstream", priority=2, depends_on=["upstream"]),
            program("broken", priority=3, command=str(root / "missing"), numprocs=2,
                    process_name="{name}-{num}"),
            program("blocked", priority=4, depends_on=["broken"]),
            program("unrelated", priority=5),
            program("manual-error", priority=1, autostart=False, group="manual",
                    command=str(root / "missing")),
            program("manual-later", priority=2, autostart=False, group="manual"),
        ]
        with daemon_session(binary, root, config) as port:
            wait_for(held.exists, "the second upstream pre-start hook")
            wait_for(lambda: states(port).get("unrelated") == "RUNNING", "the independent startup")
            wait_for(lambda: states(port).get("upstream-0") == "RUNNING", "the first upstream instance")
            if states(port).get("downstream") != "STOPPED":
                raise RuntimeError("downstream started before all upstream instances were ready")
            release.touch()
            wait_for((root / "exec-1").exists, "second upstream exec")
            observed = states(port)
            if observed.get("upstream-1") != "STARTING" or observed.get("downstream") != "STOPPED":
                raise RuntimeError("downstream ignored upstream startsecs")
            wait_for(lambda: states(port).get("downstream") == "RUNNING", "dependency-gated startup")

            def terminal_operation():
                reply = request(port, "operation", target="1")
                return reply if reply["state"] != "pending" else None

            outcome = wait_for(terminal_operation, "the boot operation")
            observed = states(port)
            broken_workers = [name for name in ("broken-0", "broken-1") if observed[name] == "FATAL"]
            if (outcome["state"] != "failed"
                    or not any(outcome["error"] == f"cannot execute command for {name}" for name in broken_workers)
                    or observed["blocked"] != "STOPPED"):
                raise RuntimeError(f"incorrect autostart failure outcome {outcome}")
            for command in ("start", "restart"):
                try:
                    request(port, command, target="@manual")
                except RuntimeError as failure:
                    if "manual-error" not in str(failure):
                        raise
                else:
                    raise RuntimeError(f"manual {command} did not report the exec failure")
                if states(port).get("manual-later") != "STOPPED":
                    raise RuntimeError(f"manual {command} no longer stops after the first failed program")


def launch_limit_case(binary):
    with TemporaryDirectory(prefix="kpm-boot-limit-", dir="/tmp") as directory:
        root = Path(directory)
        marker_dir = root / "hooks"
        marker_dir.mkdir()
        hook = root / "hold.sh"
        hook.write_text('printf "%s\\n" "$$" > "$1/$KPM_PROGRAM"\nexec /bin/sleep 30\n')
        config = [
            program(f"job-{index}", priority=index // 5, pre_start=f"/bin/sh {hook} {marker_dir}")
            for index in reversed(range(40))
        ]
        ordering = sorted(reversed(range(40)), key=lambda index: index // 5)
        expected = {f"job-{index}" for index in ordering[:24]}
        with daemon_session(binary, root, config) as port:
            def held_launches():
                names = {path.name for path in marker_dir.iterdir()}
                return names if len(names) >= 24 else None

            observed = wait_for(held_launches, "the pending launch limit")
            if observed != expected:
                raise RuntimeError(f"launch priority or in-flight limit violated {sorted(observed)}")
            if any(state not in {"STARTING", "STOPPED"} for state in states(port).values()):
                raise RuntimeError("a held worker bypassed its pre-start hook")
        if {path.name for path in marker_dir.iterdir()} != expected:
            raise RuntimeError("shutdown admitted another launch")
        for path in marker_dir.iterdir():
            pid = int(path.read_text())
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                continue
            raise RuntimeError(f"shutdown left the pending hook for {path.name} alive")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kpm", type=Path)
    binary = parser.parse_args().kpm.resolve(strict=True)
    dependency_case(binary)
    launch_limit_case(binary)
    print("autostart overlap, prerequisite readiness, failure, priority, limit, and cancellation passed")
