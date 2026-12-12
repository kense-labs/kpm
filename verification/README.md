# 日志队列验证报告

在提交 `4585ab13aaf92b1319cb08bef1f2c1feefa513e0` 上，TLC 的四项不变量均为 **sync**。CBMC 对两种路径上限的判定均为 **VERIFIED**。用户已确认规则。原始检查未发现反例，两套检查均未发现绕过验证的改动。见[运行记录](results.txt)。

## 复现

在包含上述提交及其父提交的仓库根目录运行。需要 Git、Python 3、Bash、Perl、curl、Java 11+（实测 21）、CBMC 6.11.0 和 C 编译器。可用 `JAVA` 指定 Java。CBMC 从 PATH 或 Kani 0.68.0 自带的 bin 目录读取。首次运行会下载固定版本的 [dmoka/skills](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede) 和经过 SHA-256 校验的 tla2tools 1.7.4。

```sh
python3 verification/verify.py
cc -fsanitize=address,undefined -pthread tests/log_queue.c -o .bmc/test-log
.bmc/test-log
```

[验证脚本](verify.py) 检查源文件与基准提交是否一致、模型锚点和冻结规则。工具缓存、临时头文件和 CBMC 日志保存在 `.bmc/`。变异测试只改副本，预期每个错误版本都触发指定检查。

## TLC 并发模型

[Queue.tla](../specs/tla/Queue.tla) 根据 [native.c](../src/infrastructure/posix/native.c) 建模。提交和取出分别在互斥锁下进行。单个写线程在锁外写文件，期间允许继续入队。写入返回后才在锁内增加处理计数并归还额度。处理完成包括写入失败。

| 配置与同名 .frozen 文件 | 提交次数 | 预算单位 | 生成状态 | 不同状态 | 剩余状态 | 深度 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| [Queue](../specs/tla/Queue.cfg) | 3 | 2 | 338 | 203 | 0 | 10 |
| [Larger](../specs/tla/Larger.cfg) | 4 | 3 | 5320 | 2922 | 0 | 13 |

两组配置均开启死锁检查，覆盖 Submit、Take、Finish 和 Done。每次提交的大小可为 1 至预算上限之间的任意整数。以下变异逐个在 Queue 配置运行，均触发对应的 VIOLATION。

| 不变量 | 结果 | native.c 行号 | Queue.tla 变异 |
| --- | --- | --- | --- |
| Capacity，已占额度不超过预算 | sync | 364–369、445–446 | 第 23 行允许超出一个单位 |
| Accounting，已占额度等于排队和写入中的日志总开销 | sync | 425–435、469 | 第 41 行完成后不归还额度 |
| FIFO，完成、写入中、待处理三段拼接后与接收序列完全一致 | sync | 425–427、466–471 | 第 24 行改为从队首插入 |
| Processed，每完成一次写入都计数 | sync | 430–434 | 第 40 行仅统计成功写入 |

结论限于上述规模和单写线程。模型将不改变队列的失败提交抽象掉，假定写入最终返回。未验证线程调度公平性、进程崩溃、持久化或分配器实际占用。预算按程序记账，释放额度与调用 free 之间存在短暂间隔。

## CBMC 分配计算

[规则 R1](bmc-rules.md) 的 SHA-256 为 `731606f85bd4998c0917787e5b5e844c2a82923cdc14f7faa3ae02967f05d3ed`。[测试入口](../bmc/allocation.c) 使用从生产代码直接提取的结构体和 log_allocation 函数。LP64 头部为 24 字节。队列用量覆盖无符号 64 位全范围，路径与内容长度覆盖有符号 64 位全范围，无输入假设或循环。有效路径长度为 1 至 PATH_MAX 减一，内容长度为 1 至 65536。长度无效或预算不足时必须返回零，否则必须返回含路径终止符的准确字节数。

| PATH_MAX | 结果 | 耗时 | 覆盖 | 变异结果 |
| ---: | --- | ---: | --- | --- |
| 1024 | VERIFIED | 0.1 s | 9/9 | CAUGHT |
| 4096 | VERIFIED | 0.1 s | 9/9 | CAUGHT |

两次均将提取头文件第 13 行的 `cost <=` 改为 `cost <`，使恰好用满预算的申请被错误拒绝，仅触发 R1。检查范围不含实际内存复制、系统调用或其他 ABI。[回归测试](../tests/log_queue.c) 另行检查真实入队、二进制内容、路径边界、原始缓冲区被覆盖后的数据和预算临界值。

## 本机测试

macOS arm64 上，64 字节路径加 128 字节内容的单次分配从 1176 字节降到 217 字节。该结果只表示请求的分配大小。30 秒负载测试中，100 个工作进程和 20 个状态客户端产生 5797 个样本，状态 P95 为 1.65 ms，监督循环 P99 为 20 ms，RSS 增长 32 KiB，文件描述符前后均为 206，日志磁盘错误为零。此轮未比较优化前后的吞吐量。
