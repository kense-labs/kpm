"""Run the frozen checks from the repository root. No production edits."""
from pathlib import Path
import os
import shutil
import subprocess

BASE = "e6bfdf0e7fb992277c71be16479b76b5ba568ebe"
SYNC = "4585ab13aaf92b1319cb08bef1f2c1feefa513e0"
SOURCE = "src/infrastructure/posix/native.c"
PIN = "d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede"
TOOLS = Path(".bmc/dmoka-skills")
TLA = TOOLS / "skills/model-check-design/scripts"
BMC = TOOLS / "skills/bounded-model-check/scripts"
SPEC = "specs/tla/Queue.tla"


def run(*args, expect=None):
    out = subprocess.run(args, text=True, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT)
    print(out.stdout, end="", flush=True)
    out.check_returncode()
    if expect and expect not in out.stdout:
        raise SystemExit(f"Missing evidence: {expect}")
    return out.stdout


def prepare():
    Path(".bmc").mkdir(exist_ok=True)
    if not (TOOLS / ".git").exists():
        run("git", "init", TOOLS)
        run("git", "-C", TOOLS, "fetch", "--depth=1", "https://github.com/dmoka/skills.git", PIN)
        run("git", "-C", TOOLS, "checkout", "--detach", PIN)
    if run("git", "-C", TOOLS, "rev-parse", "HEAD").strip() != PIN:
        raise SystemExit("Unexpected dmoka/skills version")
    run("git", "-C", TOOLS, "diff", "--exit-code", PIN, "--", "skills")
    run("git", "diff", "--exit-code", SYNC, "--", SOURCE)
    os.environ.setdefault("TLA2TOOLS_JAR", str(Path(".bmc/tla2tools.jar").resolve()))
    if Path("/opt/homebrew/opt/openjdk@21/bin/java").exists():
        os.environ.setdefault("JAVA", "/opt/homebrew/opt/openjdk@21/bin/java")
    bundled = Path.home() / ".kani/kani-0.68.0/bin"
    if not shutil.which("cbmc") and (bundled / "cbmc").is_file():
        os.environ["PATH"] = str(bundled) + os.pathsep + os.environ["PATH"]
    run("cbmc", "--version")

    run(TLA / "setup.sh", expect="READY")


def queue():
    run(TLA / "anchors.sh", SPEC, "--repo", ".", expect="ANCHORS OK")
    for size in ("Queue", "Larger"):
        config = f"specs/tla/{size}.cfg"
        run(TLA / "freeze.sh", "check", SPEC, "--config", config)
        run(TLA / "model-check-design.sh", SPEC, "--config", config, expect="VERDICT: PASS")
    mutations = [
        (23, "<= Budget", "<= Budget + 1", "Capacity"),
        (41, "used - Head(active)[2]", "used", "Accounting"),
        (24, "Append(queue, item)", r"<<item>> \o queue", "FIFO"),
        (40, "count + 1", "count + (IF ok THEN 1 ELSE 0)", "Processed"),
    ]
    for line, old, new, rule in mutations:
        run(TLA / "able-to-fail.sh", SPEC, "--config", "specs/tla/Queue.cfg",
            "--line", str(line), "--from", old, "--to", new,
            expect=f"Invariant {rule} is violated.")
    run(TLA / "escape-hatches.sh", BASE, expect="escape hatches: 0")


def allocation():
    run(BMC / "freeze-rule.sh", "--check", "verification/bmc-rules.md", expect="FROZEN")
    source = Path(SOURCE).read_text()
    header = Path(".bmc/allocation.h")
    original = source[source.index("struct log_write {"):source.index("static char *log_path")]
    header.write_text(original)
    line, = [i for i, row in enumerate(original.splitlines(), 1) if "cost <= limit" in row]
    check = BMC / "bmc-run.sh"
    for maximum in (1024, 4096):
        cmd = ["cbmc", "-I.bmc", f"-DPATH_MAX={maximum}", "bmc/allocation.c",
               "--function", "harness", "--unwind", "1", "--unsigned-overflow-check"]
        verdict = run(check, f".bmc/{maximum}.log", *cmd, expect="VERIFIED")
        if "covers 9/9 reached" not in verdict:
            raise SystemExit("Incomplete coverage")
        log = Path(f".bmc/mutant-{maximum}.log")
        run(BMC / "plant-mutant.sh", header, str(line), "cost <=", "cost <", "--",
            check, log, *cmd, expect="CAUGHT")
        if header.read_text() != original:
            raise SystemExit("Header not restored")
        failures = [row for row in log.read_text().splitlines()
                    if row.endswith(": FAILURE") and "cover:" not in row]
        if len(failures) != 1 or "R1: exact allocation" not in failures[0]:
            raise SystemExit(f"Unexpected failures: {failures}")
    run(BMC / "escape-hatches.sh", BASE, expect="0 new escape hatch")


if __name__ == "__main__":
    prepare()
    queue()
    allocation()
