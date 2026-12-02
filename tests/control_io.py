#!/usr/bin/env python3
"""Check that a slow TCP log reader cannot stall other control clients."""

import argparse
import json
from pathlib import Path
from select import select
import socket
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

from load import port_ready, request


def check_slow_reader(port, log_text):
    # Set a small receive window before connect. Start writing the large
    # reply, then leave it unread while other clients make their requests.
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as slow:
        slow.settimeout(3)
        slow.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        slow.connect(("127.0.0.1", port))
        slow.sendall(b'{"cmd":"logs","target":"history","tail":900}\n')
        if not select([slow], [], [], 3)[0]:
            raise RuntimeError("log reply did not start")
        time.sleep(0.1)

        try:
            status = request(port, "status")
            roster = request(port, "list")["workers"]
        except socket.timeout as error:
            raise RuntimeError("a slow log reader stalled an independent control client") from error
        if (status["workers"] != 100 or len(roster) != 100
                or len({worker["name"] for worker in roster}) != 100
                or not any(worker["name"] == "history" and worker["state"] == "STOPPED"
                           for worker in roster)):
            raise RuntimeError("the independent status and roster replies are incomplete")

        with slow.makefile("rb") as reply:
            result = json.loads(reply.readline(2 * len(log_text)))
        if not result["ok"] or result["text"] != "== history ==\n" + log_text:
            raise RuntimeError("the drained log reply did not match the seeded log")


def run(binary):
    with TemporaryDirectory(prefix="kpm-control-", dir="/tmp") as directory:
        root = Path(directory)
        programs = "".join(
            f'''program "{name}" {{
    command = "/bin/true"
    numprocs = {count}
    autostart = false
}}
'''
            for name, count in (("history", 1), ("idle-a", 64), ("idle-b", 35))
        )
        (root / "kpm.kcl").write_text("server { port = 0 }\n" + programs)
        (root / "logs").mkdir()
        log_text = "".join(f"{i:04d} " + "x" * 995 + "\n" for i in range(900))
        (root / "logs" / "history.log").write_text(log_text)
        with (root / "daemon.out").open("w+") as output:
            daemon = subprocess.Popen(
                [binary, "--root", root, "daemon"],
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=subprocess.STDOUT,
            )
            try:
                port = port_ready(root, daemon)
                check_slow_reader(port, log_text)
                request(port, "shutdown")
                if daemon.wait(timeout=10) != 0 or (root / "run" / "k.sock").exists():
                    raise RuntimeError("daemon did not shut down cleanly")
            except Exception:
                output.seek(0)
                print(output.read()[-8192:], file=sys.stderr)
                raise
            finally:
                if daemon.poll() is None:
                    daemon.terminate()
                    try:
                        daemon.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        daemon.kill()
                        daemon.wait()
    print("slow log reply, independent status and 100-worker roster, and shutdown passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kpm", type=Path)
    run(parser.parse_args().kpm.resolve(strict=True))
