# 正式交付独立审查

这是首轮候选 R1 的审查报告。以下归档、性能和三门数据只属于 R1。随后整改的逐项裁决见[历史签收](release-signoff.md)；当前归档、接收方法及资格范围见[限定平台首版交接](first-delivery.md)。

**裁决：指定配置的发布候选通过三门及迁移消费；不授予全平台、无条件的正式基础库资格。** 独立审查以 `9e62e2ab5e67e83ae3db9335ee2a92402130d763` 为基线，资格属于其上的整改工作树，不属于原 HEAD。对象包括全部生产包、Linux C 后端、资格替换、外部消费及构建发布工具。仅限 Linux x86_64、Cangjie Daily `1.3.0-alpha.20261126001016`、本报告列明的纯 combined 和 Linux 静态选配。不增加 P4，不把文件 M1–M36 授予其他资源种类。历史签收未用作本轮通过依据。

## 审查矩阵与读取方式

下面的分区记录按文件列出已检查的规范、实现、现有断言、最小反例、影响和验收条件。行号默认指审查基线；复审指出的是整改中的特定版本。**源码成立、定向实测、整套资格、发布批准是不同结论。** 一项修改即使通过历史矩阵，也不能关闭未执行或未追踪的义务。

[基线 307 个版本化文件索引](audit/baseline-files.tsv)给出每个路径的包和对应分区报告；它是导航，不是 307 项测试通过。另见[规范逐条补读及边界](audit/contract-delta.md)。
按发现编号定位修复、真实外部断言和不能外推的范围，见[整改与验收索引](audit/closure.md)。

R1 的归档（本地 `dist/oros-linux-x86_64-daily/oros-linux-x86_64-daily.tar`，不入 Git）、[公开回执](../../evidence/daily/oros-linux-x86_64-daily/receipt.json)、[逐场景](../../evidence/daily/oros-linux-x86_64-daily/scenarios.tsv)与[逐义务结果](../../evidence/daily/oros-linux-x86_64-daily/matrix.tsv)均保留，不覆盖。新检出可按[发布与 API 指南](api.md)及 `scripts/release_runner.py`、`scripts/release_export.py` 生成自己的候选。原始机器日志不在归档中。

| 生产范围 | 关键路径与验收边界 | 逐文件记录 |
|---|---|---|
| bytes、path、text、binary、encoding、serialization、json、toml、config、csv、cli 等纯包 | TOML 路径经 config 展平；URI 到 HTTP 请求目标；字段/字节位置和资源限额 | [纯值与工具](audit/pure-data.md) |
| io：同步、组合、内存 I/O | 原始前缀 → 聚合进度；父停止、子关闭／升级、实际退役、公开结果 | [托管 I/O](audit/managed-io.md)、[独立终结复审](audit/composite-review.md) |
| io：ProviderEngine、contracts | 资源绑定 → 登记 → 真实终结 → 卸载 → 结果可见。见下表 | `src/core/src/io/{engine,contracts,engine_test}.cj` |
| fs、Linux File／Stream／Combined、C ABI | fd 归属、每代原因、读写前缀、真实 join；共享宿主必须同时跑真实文件和流 | [Linux I/O](audit/linux-io.md) |
| process、net、resolver | 观察停止不是回收；UDP 空报文不是 EOF；resolver 只在显式选配时工作 | [进程与网络](audit/process-net.md) |
| time、concurrent、testing、HTTP | 时间域与注销；脚本化输入的真实前缀；连接、请求体、响应体的所有者 | [时钟、取消与 HTTP](audit/http-time.md) |
| 验收与构建 | 故障窗口、负编译原因、运行回执、跨目录打包、外部加载 | [消费夹具逐文件验真](audit/consumer.md)、[构建和发布证据](audit/release.md) |
| 非生产全仓 | 每个示例、维护工具、治理与提案文档的作用、阅读范围及其证据不能证明什么 | [非生产清单](audit/nonproduction.md) |

## 最优先的 ProviderEngine 终结路径

