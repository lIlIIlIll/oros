# 进程管线

`oros.process` 定义进程策略，不链接原生 provider。Linux POSIX 后端默认不编入 `oros_linux`。需要它的消费包在 `[package]` 中设置 `override-compile-option = "--cfg=orosProcess=enabled,orosHttpFiles=disabled"`，导入 `oros_linux.LinuxProcessEngine` 并链接生产静态归档。覆盖 `--cfg` 时须列出两个选择值；不覆盖时均由 `src/platforms/linux/src/cfg.toml` 默认关闭。见 [`examples/process_policy`](../../examples/process_policy) 和 [`examples/process`](../../examples/process)。

## 输入和输出

- `ProcessCommand` 接受绝对 POSIX `Path`、含明确 `argv[0]` 的 `Args` 和 `Environment`。参数与环境只按字节逐项传递；不调用 shell、不搜索 `PATH`、不继承环境。参数中的分号、变量写法和空字符串没有特殊含义；嵌入 NUL 在启动前拒绝。
- `startPipeline` 返回写入首级的 stdin、末级 stdout 和所有级合并的 stderr。手工操作沿用 `StreamViews` 的作用域规则。写完关闭 stdin 来发送 EOF；`closeStreams` 停止尚在途的端点 I/O 并归还管道，不等待或转移子进程。多个等待者可以独立观察同一子进程。
- `capturePipeline` 在接纳后保存输入快照，同时写入 stdin、排空 stdout 和 stderr。`ProcessCaptureLimits.totalBytes` 只约束两路输出前缀的总容量。`maxInputBytes` 限制单次输入；`maxCaptureBytes` 约束**所有活跃捕获**，每笔按输入字节、两路前缀容量和两个 `chunkBytes` 工作缓冲之和一次预留。超前缀上限仍排空并报告实际观察量和 `overflow`。某一路读错保留其前缀和原错，另一输出仍独立排空。
- `ProcessLaunchError` 的 `stage` 是从零开始的失败阶段；子进程结果分别是 `ProcessExit.Exited(code)` 和 `ProcessExit.Signalled(number)`。非零退出可与捕获溢出或 I/O 失败同时存在。

## 显式受管单命令

D-045 的 `runTool` 独占单次执行，区别于普通管线观察。调用者在 `spawnScoped` 中提供环境、输入、保留与观察限额、同域期限。`SearchPath` 仅按该环境的 PATH 逐项尝试，空项指向指定基准目录；仅启动前 `ENOENT`、`ENOTDIR`、`EACCES` 可继续。无脚本解释器时不经 shell 重试。实际退出 127 与启动失败分开。

Linux 在启动认领前仲裁撤销，认领后接管真实结果。原始 PID 在组信号授权封闭前保持可等待，失权立即禁发。停止时关闭输入并请求 TERM，100 ms 后仍需收尾则 KILL，250 ms 后撤销管道。正常退出后若仍持管，100 ms 时主动清组即记 `DrainTimeout`，最迟 1000 ms 后撤销管道。逃逸进程不受控。返回前等待三路退役和原子进程真实回收或明确失权。期限不是安全回收的返回上界。详见[策略和结果](api.md#单命令受管执行)。

## 四个独立事实

| 事实 | 观察方式 |
| --- | --- |
| 可执行文件已启动 | `startPipeline`／`capturePipeline` 返回；失败管线不返回部分句柄 |
| 某级已退出 | `ProcessChild.waitExit`；该级关闭 stdout 的时间可以更早，后代持有写端时 EOF 可以更晚 |
| 原始 PID 已回收 | `waitReaped`，或非等待的 `isReaped`；冲突的外部 wait 不算回收成功，报告 `ProcessWaitError` |
| 父侧管道已退役 | 手工端点显式关闭或 `closeStreams`；捕获结果保证三路均已收尾且每一级退出已观测 |

`IOOptions` 的 token 和同域 deadline 只终止本次 `waitExit`／`waitReaped`／`waitResult`。它们不关闭管道、不取消后台捕获，也不发 `SIGTERM`／`SIGKILL`。需要保持系统的可等待 `SIGCHLD` 策略，不在其他代码中回收本引擎的 PID。

`shutdown` 停止接纳，对显式受管调用提出 `EngineStopped`。普通捕获停止继续排空：先关闭各会话的父侧 stdin，再收拢父侧读取端。读到真实 EOF 与被引擎停止是不同的捕获终态。引擎等待捕获任务、所有原始子进程的回收或已记录的所有权故障，以及 provider 的独立退出确认。仍在运行的原始子进程可以让停机一直等待。普通管线不发终止信号；关闭最后一个读端后，再写该管道的子进程可能收到 `SIGPIPE`。

资格与当前验证状态见 [`PROC-*`](../acceptance/TRACEABILITY.md#p2-04-进程管线义务) 和 [`PROGRESS.md`](../engineering/PROGRESS.md)。
