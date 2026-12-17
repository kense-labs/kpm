# kpm

English · [简体中文](README.zh-CN.md) · [MIT License](LICENSE) · [GitHub Actions](https://github.com/kense-labs/kpm/actions/workflows/release.yml) · [Releases](https://github.com/kense-labs/kpm/releases/latest)

[<picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kense-labs/klang/ad64ed9f26e07003457a73787f367782e673134b/docs/logo/badge-k-language-dark.svg"><img src="https://raw.githubusercontent.com/kense-labs/klang/ad64ed9f26e07003457a73787f367782e673134b/docs/logo/badge-k-language-light.svg" alt="Written in K (.k)" height="28"></picture>](https://github.com/kense-labs/klang)

kpm is a process supervisor for macOS and Linux, written in [K](https://github.com/kense-labs/klang). It runs dependency-ordered services and scheduled jobs, restarts failed workers, and exposes per-worker logs and process status.

[Install](#install) · [Quick start](#quick-start) · [Use cases](#use-cases) · [Performance](#performance) · [CLI reference](#cli-reference) · [Development](#development-and-tests) · [Operations](#configuration-and-operations) · [Troubleshooting](#troubleshooting) · [Verification](#log-queue-verification)

## Install

### Install the v0.2.3 release

Run this block from any directory. It downloads the installer before executing it, so a failed script download stops the command.

```sh
(
  kpm_setup=$(mktemp -d "${TMPDIR:-/tmp}/kpm-setup.XXXXXX") &&
  trap 'rm -rf "$kpm_setup"' 0 &&
  curl -fsSL --proto '=https' \
    https://raw.githubusercontent.com/kense-labs/kpm/main/install.sh \
    -o "$kpm_setup/install.sh" &&
  sh "$kpm_setup/install.sh"
)
```

The standalone installer uses the pinned v0.2.3 binary bundle on **macOS arm64** (macOS 13.3+), **Linux arm64** (glibc 2.38+) and **Linux x86_64** (glibc 2.34+). The binary install requires `curl`, `tar` and `shasum` or `sha256sum`. On Windows, run the installer inside a glibc-based Linux distribution under WSL 2. [Release bundles](https://github.com/kense-labs/kpm/releases/tag/v0.2.3)

```sh
export PATH="$HOME/.local/bin:$PATH"
kpm version
```

The default prefix is `~/.local`. To change it, append `--prefix DIR` to the final `sh` command. The installer resumes interrupted archive downloads when the server supports byte ranges, verifies SHA-256, and switches `PREFIX/bin/kpm` only after kpm and both helpers are ready. It keeps previous bundles under `PREFIX/libexec/kpm`.

Builds with stock K v0.8.3 use periodic process polling. The previously published v0.2.2 bundles use kqueue on macOS and epoll with pidfd on Linux when available to the daemon. `kpm --json status` reports the active backend in `process_events`, the log queue allocation high-water mark in `log_queue_high_water_bytes`, and the total rejected log payload bytes in `log_queue_rejected_bytes`. Source builds with the stock K compiler use periodic process polling. To force that mode in a bundled build, set `KPM_PROCESS_POLL=1` before launching the daemon. The runtime patch archive includes the pinned K commit, license notices and build instructions. [K process events source](https://github.com/kense-labs/kpm/releases/download/v0.2.2/klang-v0.2.2-proc-events-source.tar.gz)

### Build the current main branch

The standalone installer above selects the pinned release. On Intel macOS or with an explicit `KPM_K`, the standalone installer builds the pinned source release. Source builds need Git and a C compiler. The build downloads K v0.8.3 unless you set `KPM_K` to a compatible local compiler.

```sh
git clone --branch main https://github.com/kense-labs/kpm.git
cd kpm
./install.sh --prefix "$HOME/.local"
export PATH="$HOME/.local/bin:$PATH"
kpm version
```

## Quick start

Run this example in a subshell to keep your current instance settings. It creates a temporary instance, lets the OS choose a port, and shuts down the demo on exit.

```sh
(
  set -e
  KPM_ROOT=$(mktemp -d /tmp/kpm-demo.XXXXXX)
  export KPM_ROOT
  trap 'kpm shutdown >/dev/null 2>&1 || :; rm -rf "$KPM_ROOT"' 0
  printf 'server { port = 0 }\n' > "$KPM_ROOT/kpm.kcl"

  kpm add --name demo --no-autostart --startsecs 0 -- \
    /bin/sh -c 'echo hello-kpm; exec /bin/sleep 300'
  kpm check
  kpm start demo
  kpm list
  kpm logs demo --tail 20
  kpm --json info demo
  kpm --json status
)
```

Look for `RUNNING` in the process list and `hello-kpm` in the logs. The first start launches a background daemon if needed. To keep the demo for inspection, omit the `trap` line and print `$KPM_ROOT` inside the subshell. Use that root for subsequent commands, including `kpm shutdown`.

## Use cases

### Scale a mail queue with a cache dependency

This local demo uses sleeping processes as stand-ins for the cache and queue worker. Starting `queue` starts `cache` first. After resizing the queue, a program-level restart applies the new worker count.

```sh
(
  set -e
  KPM_ROOT=$(mktemp -d /tmp/kpm-queue.XXXXXX)
  export KPM_ROOT
  trap 'kpm shutdown >/dev/null 2>&1 || :; rm -rf "$KPM_ROOT"' 0
  printf 'server { port = 0 }\n' > "$KPM_ROOT/kpm.kcl"

  kpm add --name cache --no-autostart --startsecs 0 -- /bin/sleep 300
  kpm add --name queue --no-autostart --startsecs 0 --numprocs 2 \
    --depends cache --env QUEUE=mail --process-name 'queue-{num}' -- \
    /bin/sh -c 'echo "$QUEUE worker $KPM_PROCESS_NUM"; exec /bin/sleep 300'
  kpm start queue
  kpm update queue --numprocs 3
  kpm restart queue
  kpm --json info queue
  kpm logs queue --tail 2
)
```

The JSON lists `queue-0`, `queue-1`, and `queue-2`. The logs show each worker's number and its `mail` queue.

### Preview a Supervisor migration

Preview a reporting worker and its group before importing into an isolated instance. The dry-run prints KCL and leaves the instance directory absent.

```sh
(
  set -e
  demo=$(mktemp -d /tmp/kpm-migrate.XXXXXX)
  export KPM_ROOT="$demo/instance"
  trap 'kpm shutdown >/dev/null 2>&1 || :; rm -rf "$demo"' 0
  cat > "$demo/supervisor.ini" <<'INI'
[program:report]
command=/bin/sh -c 'echo "$REPORT_MODE"; exec /bin/sleep 300'
environment=REPORT_MODE="daily summary"
autostart=false
startsecs=0

[group:reports]
programs=report
INI
  kpm import supervisor "$demo/supervisor.ini" --dry-run
  test ! -e "$KPM_ROOT"
  mkdir -p "$KPM_ROOT"
  printf 'server { port = 0 }\n' > "$KPM_ROOT/kpm.kcl"
  kpm import supervisor "$demo/supervisor.ini"
  kpm check
  kpm start '@reports'
  kpm logs report --tail 1
)
```

The worker prints `daily summary` with the space preserved.

## Performance

### Installer download

The standalone installer downloads a kpm release bundle and skips compilation on the three platforms below. The table compares compressed archive sizes in bytes. Script and checkout traffic are excluded. [K v0.2.2 compiler archives](https://github.com/kense-labs/klang/releases/tag/v0.2.2) · [kpm v0.2.2 bundles](https://github.com/kense-labs/kpm/releases/tag/v0.2.2)

| Platform | Source install compiler archive | kpm v0.2.2 bundle | Archive bytes saved |
| --- | ---: | ---: | ---: |
| macOS arm64 | 10,673,006 | 293,412 | 97.3% |
| Linux arm64 | 18,585,016 | 280,413 | 98.5% |
| Linux x86_64 | 15,656,368 | 277,643 | 98.2% |

### Startup and supervision

The timings come from one Apple M6 running macOS 27.2.1, using the macOS arm64 binary shipped in kpm v0.2.2. Each startup median is from five fresh daemon runs per layout.

| 100-worker layout | v0.2.2 median ready time |
| --- | ---: |
| 100 independent programs | 213.43 ms |
| 4 programs with 25 replicas each | 228.96 ms |
| 100-program dependency chain | 1,346.23 ms |
| 1 prerequisite with 99 dependents | 1,256.91 ms |

The dependency layouts give the root a one-second `startsecs` delay. Autostart allows up to 24 pending launch or `pre_start` confirmations. A dependent waits for all instances of each prerequisite to be ready. Manual `start` and `restart` return on the first failure.

At each scale, the daemon spent 8 seconds idle and then received 200 scheduled full-roster requests per second for 8 seconds. CPU is a percentage of one core. P95 includes decoding and validating completed replies.

| Workers | Idle daemon CPU | Decoded roster P95 | Completed requests |
| ---: | ---: | ---: | ---: |
| 100 | 0.25% | 1.14 ms | 1,600 / 1,600 |
| 400 | 1.00% | 3.61 ms | 1,600 / 1,600 |
| 1,000 | 2.62% | 5.51 ms | 1,600 / 1,600 |

At 1,000 workers, scheduled-to-response P99 was 15.04 ms. macOS uses one queue descriptor for process events. Linux additionally holds a pidfd for each tracked process while events are enabled.

### Logging under pressure

In four six-second trials with ten writers, the offered rates were 0.1, 2 and 10 MB/s, plus a 2 → 20 → 2 MB/s burst. The harness captured all emitted records by following file rotations. kpm served all 1,200 roster requests per trial and returned an exact 900 kB log reply to a slow reader. In the 10 MB/s trial, decoded roster P95 was 1.65 ms and daemon CPU was 35.33% of one core.

### Log allocation on main

Each queued write stores the path once, immediately after the payload. For a 128-byte payload and a 64-byte path on macOS arm64, the allocation fell from 1,176 to 217 bytes (81.5%). This measures one allocation. Savings vary with path length and platform.

A separate 30-second run with 100 workers and 20 status clients produced 5,797 samples. Status P95 was 1.65 ms, loop P99 was 20 ms and RSS grew by 32 KiB. File descriptors started and ended at 206, with zero log disk errors. See the [regression test](tests/log_queue.c) and [load test](tests/load.py).

### Soak comparison with OxMgr

Each version ran for 900 seconds in sequence with 100 workers. Ten wrote about 200 bytes every 20 ms. Twenty clients each requested a full roster ten times per second over loopback. The harness injected one worker failure every 30 seconds. Each run recovered all 29 failures, served 180,001 valid replies with zero request errors, preserved contiguous retained log records, and shut down with zero surviving child processes. CPU and RSS cover the daemon alone. [OxMgr v0.6.0](https://github.com/Vladimir-Urik/OxMgr/releases/tag/v0.6.0)

| Metric | kpm v0.2.2 | OxMgr v0.6.0 |
| --- | ---: | ---: |
| All workers ready | 0.218 s | 0.386 s |
| Full-roster wire P95 | 0.79 ms | 1.28 ms |
| Full-roster decoded and validated P95 | 1.57 ms | 1.90 ms |
| Daemon CPU, percentage of one core | 6.26% | 8.81% |
| Median daemon RSS | 6,592 KiB | 19,920 KiB |
| Median injected-failure recovery | 43.14 ms | 21.53 ms |
| Graceful shutdown | 0.066 s | 20.256 s |

Native roster responses expose different fields. Median payloads were 21,642 bytes and 147,778 bytes in table order. kpm rotates logs during writes, and OxMgr v0.6.0 checks log size before spawning a worker. [OxMgr log rotation source](https://github.com/Vladimir-Urik/OxMgr/blob/v0.6.0/src/logging.rs)

Run the harness from the checkout with unpacked binaries and their helpers. Use Python 3.8 or later and keep `RUST_LOG` unset. The macOS measurements also use `ps` and `lsof`. [Published raw benchmark archive](https://github.com/kense-labs/kpm/releases/download/v0.2.2/kpm-v0.2.2-benchmark-results.tar.gz)

```sh
python3 tests/benchmark_lifecycle.py /path/to/v0.2.2/kpm startup \
  --repeat 5 --output startup.json
python3 tests/compare_oxmgr.py --kpm /path/to/v0.2.2/kpm \
  --oxmgr /path/to/oxmgr --order kpm,oxmgr --seconds 900 --workers 100 \
  --writers 10 --clients 20 --hz 10 --crash-every 30 --restart-delay 0 \
  --shutdown-timeout 45 --progress-every 60 --output soak.json
```

## CLI reference

```text
kpm [--root DIR] [--server HOST:PORT] [--token TOKEN] [--json] [--async] COMMAND
```

Put global options before the command or before a forwarded child executable. Use `--` in `add` and `update` to mark the start of the child command. Once the child executable is read, all remaining arguments are passed to it unchanged.

| Global option | Behavior |
| --- | --- |
| `--root DIR` | Use this instance directory. Without the flag, kpm uses `KPM_ROOT`, then `$HOME/.kpm`, then `./.kpm` if `HOME` is unavailable. |
| `--server HOST:PORT` | Contact an existing control endpoint, for example `127.0.0.1:10086` or `[::1]:10086`. Explicit server mode skips local daemon startup. |
| `--token TOKEN` | Authenticate control requests when the daemon config sets a token. |
| `--json` | Write daemon replies as JSON. Local commands such as `check` retain their text output. Usage diagnostics go to stderr. |
| `--async` | Return an operation ID for `start`, `stop`, `restart`, `remove`, or `ota`. Query the outcome with `operation ID`. |
| `-h`, `--help` | Show usage for the selected command. `kpm help import supervisor` shows help for a nested command. |
| `--version` | Print the CLI version. `kpm version` is equivalent. |

### Commands

| Command | Behavior |
| --- | --- |
| `daemon` | Keep the supervisor in the foreground. Use this with an external service manager or to watch diagnostics. |
| `check` | Validate the local configuration and print dependency-ordered program names. |
| `doctor` | Report local configuration, listener, token setup, daemon availability, and program count. |
| `list`, `ls` | List current workers and their states. |
| `add [OPTIONS] -- COMMAND [ARG ...]` | Create a program. Online additions honor `autostart`. Offline additions are applied when the daemon starts. |
| `update NAME [OPTIONS] [-- COMMAND [ARG ...]]` | Save changes to a program. Restart affected instances to apply their new execution settings. |
| `start TARGET` | Start the target and required dependencies. Resume its scheduling after an explicit stop. |
| `stop TARGET` | Stop the target and pause its scheduling. Program-level stops include downstream dependents in reverse dependency order. |
| `restart TARGET` | Restart selected workers. A program-level restart applies instance layout changes and restores downstream programs that were running. |
| `remove TARGET [--cascade]`, `rm TARGET [--cascade]` | Remove a program, `@group`, or `all` from configuration. `--cascade` also removes dependent programs. |
| `logs TARGET [--tail N]` | Show the last `N` lines per worker across current and rotated logs. The default is 100 lines. |
| `info [TARGET]` | Show worker details for an optional target. JSON includes `config_version` and `desired_version`. |
| `status` | Report the daemon PID, effective port, version, worker counts, active operations, and loop and log counters. |
| `operation [ID]` | Query a specific operation or the most recent one. The result state is `pending`, `succeeded`, or `failed`. The daemon retains the last 32 completed results. |
| `reload` | Reread `kpm.kcl` when idle. A live worker or pre-start hook can produce `busy`. Listener address changes require a daemon restart. |
| `shutdown` | Stop the daemon and its workers in reverse dependency order. The default global deadline is 10 seconds. |
| `import supervisor FILE [--dry-run] [--replace]` | Import supported Supervisor settings. `--dry-run` prints the planned KCL without creating or modifying the instance directory. `--replace` updates matching programs. |
| `ota URL` | Fetch an HTTPS artifact into `ROOT/run/ota.fetch`. The fetch is limited to 20 seconds and 64 MiB. The command stages the file for a separate installation step. |
| `version`, `help [COMMAND ...]` | Print the version or command help. |
| `completion bash\|zsh\|fish` | Print the selected shell's completion script. |

`start`, `stop`, `restart`, `logs`, and `info` accept a program name, a worker name, `@GROUP`, or `all`. Quote group targets, such as `'@edge'`. Without `--server`, `list`, `info`, `logs`, `status`, `start`, `stop`, `restart`, and a valid `ota` request start the daemon if necessary. Config edits use the running daemon when available and otherwise update the file under the same instance lock.

Exit code `0` means the command succeeded or the daemon accepted an asynchronous request. `1` means an operational failure, and `2` means invalid CLI usage. For `operation`, a successful lookup can return `state: failed`. Inspect the state field when scripting operation results.

### Program options

| Option | Behavior and default |
| --- | --- |
| `--name NAME` | Name for `add`. Defaults to the executable's basename. `update` takes the existing name as its first argument. |
| `--cwd DIR` | Worker directory. Relative paths are resolved from the instance root. |
| `--env KEY=VALUE` | Add a worker environment variable. Repeat for multiple variables. |
| `--autostart`, `--no-autostart` | Enable or disable initial startup. Enabled by default. Scheduled jobs can still run when due with `--no-autostart`. |
| `--autorestart unexpected\|true\|false` | Restart based on exit status, restart after exits, or leave the worker exited. Default `unexpected`. |
| `--exitcodes CODES` | Comma-separated list of 1–8 expected exit codes. Default `0`. |
| `--startsecs N` | Time a worker must survive before becoming ready. Default 1 second. |
| `--stopsecs N` | Grace period before a forced stop. Default 5 seconds. |
| `--numprocs N` | Worker count from 1 to 64. Default 1. |
| `--process-name TEMPLATE` | Worker name pattern. Supports `{name}`, `{num}`, `{total}`, and `{group}`. |
| `--group NAME` | Make the program addressable through `@NAME`. |
| `--depends NAME` | Require another program to be ready. Repeat for multiple dependencies. |
| `--pre-start CMD` | Run a hook that must succeed before the worker launches. |
| `--post-start CMD`, `--post-stop CMD` | Run background hooks after readiness or a requested stop. |
| `--every-secs N` | Run a scheduled worker again after an interval. `0` disables the interval. |
| `--cron EXPR` | Run on matching UTC slots. Use five fields for minute resolution or six with seconds first. |
| `--health-cmd CMD` | Run a health probe. Success marks the worker `HEALTHY`. |
| `--health-every N` | Health probe interval. Default 5 seconds. |
| `--backoff-ms N` | Initial restart backoff in milliseconds. Default 1,000. |
| `--retry-limit N` | Limit startup failures. `0` leaves the flapping policy in effect. |
| `--priority N` | Start order among eligible programs. Lower values go first. Default 999. |
| `--user USER` | Use this OS account for the worker and its hooks and health probes. Switching users requires suitable daemon privileges. |

A new command after `--` replaces the executable and argument list. `update --env` and `update --depends` append entries. To remove existing entries, edit the KCL and reload while idle. Use a program-level restart after resizing a program or changing its instance names.

### Common workflows

```sh
# Apply saved changes to a program.
kpm update web --startsecs 2 --numprocs 3
kpm restart web
kpm --json info web

# Request a restart and look up its outcome.
kpm --json --async restart web
kpm --json operation

# Stop a group explicitly, then preview a Supervisor migration.
kpm stop '@edge'
kpm import supervisor examples/supervisor.ini --dry-run
kpm import supervisor examples/supervisor.ini --replace

# Reload a manually edited config once workers have stopped.
kpm stop all
kpm check
kpm reload
kpm start web
```

The importer covers `command`, `directory`, `autostart`, `autorestart`, `startsecs`, `stopwaitsecs`, `numprocs`, `priority`, `startretries`, `user`, `cron`, `stdout_logfile`, `process_name`, `exitcodes`, `environment`, and group membership. It decodes argument quoting and quoted environment values. The demo Supervisor file specifies `user=nobody`. Review the dry-run and choose the intended account before starting it.

## Configuration and operations

Start with [examples/stack.kcl](examples/stack.kcl). A root contains `kpm.kcl`, the `run/` directory, and logs under `logs/` by default. Relative program and log paths resolve from the root. The KCL subset accepts `server`, `storage`, `program`, and `event_hook` blocks. Strings can use `env("NAME")` and `concat(...)`. An `event_hook` receives JSON on standard input and runs as the daemon account. For pipelines or redirection in a program or hook, call a shell explicitly.

The default listener is `127.0.0.1:10086`. Set `server.port = 0` for an OS-assigned port and use `status` to discover it. kpm also creates a local socket at `run/k.sock` with permissions `0600`. The control protocol uses one JSON line per request and response. `GET /` serves the status dashboard. A WebSocket upgrade at `GET /logs/PROGRAM` streams new output in binary frames. A non-loopback listener requires a token. For authenticated HTTP or WebSocket requests, send `Authorization: Bearer TOKEN`. The TCP listener uses plaintext, so use a trusted network or an encrypted tunnel for remote access.

Workers can be `STOPPED`, `STARTING`, `RUNNING`, `HEALTHY`, `STOPPING`, `BACKOFF`, `EXITED`, or `FATAL`. Dependencies wait for workers to reach `RUNNING` or `HEALTHY` after `startsecs`. An explicit stop pauses intervals and Cron until an explicit start. Five-field Cron uses UTC minutes, and six-field Cron starts with seconds. If both day-of-month and day-of-week are restricted, either can match. Each instance runs at most once per matching slot.

Log files contain stdout and stderr and rotate at 1 MiB, keeping one `.1` file. Disk logs and WebSocket frames preserve bytes. The text in JSON log replies replaces invalid UTF-8 bytes with `�`. Control requests and configuration files are capped at 1 MiB, raw log query results at 2 MiB, and a configuration at 4,096 instances.

### Environment variables

| Variable | Purpose |
| --- | --- |
| `KPM_ROOT` | Default instance root for the CLI. |
| `KPM_K` | Compiler override for the installer and test suite. |
| `KPM_BIN` | Use a prebuilt binary in the end-to-end suite. |
| `KPM_RUNAS`, `KPM_DETACH` | Override paths to the worker launcher and daemon detacher. Normally they are located beside the real kpm executable. |
| `KPM_OTA_CA` | Path to the CA certificate bundle used for `ota`. System CAs are used by default. |
| `KPM_PROGRAM`, `KPM_PROCESS_NAME`, `KPM_PROCESS_NUM`, `KPM_PROCESS_TOTAL` | Worker metadata supplied by the daemon. Instance numbering starts at 0. |

### Upgrade, rollback, and uninstall

Shut down the daemon for each affected root before changing the installed bundle. Record the installed symlink target if you want to be able to roll back. Rerun the [install command](#install) to install the pinned release, or run `./install.sh` from an updated checkout to build that source.

```sh
readlink "$HOME/.local/bin/kpm"
kpm --root /path/to/instance shutdown

# Rerun the install command before checking and starting the instance.
kpm --root /path/to/instance check
kpm --root /path/to/instance list
```

For a rollback, shut down the current daemon and point `PREFIX/bin/kpm` back to the saved target, then run `check` and start the daemon again. Keep a copy of `kpm.kcl` before a migration, especially when upgrading an older build that used JSON configuration. To uninstall, shut down the daemon and remove the symlink and its bundles under `PREFIX/libexec/kpm`. Instance data stays in its configured root.

For troubleshooting, run `doctor`, check `run/daemon.log`, and inspect `--json info TARGET`. If `reload` reports `busy`, stop the workers before reloading. If a bind fails, check the configured address and port or use `port = 0` for an isolated instance.

## Troubleshooting

Run these commands with the same `KPM_ROOT` as the affected instance.

| Symptom | First checks |
| --- | --- |
| The CLI cannot find the daemon | Run `kpm doctor` and check `$KPM_ROOT/run/daemon.log`. |
| A worker stays in `BACKOFF` or reaches `FATAL` | Run `kpm info NAME` and `kpm logs NAME --tail 50`. Check the command, dependencies and exit code. |
| Disk logs are incomplete | Compare two `kpm --json status` snapshots. Rising `log_queue_rejected_bytes` indicates rejected payloads. Rising `log_disk_errors` indicates failed writes. Check disk capacity and permissions. |
| A saved change has no effect | Run `kpm check` and restart the affected program with `kpm restart NAME` when an interruption is acceptable. |

## Development and tests

### Project layout

| Path | Responsibility |
| --- | --- |
| [`src/domain/`](src/domain/) | Program specifications, dependency ordering, worker naming, Cron, and restart policy. These modules use no file, network, or process I/O. |
| [`src/application/`](src/application/) | The supervisor owns live workers and their effective program snapshots. This layer plans lifecycle operations and reconciles saved configuration with the runtime. |
| [`src/adapters/`](src/adapters/) | CLI commands, the JSON control protocol, endpoint discovery, and the HTTP dashboard. |
| [`src/infrastructure/`](src/infrastructure/) | KCL storage, Supervisor INI import, POSIX process launch, logging, and artifact downloads. |
| [`src/shared/`](src/shared/) | Byte strings, command parsing, and JSON encoding shared by other modules. |
| [`tests/`](tests/), [`examples/`](examples/), [`tools/`](tools/) | Component and end-to-end tests, sample configurations, and standalone utilities. |

A **program** is the desired configuration. A **worker** is one supervised instance with the configuration version it is running. A **group** selects programs for a shared operation. Changes to dependency ordering, matching schedules, or restart policy belong in the domain layer. The application layer supplies runtime inputs such as timestamps and invokes infrastructure operations. Infrastructure modules depend on the domain and shared code, so control protocol changes stay at the edge.

### Run the checks

Run from the checkout. The end-to-end suite builds its own binary and helpers unless `KPM_BIN` points to a prebuilt binary.

```sh
export KPM_K=/path/to/k
"$KPM_K" run ./check.k

# Exercise installer retries with real curl against a local HTTPS server.
python3 tests/install.py

# Hold a large log reply unread while other control clients make requests.
python3 tests/control_io.py "$HOME/.local/bin/kpm"
python3 tests/autostart.py "$HOME/.local/bin/kpm"

# Check module boundaries and run load tests against an installed binary.
python3 tests/architecture.py
python3 tests/load.py "$HOME/.local/bin/kpm" --seconds 30
python3 tests/load.py "$HOME/.local/bin/kpm" --seconds 3600
```

The load test runs 100 workers, including 10 log writers, and 20 status clients. Its acceptance targets are status P95 ≤ 200 ms, supervision loop P99 ≤ 250 ms, and RSS variation ≤ 8 MiB, with file descriptors returning near baseline and zero log disk errors.

GitHub Actions builds the patched K compiler on each native platform and runs the runtime tests, module boundary checks, log queue regression and `check.k`. The standalone installer pins the release tag, source commit and SHA-256 digest for each archive.

## Log queue verification

Queued and in-flight writes share a 4 MiB budget. Each allocation includes the header, payload, path and terminating byte. Run the frozen checks from the repository root with Git history available.

```sh
python3 verification/verify.py
```

- **TLC** checked capacity, accounting, FIFO order and completion counts across two finite models with 203 and 2,922 distinct states.
- **CBMC** verified allocation arithmetic for all 64-bit input values under the LP64 layout with `PATH_MAX` set to 1,024 and 4,096. Both checks reached all nine coverage goals.

The checks cover the queue model and size calculation. Disk durability and thread scheduling fairness remain outside their scope. See the [Chinese report](verification/README.md) for prerequisites and limits, or inspect the [results](verification/results.txt) and [model](specs/tla/Queue.tla).

## Publishing

A manual run of the **Release** workflow builds and tests all three archives by default. To publish, update the version in `src/kpm_core.k`, merge to `main`, then run the workflow on `main` with `publish` enabled. Pushing a matching `vX.Y.Z` tag also triggers publication. Once all three builds pass, the workflow uploads the archives and `SHA256SUMS` and publishes the release. After publication, verify the checksums and tagged commit before updating the version, commit and three `bundle_digest` values in `install.sh` on `main`.

## License

kpm is released under the [MIT License](LICENSE). Vendored code retains its own notices for [Cordis](vendor/cordis/LICENSE) and [K](vendor/klang/LICENSE), including the [Apache license text](vendor/klang/LICENSE-APACHE).
