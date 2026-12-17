# kpm

[English](README.md) · 简体中文 · [MIT 许可证](LICENSE) · [GitHub Actions](https://github.com/kense-labs/kpm/actions/workflows/release.yml) · [Releases](https://github.com/kense-labs/kpm/releases/latest)

[<picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kense-labs/klang/ad64ed9f26e07003457a73787f367782e673134b/docs/logo/badge-k-language-zh-dark.svg"><img src="https://raw.githubusercontent.com/kense-labs/klang/ad64ed9f26e07003457a73787f367782e673134b/docs/logo/badge-k-language-zh-light.svg" alt="使用 K 语言编写（.k）" height="28"></picture>](https://github.com/kense-labs/klang)

kpm 是用 [K](https://github.com/kense-labs/klang) 编写的 macOS 和 Linux 进程管理器。它能按依赖顺序启动服务、运行定时任务、重启异常退出的进程，并提供实例状态和日志。

[安装](#安装) · [快速开始](#快速开始) · [使用案例](#使用案例) · [性能数据](#性能数据) · [CLI 操作手册](#cli-操作手册) · [开发与测试](#开发与测试) · [配置与运维](#配置与运维) · [故障排查](#故障排查) · [形式化验证](#日志队列验证)

## 安装

### 安装 v0.2.3 发行版

在任意目录复制执行下面的命令。安装脚本下载成功后才会运行。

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

独立安装脚本在 **macOS arm64**（macOS 13.3 或更高版本）、**Linux arm64**（glibc 2.38 或更高版本）和 **Linux x86_64**（glibc 2.34 或更高版本）上使用固定的 v0.2.3 二进制包。二进制安装需要 `curl`、`tar`，以及 `shasum` 或 `sha256sum`。Windows 用户可以在 WSL 2 中的 glibc Linux 发行版里运行安装命令。 [发行包](https://github.com/kense-labs/kpm/releases/tag/v0.2.3)

```sh
export PATH="$HOME/.local/bin:$PATH"
kpm version
```

默认安装到 `~/.local`。如需指定位置，在最后一条 `sh` 命令后加上 `--prefix DIR`。服务器支持字节范围请求时，安装器可以续传归档。通过 SHA-256 校验且 kpm 和两个辅助程序全部就绪后，才会切换 `PREFIX/bin/kpm`。之前的安装保留在 `PREFIX/libexec/kpm`。

基于官方 K v0.8.3 构建时使用定期进程轮询。此前的 v0.2.2 发行包在 macOS 使用 kqueue，在 Linux 上使用 epoll 和守护进程可用的 pidfd。`kpm --json status` 中的 `process_events` 表示当前事件后端是否启用，`log_queue_high_water_bytes` 表示日志队列占用的峰值字节数，`log_queue_rejected_bytes` 表示队列累计拒收的日志内容字节数。用原版 K 编译器构建时采用周期性进程轮询。发行包也可在启动守护进程前设置 `KPM_PROCESS_POLL=1` 强制轮询。运行时补丁归档包含固定的 K 提交、许可证和重建方法。 [K 进程事件源码](https://github.com/kense-labs/kpm/releases/download/v0.2.2/klang-v0.2.2-proc-events-source.tar.gz)

### 构建 main 分支的当前版本

上方独立安装脚本使用固定发行版。在 Intel Mac 上或显式设置 `KPM_K` 时，独立脚本会编译固定发行版的源码。源码构建需要 Git 和 C 编译器。默认会下载 K v0.8.3，也可以设置 `KPM_K` 指向兼容的本地编译器。

```sh
git clone --branch main https://github.com/kense-labs/kpm.git
cd kpm
./install.sh --prefix "$HOME/.local"
export PATH="$HOME/.local/bin:$PATH"
kpm version
```

## 快速开始

复制下面的命令即可启动独立的临时实例。子 Shell 会保留当前终端的实例设置，由系统分配空闲端口，示例结束时自动关闭临时实例。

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

进程列表中应显示 `RUNNING`，日志中应出现 `hello-kpm`。首次启动时，kpm 会按需启动后台守护进程。如需保留现场，请去掉 `trap` 行并在子 Shell 内打印 `$KPM_ROOT`。后续操作（包括 `kpm shutdown`）都要指定该实例目录。

## 使用案例

### 扩容依赖缓存的邮件队列

示例用休眠进程代替缓存和邮件 worker，便于本地演练。启动 `queue` 会先启动 `cache`。调整队列大小后，重启整个程序以应用新的实例数量。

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

JSON 输出会列出 `queue-0`、`queue-1` 和 `queue-2`，日志会打印它们的编号及队列名 `mail`。

### 预览 Supervisor 迁移

先预览报表任务和分组的转换结果，再导入到独立实例。dry-run 会输出 KCL，且实例目录仍不存在。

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

任务日志会打印 `daily summary`，保留其中的空格。

## 性能数据

### 安装下载量

下列平台的独立安装直接下载 kpm 发行包，省去编译。表中统计压缩包字节数，安装脚本和 Git 流量另计。 [K v0.2.2 编译器归档](https://github.com/kense-labs/klang/releases/tag/v0.2.2) · [kpm v0.2.2 发行包](https://github.com/kense-labs/kpm/releases/tag/v0.2.2)

| 平台 | 源码安装所需的编译器归档 | kpm v0.2.2 发行包 | 减少的归档字节占比 |
| --- | ---: | ---: | ---: |
| macOS arm64 | 10,673,006 | 293,412 | 97.3% |
| Linux arm64 | 18,585,016 | 280,413 | 98.5% |
| Linux x86_64 | 15,656,368 | 277,643 | 98.2% |

### 启动与进程监督

性能测试在同一台运行 macOS 27.2.1 的 Apple M6 上进行。kpm 使用 v0.2.2 的 macOS arm64 发行二进制。每种布局启动新守护进程 5 次，取就绪时间中位数。

| 100 实例布局 | v0.2.2 就绪时间中位数 |
| --- | ---: |
| 100 个独立程序 | 213.43 ms |
| 4 个程序，各 25 个实例 | 228.96 ms |
| 100 个程序组成依赖链 | 1,346.23 ms |
| 99 个程序依赖同一个前置程序 | 1,256.91 ms |

依赖用例为最上游的程序设定了 1 秒 `startsecs`。自动启动最多允许 24 个尚未确认的启动或 `pre_start` 钩子。依赖方须等前置程序的全部实例就绪。手动 `start` 和 `restart` 遇到首个失败便返回。

每种规模先测 8 秒空闲，再按每秒 200 次完整列表请求测 8 秒。CPU 按单核计，P95 包含已完成响应的解码和校验时间。

| 实例数 | 空闲 CPU | 列表解码 P95 | 完成请求 |
| ---: | ---: | ---: | ---: |
| 100 | 0.25% | 1.14 ms | 1,600 / 1,600 |
| 400 | 1.00% | 3.61 ms | 1,600 / 1,600 |
| 1,000 | 2.62% | 5.51 ms | 1,600 / 1,600 |

1,000 实例时，从计划发出请求到收到响应的 P99 为 15.04 毫秒。macOS 为进程事件队列使用一个描述符。Linux 启用事件时还为每个被跟踪的进程持有一个 pidfd。

### 日志压力

四轮独立测试每轮 6 秒，10 个写入者分别产生每秒 0.1、2、10 MB 的日志，以及每秒 2 → 20 → 2 MB 的突发流量。测试程序跟随文件轮转，捕获了全部写入记录。每轮都完成 1,200 次列表查询，并向慢读客户端完整返回 900 kB 的日志回复。在每秒 10 MB 的测试中，列表解码 P95 为 1.65 毫秒，守护进程 CPU 占单核的 35.33%。

### main 分支的日志内存分配

每条日志在内容之后紧接着存放实际路径。在 macOS arm64 上，128 字节内容加 64 字节路径的单次分配量从 1,176 字节降至 217 字节，减少 81.5%。这个比例仅适用于该示例，实际节省量取决于路径长度和平台。

另一次 30 秒负载测试使用 100 个工作进程和 20 个状态客户端，共采集 5,797 个样本。状态查询 P95 为 1.65 毫秒，监督循环 P99 为 20 毫秒，RSS 增长 32 KiB。文件描述符数量在测试前后均为 206，日志磁盘错误为零。详见[回归测试](tests/log_queue.c)和[负载测试](tests/load.py)。

### 与 OxMgr 的浸泡对照

两个版本依次各跑 900 秒，均管理 100 个实例。其中 10 个实例约每 20 毫秒写入 200 字节，20 个客户端分别每秒在本地回环地址请求 10 次完整列表，每 30 秒注入一次进程退出。每轮均恢复全部 29 次故障，返回 180,001 条有效响应，请求错误为零，保留的日志序号连续，正常关停后无残留子进程。CPU 和 RSS 只统计守护进程。 [OxMgr v0.6.0](https://github.com/Vladimir-Urik/OxMgr/releases/tag/v0.6.0)

| 指标 | kpm v0.2.2 | OxMgr v0.6.0 |
| --- | ---: | ---: |
| 全部实例就绪 | 0.218 s | 0.386 s |
| 完整列表报文 P95 | 0.79 ms | 1.28 ms |
| 完整列表含解码和校验 P95 | 1.57 ms | 1.90 ms |
| 守护进程 CPU，占单核比例 | 6.26% | 8.81% |
| 守护进程 RSS 中位数 | 6,592 KiB | 19,920 KiB |
| 注入故障恢复中位数 | 43.14 ms | 21.53 ms |
| 正常关停 | 0.066 s | 20.256 s |

原生列表响应的字段不同，报文大小中位数按表格顺序为 21,642 和 147,778 字节。测试沿用各自的日志策略。kpm 在写入时轮转，OxMgr v0.6.0 在启动实例前检查日志大小。 [OxMgr 日志轮转源码](https://github.com/Vladimir-Urik/OxMgr/blob/v0.6.0/src/logging.rs)

在源码目录用 Python 3.8 或更高版本运行，两个辅助程序与解包后的 kpm 放在同一目录。保持 `RUST_LOG` 未设置。macOS 测量还用到 `ps` 和 `lsof`。 [已发布的原始基准归档](https://github.com/kense-labs/kpm/releases/download/v0.2.2/kpm-v0.2.2-benchmark-results.tar.gz)

```sh
python3 tests/benchmark_lifecycle.py /path/to/v0.2.2/kpm startup \
  --repeat 5 --output startup.json
python3 tests/compare_oxmgr.py --kpm /path/to/v0.2.2/kpm \
  --oxmgr /path/to/oxmgr --order kpm,oxmgr --seconds 900 --workers 100 \
  --writers 10 --clients 20 --hz 10 --crash-every 30 --restart-delay 0 \
  --shutdown-timeout 45 --progress-every 60 --output soak.json
```

## CLI 操作手册

```text
kpm [--root DIR] [--server HOST:PORT] [--token TOKEN] [--json] [--async] COMMAND
```

全局选项可放在子命令前，或放在子进程的可执行文件前。`add` 和 `update` 可用 `--` 标记子进程命令的起点。读到子进程的可执行文件后，剩余参数原样传给子进程。

| 全局选项 | 用途 |
| --- | --- |
| `--root DIR` | 指定实例目录。缺省时依次使用 `KPM_ROOT`、`$HOME/.kpm`，没有 `HOME` 时使用 `./.kpm`。 |
| `--server HOST:PORT` | 连接已有的控制端点，例如 `127.0.0.1:10086` 或 `[::1]:10086`。指定端点后会跳过本地 daemon 启动。 |
| `--token TOKEN` | daemon 配置了 token 时，用于验证控制请求。 |
| `--json` | 以 JSON 输出 daemon 响应。`check` 等本地命令仍输出文本。用法错误写入标准错误。 |
| `--async` | 让 `start`、`stop`、`restart`、`remove` 或 `ota` 先返回操作 ID，用 `operation ID` 查询结果。 |
| `-h`、`--help` | 显示所选命令的用法。用 `kpm help import supervisor` 查看嵌套命令的帮助。 |
| `--version` | 显示 CLI 版本，也可以运行 `kpm version`。 |

### 子命令

| 命令 | 用途 |
| --- | --- |
| `daemon` | 在前台运行守护进程，适合交给系统服务管理器或观察诊断输出。 |
| `check` | 校验本地配置，按依赖顺序输出程序名。 |
| `doctor` | 检查本地配置、监听地址、token 设置、daemon 是否可用以及程序数量。 |
| `list`、`ls` | 列出当前实例及其状态。 |
| `add [OPTIONS] -- COMMAND [ARG ...]` | 新建程序。在线新增时按 `autostart` 决定是否立即启动，离线新增在 daemon 下次启动时生效。 |
| `update NAME [OPTIONS] [-- COMMAND [ARG ...]]` | 保存程序配置。重启受影响的实例后应用新启动配置。 |
| `start TARGET` | 启动目标及其依赖，恢复显式停止后暂停的调度。 |
| `stop TARGET` | 停止目标并暂停调度。按程序停止时，先逆序停止依赖该程序的下游程序。 |
| `restart TARGET` | 重启选中的实例。按程序重启会应用实例布局变化，并恢复此前在运行的下游程序。 |
| `remove TARGET [--cascade]`、`rm TARGET [--cascade]` | 从配置删除程序、`@组名` 或 `all`。`--cascade` 同时删除依赖目标的下游程序。 |
| `logs TARGET [--tail N]` | 跨当前日志和轮转文件查看每个实例的末尾 `N` 行，默认 100 行。 |
| `info [TARGET]` | 查看指定目标的实例详情。JSON 包含 `config_version` 和 `desired_version`。 |
| `status` | 显示 daemon PID、实际端口、版本、实例数量、进行中的操作，以及控制循环和日志计数。 |
| `operation [ID]` | 查询指定操作或最近一次操作。状态为 `pending`、`succeeded` 或 `failed`。daemon 保留最近 32 个已完成结果。 |
| `reload` | 在空闲时重新读取 `kpm.kcl`。仍有子进程或启动前钩子在运行时可能返回 `busy`。变更监听地址或端口需要重启 daemon。 |
| `shutdown` | 按依赖逆序停止实例和 daemon，默认全局截止时间为 10 秒。 |
| `import supervisor FILE [--dry-run] [--replace]` | 导入受支持的 Supervisor 配置。`--dry-run` 输出预计生成的 KCL，保持实例目录原状。`--replace` 更新同名程序。 |
| `ota URL` | 下载 HTTPS 文件到 `ROOT/run/ota.fetch`，限制 20 秒和 64 MiB。下载后可另行安装。 |
| `version`、`help [COMMAND ...]` | 显示版本或命令帮助。 |
| `completion bash\|zsh\|fish` | 输出对应 shell 的补全脚本。 |

`start`、`stop`、`restart`、`logs` 和 `info` 支持程序名、实例名、`@组名` 和 `all`。建议用引号包裹组目标，例如 `'@edge'`。未指定 `--server` 时，`list`、`info`、`logs`、`status`、`start`、`stop`、`restart` 和符合条件的 `ota` 会在需要时启动本地 daemon。编辑配置时优先交给在线 daemon，离线时使用相同的实例锁更新文件。

退出码 `0` 表示成功，或 daemon 已接受异步请求。`1` 表示操作失败，`2` 表示用法错误。`operation` 查询成功时也可能返回 `state: failed`，脚本应读取状态字段来判断操作结果。

### 程序选项

| 选项 | 用途和默认值 |
| --- | --- |
| `--name NAME` | `add` 的程序名，默认为可执行文件的基本名。`update` 的第一个参数是现有程序名。 |
| `--cwd DIR` | 工作目录。相对路径以实例根目录为准。 |
| `--env KEY=VALUE` | 添加环境变量，可重复使用。 |
| `--autostart`、`--no-autostart` | 启用或关闭初始启动，默认启用。设为 `--no-autostart` 的定时任务到期仍会运行。 |
| `--autorestart unexpected\|true\|false` | 根据退出码决定是否重启、退出后总是重启，或保持退出状态。默认 `unexpected`。 |
| `--exitcodes CODES` | 逗号分隔的 1 到 8 个预期退出码，默认 `0`。 |
| `--startsecs N` | 持续运行达到该秒数后视为就绪，默认 1 秒。 |
| `--stopsecs N` | 强制停止前的宽限时间，默认 5 秒。 |
| `--numprocs N` | 创建 1 到 64 个实例，默认 1 个。 |
| `--process-name TEMPLATE` | 实例命名模板，支持 `{name}`、`{num}`、`{total}` 和 `{group}`。 |
| `--group NAME` | 加入进程组，可通过 `@NAME` 选择。 |
| `--depends NAME` | 要求另一程序先就绪，可重复指定。 |
| `--pre-start CMD` | 启动前执行钩子。钩子成功后才启动实例。 |
| `--post-start CMD`、`--post-stop CMD` | 就绪后或收到停止请求并退出后，后台执行对应钩子。 |
| `--every-secs N` | 按时间间隔再次运行，`0` 关闭间隔调度。 |
| `--cron EXPR` | 按 UTC 调度。五段精确到分钟，六段的首段为秒。 |
| `--health-cmd CMD` | 健康检查命令，检查成功时实例标记为 `HEALTHY`。 |
| `--health-every N` | 健康检查间隔，默认 5 秒。 |
| `--backoff-ms N` | 失败重试的初始退避毫秒数，默认 1,000。 |
| `--retry-limit N` | 限制启动失败次数。`0` 表示继续由抖动策略限制。 |
| `--priority N` | 已满足依赖的程序按数值从小到大启动，默认 999。 |
| `--user USER` | 用指定系统账号运行程序、程序钩子和健康检查。切换身份需要 daemon 有相应权限。 |

`--` 后提供的新命令会替换原可执行文件和参数。`update --env` 与 `update --depends` 会追加条目。删除条目时编辑 KCL，待实例停止后重载。扩缩容或更改实例名需执行程序级重启。

### 常用操作

```sh
# 保存并应用程序配置。
kpm update web --startsecs 2 --numprocs 3
kpm restart web
kpm --json info web

# 提交异步重启并查看最近一个操作的结果。
kpm --json --async restart web
kpm --json operation

# 停止组内程序，然后预览和执行 Supervisor 导入。
kpm stop '@edge'
kpm import supervisor examples/supervisor.ini --dry-run
kpm import supervisor examples/supervisor.ini --replace

# 手动修改配置后，在全体实例停止时校验并重载。
kpm stop all
kpm check
kpm reload
kpm start web
```

Supervisor 导入支持 `command`、`directory`、`autostart`、`autorestart`、`startsecs`、`stopwaitsecs`、`numprocs`、`priority`、`startretries`、`user`、`cron`、`stdout_logfile`、`process_name`、`exitcodes`、`environment` 和组成员关系。参数及环境变量中的引号用于保留值边界。示例 INI 指定 `user=nobody`，请先查看 dry-run 输出，在启动前确认使用哪个账号。

## 配置与运维

可从 [examples/stack.kcl](examples/stack.kcl) 开始。实例根目录包含 `kpm.kcl` 和 `run/`，默认把实例日志写入 `logs/`。程序和日志的相对路径以根目录为准。支持的 KCL 区块为 `server`、`storage`、`program` 和 `event_hook`。字符串可以使用 `env("NAME")` 和 `concat(...)`。`event_hook` 以 daemon 身份运行，从标准输入读取 JSON。程序或钩子需要管道或重定向时，请显式调用 Shell。

默认监听 `127.0.0.1:10086`。在 `server` 中把端口设为 `0` 后，由操作系统分配端口，可通过 `status` 查询。Unix socket 位于 `run/k.sock`，权限为 `0600`。控制协议每次发送一行 JSON 请求，返回一行 JSON 响应。`GET /` 提供状态页。`GET /logs/PROGRAM` 升级为 WebSocket 后会以二进制帧发送新增输出。非回环监听要求配置 token。HTTP 和 WebSocket 请求用 `Authorization: Bearer TOKEN` 认证。TCP 监听使用明文传输，远程访问时请使用可信网络或加密隧道。

进程状态包括 `STOPPED`、`STARTING`、`RUNNING`、`HEALTHY`、`STOPPING`、`BACKOFF`、`EXITED` 和 `FATAL`。依赖实例须通过 `startsecs` 并达到 `RUNNING` 或 `HEALTHY`，下游才会启动。显式 `stop` 暂停间隔任务和 Cron，显式 `start` 恢复。Cron 按 UTC 匹配。日和周同时受限时，匹配任一项即可。同一实例在同一时间槽最多运行一次。

stdout 和 stderr 合并写入日志，达到 1 MiB 时轮转并保留一个 `.1` 文件。磁盘日志和 WebSocket 帧保留原始字节。JSON 日志文本将无效 UTF-8 字节替换为 `�`。控制请求和配置文件的上限均为 1 MiB，日志查询的原始内容上限为 2 MiB，每份配置最多有 4,096 个实例。

### 环境变量

| 变量 | 用途 |
| --- | --- |
| `KPM_ROOT` | CLI 的默认实例根目录。 |
| `KPM_K` | 指定安装器和测试套件使用的 K 编译器。 |
| `KPM_BIN` | 让端到端测试使用已有的 kpm 二进制。 |
| `KPM_RUNAS`、`KPM_DETACH` | 覆盖子进程启动器和 daemon 分离工具的路径。默认从 kpm 实际二进制所在目录查找。 |
| `KPM_OTA_CA` | `ota` 使用的 CA 证书包路径，默认使用系统 CA。 |
| `KPM_PROGRAM`、`KPM_PROCESS_NAME`、`KPM_PROCESS_NUM`、`KPM_PROCESS_TOTAL` | daemon 注入的实例元数据，实例编号从 0 开始。 |

### 升级、回退和卸载

更换安装版本前，先关停每个受影响实例根目录的 daemon。需要回退时，先记录当前软链接的目标。可重新执行[安装命令](#安装)获取固定发行版，或在更新后的仓库执行 `./install.sh` 构建当前源码。

```sh
readlink "$HOME/.local/bin/kpm"
kpm --root /path/to/instance shutdown

# 重新安装后校验配置并启动实例。
kpm --root /path/to/instance check
kpm --root /path/to/instance list
```

回退时先关停当前 daemon，把 `PREFIX/bin/kpm` 指向此前记录的目标，再执行 `check` 并启动 daemon。迁移前请保留一份 `kpm.kcl` 备份。早期 JSON 配置需要备份并转换为 KCL。卸载时先停 daemon，再删除安装软链接和 `PREFIX/libexec/kpm` 下的构建目录。实例数据保留在原根目录。

排查问题时先运行 `doctor`，再查看 `run/daemon.log` 和 `--json info TARGET`。若 `reload` 返回 `busy`，请先停止实例。若监听失败，检查配置中的地址和端口，或为独立实例设置 `port = 0`。

## 故障排查

先确认当前终端的 `KPM_ROOT` 指向需要排查的实例。

| 现象 | 建议操作 |
| --- | --- |
| CLI 找不到守护进程 | 运行 `kpm doctor`，查看 `$KPM_ROOT/run/daemon.log`。 |
| 工作进程反复进入 `BACKOFF` 或停在 `FATAL` | 运行 `kpm info NAME` 和 `kpm logs NAME --tail 50`，检查启动命令、依赖和退出码。 |
| 磁盘日志不完整 | 对比两次 `kpm --json status` 的输出。`log_queue_rejected_bytes` 增长表示有日志内容被拒收，`log_disk_errors` 增长表示写入失败。检查磁盘空间和写入权限。 |
| 已保存的配置没有生效 | 先运行 `kpm check`，再选择可中断服务的时间执行 `kpm restart NAME`。 |

## 开发与测试

### 项目结构

| 路径 | 职责 |
| --- | --- |
| [`src/domain/`](src/domain/) | 程序规格、依赖排序、实例命名、Cron 和重启策略。领域模块不执行文件、网络或进程 I/O。 |
| [`src/application/`](src/application/) | 维护运行实例和它们的生效配置，编排启停与重启，将已保存的配置与运行状态协调起来。 |
| [`src/adapters/`](src/adapters/) | CLI、JSON 控制协议、控制端点发现和 HTTP 状态页。 |
| [`src/infrastructure/`](src/infrastructure/) | KCL 存储、Supervisor INI 导入、POSIX 进程启动、日志和制品下载。 |
| [`src/shared/`](src/shared/) | 可复用的字节字符串、命令解析和 JSON 编码。 |
| [`tests/`](tests/)、[`examples/`](examples/)、[`tools/`](tools/) | 组件和端到端测试、示例配置以及独立辅助工具。 |

**程序**是期望配置，**实例**是受监督的运行单元，保留当前生效的配置版本，**组**用于批量选择程序。依赖排序、调度匹配和重启策略在领域层实现。应用层提供时钟等运行输入并调用基础设施。基础设施依赖领域和共享模块，控制协议的变动集中在适配层。

### 运行测试

在源码目录运行。端到端套件会自行构建二进制和辅助程序，也可以用 `KPM_BIN` 指向现有的 kpm。

```sh
export KPM_K=/path/to/k
"$KPM_K" run ./check.k

# 通过本地 HTTPS 服务验证 curl 重试和续传。
python3 tests/install.py

# 保持大日志回复未读，验证其他控制连接继续响应。
python3 tests/control_io.py "$HOME/.local/bin/kpm"
python3 tests/autostart.py "$HOME/.local/bin/kpm"

# 检查模块依赖边界，并对已安装版本运行负载测试。
python3 tests/architecture.py
python3 tests/load.py "$HOME/.local/bin/kpm" --seconds 30
python3 tests/load.py "$HOME/.local/bin/kpm" --seconds 3600
```

负载测试运行 100 个实例，其中 10 个持续写日志，另有 20 个并发状态查询客户端。验收线为查询 P95 ≤ 200 ms、监督循环 P99 ≤ 250 ms、RSS 波动 ≤ 8 MiB、文件描述符恢复至接近基线，且日志磁盘错误为 0。

GitHub Actions 在三个原生平台上编译带进程事件补丁的 K 编译器，运行运行时测试、模块边界检查、日志队列回归测试和 `check.k`。独立安装脚本固定发行标签、源码提交和三个压缩包的 SHA-256 值。

## 日志队列验证

排队中和正在写入的日志共用 4 MiB 预算。每条日志按头部、内容、实际路径和终止符的总长度分配内存。请在保留 Git 历史的仓库根目录运行已冻结的检查。

```sh
python3 verification/verify.py
```

- **TLC** 检查队列容量、额度记账、先进先出顺序和处理计数。两个有限模型分别覆盖 203 和 2,922 个不同状态。
- **CBMC** 在 LP64 布局下分别使用 1,024 和 4,096 两种 `PATH_MAX` 上限，验证分配函数的全部 64 位输入范围。两次检查均达到全部 9 个覆盖目标。

验证范围限于日志队列模型和分配计算，未覆盖磁盘持久性或线程调度公平性。工具依赖和验证边界见[验证报告](verification/README.md)，也可直接查看[运行记录](verification/results.txt)和[模型源码](specs/tla/Queue.tla)。

## 发布流程

在 GitHub Actions 的 **Release** 工作流中，默认手动运行只构建并测试三个平台的压缩包。发布前先更新 `src/kpm_core.k` 中的版本号，合入 `main`，再从 `main` 运行工作流并勾选 `publish`。也可以推送与程序版本一致的 `vX.Y.Z` 标签。三个平台全部通过后，工作流会上传压缩包和 `SHA256SUMS` 并公开发行版。发布后，核对校验清单和标签指向的提交，再更新 `main` 中 `install.sh` 的版本、提交和三个 `bundle_digest`。

## 许可证

kpm 采用 [MIT 许可证](LICENSE)。仓库保留了 [Cordis](vendor/cordis/LICENSE) 和 [K](vendor/klang/LICENSE) 的原始授权声明，以及 [Apache 许可证文本](vendor/klang/LICENSE-APACHE)。
