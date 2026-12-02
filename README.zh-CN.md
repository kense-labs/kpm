# kpm

[English](README.md) · 简体中文

kpm 是用 [K](https://github.com/kense-labs/klang) 编写的 macOS 和 Linux 进程管理器。它能按依赖顺序启动服务、运行定时任务、重启异常退出的进程，并提供实例状态和日志。

[安装](#安装) · [快速开始](#快速开始) · [使用案例](#使用案例) · [性能数据](#性能数据) · [CLI 操作手册](#cli-操作手册) · [开发与测试](#开发与测试)

## 安装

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

独立安装脚本在 **macOS arm64**（macOS 13 或更高版本）、**Linux arm64**（glibc 2.38 或更高版本）和 **Linux x86_64**（glibc 2.34 或更高版本）上使用固定的 v0.2.1 二进制包。二进制安装需要 `curl`、`tar`，以及 `shasum` 或 `sha256sum`。Windows 用户可以在 WSL 2 中的 glibc Linux 发行版里运行安装命令。 [发行包](https://github.com/kense-labs/kpm/releases/tag/v0.2.1)

```sh
export PATH="$HOME/.local/bin:$PATH"
kpm version
```

默认安装到 `~/.local`。如需指定位置，在最后一条 `sh` 命令后加上 `--prefix DIR`。服务器支持字节范围请求时，安装器可以续传归档。通过 SHA-256 校验且 kpm 和两个辅助程序全部就绪后，才会切换 `PREFIX/bin/kpm`。之前的安装保留在 `PREFIX/libexec/kpm`。

Intel macOS 或在独立安装时指定 `KPM_K`，会从固定版本的源码构建，需要 Git 和 C 编译器。在源码仓库中运行脚本会构建当前源码。构建默认下载固定的 K v0.2.2，也可以通过 `KPM_K` 指定本地兼容的编译器。

```sh
# 在源码目录内使用现有 K 编译器构建。
KPM_K=/path/to/k ./install.sh --prefix "$HOME/.local"
```

## 快速开始

用临时目录创建独立实例，由操作系统分配空闲的控制端口。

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

`start` 会在需要时启动本地后台 daemon。daemon 自身的输出位于 `$KPM_ROOT/run/daemon.log`，示例进程的输出位于 `$KPM_ROOT/logs/demo.log`。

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

下列三个平台的独立安装直接下载 kpm 发行包，省去编译。表中统计压缩包的字节数，安装脚本和 Git 流量另计。 [K v0.2.2 编译器归档](https://github.com/kense-labs/klang/releases/tag/v0.2.2) · [kpm v0.2.1 发行包](https://github.com/kense-labs/kpm/releases/tag/v0.2.1)

| 平台 | 源码安装所需的编译器归档 | 独立安装的 kpm 发行包 | 减少的归档字节占比 |
| --- | ---: | ---: | ---: |
| macOS arm64 | 10,673,006 | 273,438 | 97.4% |
| Linux arm64 | 18,585,016 | 264,191 | 98.6% |
| Linux x86_64 | 15,656,368 | 257,052 | 98.4% |

### 守护进程负载

两个发行版在同一台 Apple M6（macOS arm64）上各运行三轮，每轮 30 秒。每轮运行 100 个实例，其中 10 个写日志，另有 20 个客户端并发通过本地回环地址轮询状态。表中的 P95 中位数取自三轮各自的 P95。

| 发行版 | 状态查询 P95 中位数 | 状态查询 P95 范围 | 监督循环 P99 |
| --- | ---: | ---: | ---: |
| v0.2.0 | 13.13 ms | 13.03–13.14 ms | 20 ms |
| v0.2.1 | 13.08 ms | 10.43–13.18 ms | 20 ms |

两个版本的实测范围重叠。六轮测试中文件描述符数均回到 206，守护进程 RSS 采样波动为 0 KiB，日志磁盘错误为 0。可以在源码目录对解包后的发行版运行同一负载，两个辅助程序需与 kpm 位于同一目录。

```sh
python3 tests/load.py /path/to/unpacked/kpm --seconds 30
```

### 与 OxMgr 的浸泡对照

对照使用从源码构建的 kpm，以及用 Rust 实现的 OxMgr v0.6.0 正式二进制。两边各管理 100 个实例，其中 10 个每约 20 ms 写入一条 200 字节日志。20 个客户端分别每秒在本地回环地址查询 10 次完整进程列表。测试每 30 秒使一个实例退出，验证恢复、保留的日志记录和关停。守护进程 CPU 与 RSS 独立于子进程和客户端统计。 [OxMgr v0.6.0](https://github.com/Vladimir-Urik/OxMgr/releases/tag/v0.6.0)

两个实现依次在同一台 Apple M6 Mac（macOS arm64）上各运行 15 分钟。kpm 的守护进程 CPU 少 35.1%，RSS 中位数少 80.0%，正常关停用时 1.154 秒。两边都恢复了 29 次注入故障，各完成约 18 万次有效列表请求，0 请求错误，退出后无残留子进程。

| 指标 | kpm 源码构建 | OxMgr v0.6.0 |
| --- | ---: | ---: |
| 守护进程 CPU，占单核比例 | 6.90% | 10.63% |
| 守护进程 RSS 中位数 | 3.77 MiB | 18.86 MiB |
| 完整列表报文 P95 | 1.77 ms | 1.28 ms |
| 完整列表含 JSON 解码及校验的 P95 | 2.05 ms | 2.16 ms |
| 全部实例就绪时间 | 1.136 s | 0.375 s |
| 注入故障恢复中位数 | 56.62 ms | 38.30 ms |
| 正常关停 | 1.154 s | 20.200 s |

两边的原生列表返回不同字段，报文大小中位数分别为 21,544 字节和 147,680 字节。两边保留的日志记录均完整且序号连续。kpm 在运行中为全部 10 路日志轮转，OxMgr v0.6.0 在启动 worker 前检查日志大小。 [OxMgr 日志轮转源码](https://github.com/Vladimir-Urik/OxMgr/blob/v0.6.0/src/logging.rs)

另用同一 100 实例负载对 kpm v0.2.1 发行版和优化后的源码构建各跑 30 秒。完整列表报文 P95 从 12.77 ms 降到 1.60 ms，守护进程占单核比例从 6.20% 变为 6.43%。

在空闲的 POSIX 主机上用 Python 3.8 或更高版本运行。macOS 测量还需要 `ps` 和 `lsof`。保持 `RUST_LOG` 未设置，以使用默认日志级别。

```sh
bench_prefix=$(mktemp -d)
KPM_K=/path/to/k-v0.2.2 ./install.sh --prefix "$bench_prefix"
python3 tests/compare_oxmgr.py --kpm "$bench_prefix/bin/kpm" \
  --oxmgr /path/to/oxmgr --seconds 900 --crash-every 30 \
  --restart-delay 0 --shutdown-timeout 45 --progress-every 60 --output soak.json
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

# 检查模块依赖边界，并对已安装版本运行负载测试。
python3 tests/architecture.py
python3 tests/load.py "$HOME/.local/bin/kpm" --seconds 30
python3 tests/load.py "$HOME/.local/bin/kpm" --seconds 3600
```

负载测试运行 100 个实例，其中 10 个持续写日志，另有 20 个并发状态查询客户端。验收线为查询 P95 ≤ 200 ms、监督循环 P99 ≤ 250 ms、RSS 波动 ≤ 8 MiB、文件描述符恢复至接近基线，且日志磁盘错误为 0。

## 许可证

[MIT](LICENSE)。