| 义务 | 基线反例、影响 | 整改与可证伪的断言 |
|---|---|---|
| SR-CLOSE-RESERVE：有效 deadline 后仍须释放 | `ProviderEngine.checkDeadline` 用 `clock.now()` 取域；`terminal` 又在关闭意图前求停止。让同域时钟仅在构造后抛出，首个 `close` 就能在接管终结前退出。 | 构造时缓存域；外域同步拒绝而不变资源；同域先置 Closing、登记作用域，再安装信号。在读钟回调重入 `length` 必须已见 Closed。Async 重复观察同一原异常，Direct 原 Error；禁排空、实际 close 与拆卸各一次。见 `terminalClockFailureRetiresBeforeObservation`。 |
| ASYNC §2.5：继承已锁存、尚未投递的祖先停止 | 只订阅直接父 notifier，会漏掉祖先的既存状态。叶子本可在祖先已取消时获得排空许可；首次修复的独立复审发现了此回归。 | 在登记父订阅后、开放 `terminalReady` 前，在宿主锁外读取递归状态。`nestedCloseObservesStopBeforeDeliveryReachesParent` 用排在首位的回调阻塞实际通知，验证叶子仍收到 `Cancelled(0)`／禁排空，与只关闭一次。独立复审确认交错可区分旧实现。 |
| 绑定前的所有权 | `bindFile` 原先提交绑定后才构造公开外观；此处分配失败时调用者仍按失败回滚，而宿主已持有同一资源。 | 与 stream 共用先构造外观、再 attach 和提交的事务。`fileViewRefusalLeavesBindingInCallerOwnership` 检查未 attach、同一 binding 可重试、最终只释放一次。不把注入点说成实际耗尽内存。 |
| 公开回调的同步重入、唤醒注销失败 | `now()` 同步等待自身终结，或等待尚需该终结停止的读，均会阻塞释放；`cancelWake()` 在注销后抛错可能使操作不再封存。 | D-016 按宿主已掌握的状态保守拒绝同线程同步等待，不猜 provider 的未来；兄弟绑定、其他观察者、已封存只待权威归还的请求仍能等待。在同绑定读也能独立完成的反例中，拒绝观察后原字节不变，真正完成后同一回调重读成功。注销错误、stop 与真实释放错误分别检查顺序和进度。具名断言见[整改索引](audit/closure.md)。 |

## 微基准

`bench/src/main.cj` 是外部消费方。指定 Daily、release 模式、生产原生归档；预热一批后测七批，逐批核对校验和。计时不含进程启动、开文件、构造引擎与打印。下表均为同一基准输入、中位数 ns/op；[HEAD 原始值](../../bench/baseline.tsv)与[最终候选原始值](../../bench/candidate.tsv)分别保留。

| 操作（每批次数） | HEAD | 最终候选 | 本轮中位数变化 |
|---|---:|---:|---:|
| 读一个 ASCII rune（4096），校验 397312 | 517.6 | 247.1 | −52.3% |
| 归一化含 128 个重复组件的路径（64），校验 32768 | 84784.5 | 68456.3 | −19.3% |
| 真实文件 Direct `readAt` 4096 字节（64），校验 268352 | 208643.4 | 235902.4 | +13.1% |

文件第一次对比慢 13.1%，但七批范围重叠。为区分代码差异与运行次序，使用原来的两个 release 二进制、相同输入文件和 SDK，按 `ABBA BAAB` 交错启动八个进程（A 为 HEAD）。各组四个进程中位数再取中位数：文件读 HEAD 244086.7、候选 226379.5 ns/op，方向反转；不能认定文件读有稳定回退或加速。另两项交错结果分别为 529.5 → 231.2 与 93475.3 → 66893.2。见[交错原始样本](../../bench/paired.tsv)。未测吞吐上限、尾延迟、RSS 或跨 SDK。

重跑：载入所列 Daily；新建恰含 4096 个 ASCII `a` 的可写文件；`bash src/platforms/linux/build_native.sh "$work/native"`；`(cd bench && OROS_NATIVE_DIR="$work/native" cjpm build --target-dir "$work/bench")`；`"$work/bench/release/bin/main" "$work/input"`。

## 运行中的反证及修复

