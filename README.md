# kpm

English · [简体中文](README.zh-CN.md)

kpm is a process supervisor for macOS and Linux, written in [K](https://github.com/kense-labs/klang). It runs dependency-ordered services and scheduled jobs, restarts failed workers, and exposes per-worker logs and process status.

[Install](#install) · [Quick start](#quick-start) · [Use cases](#use-cases) · [Performance](#performance) · [CLI reference](#cli-reference) · [Development](#development-and-tests)

## Install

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

The standalone installer uses the pinned v0.2.1 binary bundle on **macOS arm64** (macOS 13+), **Linux arm64** (glibc 2.38+) and **Linux x86_64** (glibc 2.34+). The binary install requires `curl`, `tar` and `shasum` or `sha256sum`. On Windows, run the installer inside a glibc-based Linux distribution under WSL 2. [Release bundles](https://github.com/kense-labs/kpm/releases/tag/v0.2.1)

```sh
export PATH="$HOME/.local/bin:$PATH"
kpm version
```

The default prefix is `~/.local`. To change it, append `--prefix DIR` to the final `sh` command. The installer resumes interrupted archive downloads when the server supports byte ranges, verifies SHA-256, and switches `PREFIX/bin/kpm` only after kpm and both helpers are ready. It keeps previous bundles under `PREFIX/libexec/kpm`.

Intel macOS and standalone installs with `KPM_K` build from the pinned source release and need Git and a C compiler. A checkout builds its own source. Builds use the pinned K v0.2.2 compiler download unless you supply a compatible local compiler with `KPM_K`.

```sh
# Build a checkout with an existing K compiler.
KPM_K=/path/to/k ./install.sh --prefix "$HOME/.local"
```

## Quick start

This uses a private instance root and asks the OS for a free control port.

```sh
export KPM_ROOT="$(mktemp -d /tmp/kpm-demo.XXXXXX)"
printf 'server { port = 0 }\n' > "$KPM_ROOT/kpm.kcl"

kpm add --name demo --no-autostart --startsecs 0 -- \
  /bin/sh -c 'echo hello-kpm; exec /bin/sleep 300'
kpm check
kpm start demo
kpm list
kpm logs demo --tail 20
kpm --json info demo
kpm shutdown
```

`start` starts a local background daemon when needed. The daemon's own output is in `$KPM_ROOT/run/daemon.log` and the demo worker writes to `$KPM_ROOT/logs/demo.log`.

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

The standalone installer downloads a kpm release bundle and skips compilation on the three platforms below. The table compares compressed archive sizes in bytes. Script and checkout traffic are excluded. [K v0.2.2 compiler archives](https://github.com/kense-labs/klang/releases/tag/v0.2.2) · [kpm v0.2.1 bundles](https://github.com/kense-labs/kpm/releases/tag/v0.2.1)

| Platform | Source install compiler archive | Standalone kpm bundle | Archive bytes saved |
| --- | ---: | ---: | ---: |
| macOS arm64 | 10,673,006 | 273,438 | 97.4% |
| Linux arm64 | 18,585,016 | 264,191 | 98.6% |
| Linux x86_64 | 15,656,368 | 257,052 | 98.4% |

### Daemon under load

Both release binaries ran three 30-second trials on the same Apple M6 (macOS arm64). Each trial ran 100 workers, including 10 log writers, with 20 concurrent clients polling status over loopback. The P95 column is the median of the three per-trial percentiles.

| Release | Status P95 median | Status P95 range | Supervision loop P99 |
| --- | ---: | ---: | ---: |
| v0.2.0 | 13.13 ms | 13.03–13.14 ms | 20 ms |
| v0.2.1 | 13.08 ms | 10.43–13.18 ms | 20 ms |

The measured ranges overlap. In all six trials, file descriptors returned to 206, sampled daemon RSS varied by 0 KiB, and log disk errors were zero. Run the same workload from the checkout with the unpacked release binary and its helpers.

```sh
python3 tests/load.py /path/to/unpacked/kpm --seconds 30
```

### Soak comparison with OxMgr

The comparison uses a kpm source build and the published Rust OxMgr v0.6.0 binary. Both supervise 100 workers. Ten workers emit a 200-byte line about every 20 ms, and 20 clients each issue ten full-roster requests per second over loopback. The harness forces one worker failure every 30 seconds and checks recovery, retained log records, and shutdown. Daemon CPU and RSS exclude the workers and the client. [OxMgr v0.6.0](https://github.com/Vladimir-Urik/OxMgr/releases/tag/v0.6.0)

Each implementation ran for 15 minutes in sequence on the same Apple M6 Mac (macOS arm64). kpm used 35.1% less daemon CPU and 80.0% less median RSS. Its graceful shutdown took 1.154 seconds. Both recovered all 29 injected failures, served about 180,000 valid roster requests with zero request errors, and shut down without leaving child processes.

| Metric | kpm source build | OxMgr v0.6.0 |
| --- | ---: | ---: |
| Daemon CPU (% of one core) | 6.90% | 10.63% |
| Daemon RSS median | 3.77 MiB | 18.86 MiB |
| Full-roster wire P95 | 1.77 ms | 1.28 ms |
| Full-roster P95 including JSON decode and validation | 2.05 ms | 2.16 ms |
| Time until all workers are ready | 1.136 s | 0.375 s |
| Median injected-failure recovery | 56.62 ms | 38.30 ms |
| Graceful shutdown | 1.154 s | 20.200 s |

The native roster responses have different fields. Median payloads were 21,544 bytes for kpm and 147,680 bytes for OxMgr. Both preserved well-formed retained log records without sequence gaps. kpm rotated all ten writers during the run. OxMgr v0.6.0 checks log size before spawning a worker. [OxMgr log rotation source](https://github.com/Vladimir-Urik/OxMgr/blob/v0.6.0/src/logging.rs)

A separate 30-second run per build compared the released kpm v0.2.1 to the optimized source build on the same 100-worker workload. Full-roster wire P95 fell from 12.77 ms to 1.60 ms. Daemon CPU went from 6.20% to 6.43% of one core.

Run on an otherwise idle POSIX host with Python 3.8 or later. The macOS measurements also use `ps` and `lsof`. Leave `RUST_LOG` unset to use the same OxMgr log level.

```sh
bench_prefix=$(mktemp -d)
KPM_K=/path/to/k-v0.2.2 ./install.sh --prefix "$bench_prefix"
python3 tests/compare_oxmgr.py --kpm "$bench_prefix/bin/kpm" \
  --oxmgr /path/to/oxmgr --seconds 900 --crash-every 30 \
  --restart-delay 0 --shutdown-timeout 45 --progress-every 60 --output soak.json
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

# Check module boundaries and run load tests against an installed binary.
python3 tests/architecture.py
python3 tests/load.py "$HOME/.local/bin/kpm" --seconds 30
python3 tests/load.py "$HOME/.local/bin/kpm" --seconds 3600
```

The load test runs 100 workers, including 10 log writers, and 20 status clients. Its acceptance targets are status P95 ≤ 200 ms, supervision loop P99 ≤ 250 ms, and RSS variation ≤ 8 MiB, with file descriptors returning near baseline and zero log disk errors.

## License

[MIT](LICENSE).
