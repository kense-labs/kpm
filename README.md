# kpm

kpm 是用 K 写成的进程管理器，对标 [schiplat/super](https://github.com/schiplat/super) 的核心契约：一个守护进程拉起子进程，命令行通过本机 TCP 上的一行 JSON 管理它们。它是仓库里的一个 K 程序，不改编译器，也不是 Cordis 插件。

默认控制面是 `127.0.0.1:9102`（Super 用 9002，两者可以同时跑）。配置是 JSON，因为 K 标准库有 JSON、没有 TOML。

## 和 Super 的对应关系

| Super | kpm |
|---|---|
| 单二进制里的 `superd` 与 `super` | `kpm daemon` 与 `kpm` |
| TOML 或 REST | `kpm.json`，以及 TCP 上的一行 JSON |
| `depends_on`、按优先级的启动顺序 | 有。启动带上依赖，停止带上依赖它的程序。依赖要先到 `RUNNING` 或 `HEALTHY`（过了 `startsecs`），还在 `STARTING` 时不会拉起下游 |
| `numprocs`、`process_name`、`SUPER_PROCESS_NUM` | 有。模板是 `{name}` `{num}` `{total}` `{group}`，环境变量是 `KPM_*` |
| `autorestart`：`unexpected` / `true` / `false` | 有。信号死亡是 `128+信号`，算作意外退出 |
| `exitcodes`、`startsecs`、`stopsecs` | 有。未写 `startsecs` 时默认 1 秒（Super 默认 10） |
| 启动前、启动后、停止后钩子 | 有，同步执行 |
| 事件钩子（JSON 从标准输入送入） | 有命令钩子。没有 webhook |
| 进程组 | `@组名` |
| `import supervisor` | 有，只覆盖常用键 |
| doctor、list、add、start、stop、restart、remove、logs、info、shutdown | 有 |
| 抖动窗口 | 有。窗口内退出次数达到阈值则进入 `FATAL` |
| 令牌 | 配置了 `token` 时每个请求都要带 |

明确不做：许可证、插件 C ABI、内嵌 Dashboard、OTA、cgroup 隔离、WebSocket 日志、完整 cron 表达式、Unix 套接字、按 `user` 做 setuid。`user` 只记在配置里。`health_cmd` 只把状态从 `RUNNING` 标成 `HEALTHY`，不作为启动门槛。`every_secs` 是按秒的间隔，不是 cron。日志追加到文件，超过 1MiB 时改名为 `.1`；内存里只留最近约 32KiB。

## 命令

全局选项写在子命令前面：`--root DIR`、`--server HOST:PORT`、`--token TOKEN`、`--json`。

```
kpm daemon
kpm check
kpm doctor
kpm list
kpm add [--name NAME] [--cwd DIR] [--env K=V] [--no-autostart]
        [--autorestart unexpected|true|false] [--exitcodes 0,1]
        [--startsecs N] [--stopsecs N] [--numprocs N]
        [--process-name TPL] [--group G] [--depends NAME]
        [--pre-start CMD] [--post-start CMD] [--post-stop CMD]
        [--every-secs N] [--health-cmd CMD] [--health-every N]
        [--backoff-ms N] [--retry-limit N] [--priority N] [--user USER]
        -- COMMAND ARG...
kpm update NAME [同样的标志]
kpm start|stop|restart TARGET
kpm remove TARGET
kpm logs TARGET [--tail N]
kpm info [TARGET]
kpm status
kpm reload
kpm shutdown
kpm import supervisor FILE [--dry-run] [--replace]
kpm version
```

`TARGET` 可以是程序名、进程名、`all` 或 `@组名`。状态名沿用 Super：`STOPPED`、`STARTING`、`RUNNING`、`HEALTHY`、`STOPPING`、`BACKOFF`、`EXITED`、`FATAL`。

守护进程没在跑时，`add`、`update`、`remove`、`import` 只改 `kpm.json`。它在跑时，这些修改走 TCP，由守护进程写回配置。`reload` 在仍有子进程时拒绝。导入时如果守护进程还在，需要先停掉再 `kpm reload`。

根目录按 `KPM_ROOT`、`--root`、`$HOME/.kpm` 的顺序决定。配置是 `$root/kpm.json`，日志是 `$root/logs/<进程>.log`，pid 是 `$root/run/kpm.pid`。`port` 为 0 时绑定临时端口，并把端口写到 `$root/run/port`，不写回配置。

## 构建与运行

本仓库不带 K 编译器。用已经装好的 `k`，下面记为 `$KPM_K`。

```sh
export KPM_K=/path/to/k
"$KPM_K" build --offline -O1 -o "$HOME/bin/kpm" kpm.k
mkdir -p /tmp/kpm-demo
cp examples/stack.json /tmp/kpm-demo/kpm.json
"$HOME/bin/kpm" --root /tmp/kpm-demo daemon
```

另一个终端：

```sh
"$HOME/bin/kpm" --root /tmp/kpm-demo list
"$HOME/bin/kpm" --root /tmp/kpm-demo check
"$HOME/bin/kpm" --root /tmp/kpm-demo import supervisor examples/supervisor.ini --dry-run
"$HOME/bin/kpm" --root /tmp/kpm-demo shutdown
```

## 端到端测试

`check.k` 是入口，不是 `k test` 会收集的 `*_test.k`。它先检查配置、依赖顺序和重启策略，再编译并拉起真实的 `kpm daemon`，只用另一进程里的 `kpm` 命令走 TCP：错误令牌、`add`、`start`、日志里出现 `/bin/echo` 的输出、`stop`、`shutdown`。依赖和连续失败用 `/bin/sleep` 与 `/bin/sh`。成功时打印一行 `ok`。

在克隆下来的仓库根目录执行：

```sh
export KPM_K=/path/to/k
"$KPM_K" run check.k
```

`KPM_K` 指向 `k` 可执行文件。已有编好的 kpm 时可以设置 `KPM_BIN`，测试就不再次编译守护进程。