- 首轮冻结候选：核心包 7 项定向测试通过、22 项未选；外部 `bytes`、`sync`、`path`、`tools`、`url` 与微基准运行通过。另一次仅验证宿主的冻结构建有 4 项通过。不同快照不累加为一次资格统计。
- 将 `terminalClockFailureRetiresBeforeObservation` 的同一测试移植到原 HEAD（只补测试所需 import）：真实运行 `FAILED: 1`，首个故障是时钟回调内本该拒绝的 `length()` 成功。整改后测试通过，不以编译失败作反证。
- 首次全 Daily 暴露两种不同问题：阻塞 FFI 占住混合夹具的执行线程；C 与托管日志分别缓冲导致 M36 不能证明次序。分别改用零时限原生谓词查询及协作等待、同一有锁输出通道；`stream-mixed-exit`、`shutdown-final`、两个 M36 场景在同一后续快照通过。原矩阵接受新 M36 轨迹，并拒绝五种各只移动一个关键事件的错序；未删减或重排真实记录。
- 发布收据的定向自测验证了移除符号报告、混入私有构建清单、两个构建产生相同但错误的规范包或原生许可均被拒绝。这个模拟门只验证校验器，不能签收库。
- 新增八项增量编码转换、JSON `Reader`／`Writer` 接口、显式字段映射以及 CLI 子命令与补全。最终冻结候选的 `json_stream` 在静态与迁移后的 combined 模式均通过：交替嵌套数组／对象 2,049 层，在调用者给出的精确限额下可解析并写回；深度或条目限额减一会报对应错误，超限输出不会先写出前缀。解析仍构造 `Value` 树，不是常量空间的事件流。
- 一次中间候选已真实跑完三门：`common=113 daily=97 packaging=100 scenarios=184 matrix=95 artifacts=95 overlays=6 logs=188`。其 tar SHA-256 为 `9c8acff63d0b49b1772572096c325a55188beb0c31a947b7063a9a379ff8cbba`，迁移目录校验 167 项，实际重链并运行 `PASS http-core`（确认装载所附 `liboros.so`）及 `PASS linux-process`。该包先于后续深度、时钟和双层 HTTP 租约整改，不是当前发布批准。
- 更新后的 `stream-mixed-exit`、`shutdown-final`、`nm-m6-notify`、`m36-reissue`、`nm-m36-byte-peak` 同版通过；对真实文件 M36 同一代交换 worker 退役／copy、copy／ack、ack／publish、authority return／公开观察四对事件，以及重复一次 copy，矩阵均拒绝。该证明不覆盖非委托路径或 TCP。
- HTTP 独立复核发现响应正文 opener 可在另一任务调用 close 时同步等待借用的请求正文。现先封闭两层接纳、通知两层取消，最后等两层真实归还。相应 `core` 测试通过，借用的 pipe 仍可由原所有者使用。`net-hint-read-error`、`net-final-hint`、`resolver-notify-fault` 另证原始 Error 和一次实际 destroy；resolver 的两次观察是重放，不声称并发 follower 实测。
- M25 的两条轨迹在同版定向通过：创建者丢弃句柄并离开任务体；原生已生成的同代记录始终扣留时，作用域和 shutdown 均等待、额度未归还、未发生复制或 ack，独立 watchdog 按预期结束。另一进程延迟交付同代真实记录，放行后 scope 返回原值、操作返回 `Closed(0)`、额度归零。长期实测仍为 `partial`。不变量的理由是没有可信记录就不能从 pending 执行 copy/ack/封存、仍占槽不能结束绑定、尚未 ack 的原生记录不能通过 quiescent；它不依赖经过的时间。
- 在一次后续 Daily 中，184 个场景成功但 M7 次序判据拒绝，整门按失败处理。原因是 M7 的托管观察写 stdout、原生阶段写同步 trace：分开缓冲可令日志看似逆序。整改将四个托管 M7 观察也写入原有资格 trace；保留真实阻塞点以及严格跨层顺序，不通过分别数日志行绕过。
- 后一轮 Daily 在 `stream-cause-partial` 拒绝，未签发：等待子任务抵达真实原生读时在 FFI 阻塞了托管调度。四类流资格谓词改为零时限查询及协作让步，保留原始 `1`／`0`／负 errno、5 秒超时与同代身份。独立复审又发现并修正了 `streamExhaustedShutdown` 的同类调用；生产等待协议未改。同步补测另以底层零 seek、原始位置和真实读窗区分 Buffered／Limited 的内外组合。

## 最终同源码验收

| 检查 | 观察结果 |
|---|---|
| `scripts/release_runner.py`：一次 Daily、两次独立生产打包 | 三门均成功；115 个共同输入、97 个 Daily 专属、103 个打包专属、6 个 overlay。188/188 核心测试通过，无跳过；184/184 场景、95/95 矩阵行通过，188 份日志受门控。 |
| 同源码、同制品 | Daily 源清单 SHA-256 `0713cc96c3051f862238fbc7402cb52f09ae764dacef7a4577bbd4a7427c8cb5`；两个生产源清单均为 `2447a7b55f9366c8e23d167e51cf7a173f13c003f82224bce20aa323cffd1115`；两份 95 项制品清单均为 `08f8b9e075c28ab51e3a3fb875114954ddeb9056b0dd1280148af7a2ca91bd38`。 |
| `scripts/release_export.py`，实际搬迁后校验和重链 | 导出 35,665,920 字节、214 个普通成员；迁移后逐项核对 213 个 payload。独立运行 `http-core`、`json-stream`、`encoding-stream`，均确认动态加载迁移目录内的 `liboros.so`；以包内原生静态库重链运行 `linux-process`，四项均通过。 |
| 公开归档 SHA-256 | `2b14dc1d93bd3e8fc97566c990793c88927075d460061a950fa73873d54a6fb4`。公开的源码、场景、矩阵、制品与微基准清单可用同目录 `sha256sum -c SHA256SUMS` 核对。 |
| 封装勘误 | 先前导出的归档 `6f53ce0ef14bb9a3178b7b3cdf518d7fe9eb3d92113046cbe5db9a3685bd3691` 已被上行归档取代。三门输入完全相同；沿用同一锚点重新导出。逐成员核对后仅 `README.txt`（创建独立构建目录的命令）和 `SHA256SUMS` 有变化，其余 212 个成员内容与元数据一致。实际执行新 README 的两个例子以及两个流式 combined 消费者均通过；分别漏掉两个指南或两个新示例的 manifest／源码共六种负控均被拒绝。 |

**剩余边界。** M25 实测证明了记录持续扣留下的有限窗口，以及放行后的唯一退役；永久缺席另据状态不变量论证，不能写成无界时长实测。分区报告中带版本的 `fail`、`partial`、`not-run` 是发现时的裁决；须按[整改索引](audit/closure.md)与本轮证据逐项对照，而不是用全绿覆盖。未签发其他 SDK／架构、跨版 ABI、native combined、TLS 或 P4；本地生成的候选没有上传制品仓或打发布标签。
