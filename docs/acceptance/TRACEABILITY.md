# Oros 需求追踪矩阵

## D-078：SSE 完整块游标

`P3-01 / W6`，[决策](../../DECISIONS.md#d-078sse-在事件块结束空行提交续传游标)。
[历史映射](../oros/wirestack-assertions.tsv) 的 1032、1054、1058 等行仍绑定旧源码和收据。
下列断言验证改变后的行为，不是对原断言的等价重放。

| 契约差异 | 新断言与观测 |
|---|---|
| 字段结束不提交，完整纯 ID 块提交 | `decoder_test.cj` 的 `blankLineCommitsIdOnlyBlockAndEofDropsPendingId`、`lastValidIdWinsAtBlankLineAcrossByteCuts`、`everyTruncationOfAWholeEventDispatchesNothing`；`emptyIdOnlyBlockClearsWithoutDispatchAtBlankLine` 从非空游标独立验证 `id:\n\n` 清空且无事件 |
| 读取器逐字节分片与截断 | `event_reader_test.cj` 的 `everyBytePrefixCommitsOnlyAtBlockBoundaries` 在 LF、CR、CRLF 每个前缀验证纯 ID 推进、无 ID 消息继承和纯空 ID 清除；CR 已结束一行，后续 LF 不重复提交 |
| 失败读按完整块提交，重试独立 | `session_test.cj` 的 `failedBodyPrefixCommitsOnlyCompleteBlocksOnEveryFraming` 验证三种定界和纯 ID 推进；`retryHintAppliesOnceAndSubsequentBackoffDoublesToTheCap` 验证无头及 9、18、30 ms |
| 解析与发布分离 | `publication_test.cj` 两例在观察到新 ID 时同步取消；EventSource 保留游标，普通读取器异常关闭清空。`onlyDispatchedEventsResetProgressAcrossResponses` 区分纯 ID 与空数据事件 |
| 真实 GET 与手动续传 | `sse_interop.py` 的 `reuse`、`replay-eof`、`replay-truncated`、`header-reject`、`header-resume` 分别观察 3、2、2、1、2 次 GET；`http2_test.cj` 的 `peerEofKeepsTheCursorAndDiscardsTheTrailingEvent` 在第二流验证头与无 ID 事件均为 `7` |

**首轮冻结快照（仅历史对照）。** Linux x86_64 GNU、Daily `1.3.0-alpha.20261230001009` cjnative，同组 `cjpm test src/http/sse`：
旧生产源码 103 通过、6 失败、1 异常（HTTP/2 EOF 读到 `9`）；候选 110/110。
两轮首次并发编译到达外层 300 秒时限，未作测试判定；分开续编并放宽外层编译时限，单例仍限 15 秒。
以 `src/core` 为根按路径排序的 `src/**/*.cj` SHA-256 清单摘要分别为
`8db330d20175562d9d5f0440a16b2bccda36f70e0fc9bfd1b7a5bc5028d8ab94`、
`276bbb9ad11dee35bf6eacee76cad6fcc7d0a04c47292a8e783ebe953632460c`。
仅指首轮冻结树。其后 `http2_connection.cj` 与 `websocket_http2_crossclose_test.cj` 增加了 WebSocket 测试同步，
不能把首轮结果归给后续工作区。首轮结果清单未绑定 Daily 输入及 SDK，且对端清单遗漏 `http_interop.py`。

**R2 定向复验。** 重新冻结上述同步改动和两项 SSE 回归，同一 [SDK](../../evidence/wirestack/wirestack-d078-sse-cursor/sdk.txt)
下的旧实现对照仅将 `src/core/src/http/sse/` 的 `decoder.cj`、`event_reader.cj`、`http2.cj`、`session.cj`
还原为首轮旧生产源码。两组按 `LC_ALL=C` 排序的 554 项核心 `.cj` 清单摘要分别为
`052920559963293ce8484e4a7a00bc83e391462524f789c9e35c8525826921f3`（旧）、
`48208bf5c09f2cd4672d36c95963fe84b54f9aa983f2d4d5e7ca672226d2bef6`（候选）。
[同名 112 例](../../evidence/wirestack/wirestack-d078-sse-cursor/unit-cases.tsv)：旧实现 103 通过、8 失败、1 异常，
新增两例均失败；候选 112 通过，无跳过。

[五组独立对端与 Daily 定向结果](../../evidence/wirestack/wirestack-d078-sse-cursor/peer.check)：
`sse`、`sse_limits`、`sse_writer`、`h2_sse`、`h2_sse_writer` 均通过；
`net-sse-deadline` 和 `scripts/matrix.py` 对应两条表达式通过。未执行完整 Daily、协议门或制品签收。
[36 项运行摘要](../../evidence/wirestack/wirestack-d078-sse-cursor/results.sha256)相对仓外 R2 运行目录，
绑定各组 SDK、源码清单、结果及两个消费程序的摘要清单。`peer-inputs.sha256` 含 `http_interop.py` 在内的 638 项；
`daily/sources.sha256` 共 822 项。两者均针对同一冻结树核对。
[留存件校验](../../evidence/wirestack/wirestack-d078-sse-cursor/review.sha256)相对本证据目录，不代替仓外原始日志。

### D-078：协议与发布门复验

Linux x86_64 GNU、Daily `1.3.0-alpha.20261230001009` cjnative。
[首轮](../../evidence/wirestack/wirestack-d078-gates/prior-attempt.sha256) `b83a23a` 的 SSE 112/112，
但 M25 无关关闭 ACK 早于原记录扣留，矩阵 96/97，Daily 未签发；协议门在 WebSocket authority 中止。
复验输入为该提交加[四文件修复](../../evidence/wirestack/wirestack-d078-gates/changes.sha256)，不包含并行开发改动。

- **M25**：唯一 worker 已在 `BeforeClaim` 取得读请求后才注入逃逸，避免优先控制队列抢先处理另一绑定的关闭。
  原矩阵重放旧日志仍拒绝。新轮延迟交付只结算一次；永久扣留先拦截原记录，再观察另一绑定 ACK，
  外部 watchdog 以 124 结束。额外三组配对复跑均满足原判据，不将有限观察写成永久实测。
- **HTTP/2**：独立对端在首帧 SETTINGS 声明扩展 CONNECT，不再依赖客户端同时处理第二帧。
  首帧核对及十次 authority 实跑通过；完整协议门通过，810 项输入与执行副本一致。
  [专项摘要](../../evidence/wirestack/wirestack-d078-gates/focused.sha256)包含两个 WebSocket 角色、五组 SSE 对端及 M25 正反例。
- **发布**：`release_runner.py` 和 `verify_delivery.py` 通过。核心 2464/2464，消费场景 203/203，
  矩阵 97/97；两次独立打包的 167 项制品一致，正常包拒绝资格入口。`release_export.py` 导出 604 个成员，
  `relocated.sh --current` 验证静态进程与四路 combined 消费通过。不授予新平台或性能资格。

[发布摘要](../../evidence/wirestack/wirestack-d078-gates/acceptance.sha256)与专项摘要相对仓外复验目录；
首轮摘要相对原失败目录，四文件清单相对候选源码根。
[留存校验](../../evidence/wirestack/wirestack-d078-gates/review.sha256)相对证据目录。

## D-059：Socket 生命周期与操作分离

`P3-01 / WS-03`，依据 [D-059](../../DECISIONS.md#d-059socket-生命周期与操作分离)。

|义务|实现|判别断言|
|---|---|---|
|WS-SOCKET-DIAG|`SocketFailure`、`NetworkIOException`、Linux Internet 网络层|同操作不同阶段、同 errno 不同操作、停止先胜、真实收发与释放失败、端点及原原因。|
|WS-TCP-PROJECTION|`TcpConnection.failure`|交付后六种操作、其余拒绝；关闭后保留原异常身份、精确进度及双端快照。|

## D-058：UDP 控制与 DNS 传输端点

`P3-01 / WS-03`，依据 [D-058](../../DECISIONS.md#d-058udp-控制与-dns-传输端点)。

|义务|实现|判别断言|
|---|---|---|
|WS-UDP-CONTROL|`LinuxUdpSocket`、UDP 控制 v2|接纳前无阶段，控制失败保留绑定本端、errno、原原因与有效前缀；成员失败回滚。|
|WS-DNS-LOCAL|`DnsClient`、`DnsError.localAddress`|静默 UDP 及 TC 后 TCP 断流与对端端口相符，未交付不虚构端点，取消与超时保留原因。|

## D-057：Linux Internet socket 失败阶段

`P3-01 / WS-03`，依据 [D-057](../../DECISIONS.md#d-057internet-socket-创建失败阶段)。

|义务|实现|判别断言|
|---|---|---|
|WS-SOCKET-STAGE|`ol_net_req_seal`、端点创建结果、`NetworkIOException.socketFailure`（D-059 取代单一阶段）|同 errno 跨阶段、无阶段对照、停止和晚错、顺序拨号原因顺序。|
|WS-SOCKET-OPTION|TCP、UDP 与接收配置|逐系统调用失败、准确关闭与后续成功；不兼容目标负编译，已接受策略独立于调用方。|

### D077-FILTER：通用向量筛选失败恢复

依据 [D-077](../../DECISIONS.md#d-077vector-构造迭代受控-frozen-与单遍-removeif-契约)。
`102051d` 的[通用路径](../../src/core/src/collection/vector.cj)委托 `ArrayList.removeIf`，
谓词判断偶数、在元素 4 抛错，输入 `0,1,2,3,4,5` 变成 `1,3,2,3,4,5`，旧迭代器仍有效。
`-O0`、`-O2` 外部调用方均复现。原候选该项 `fail`，原计时不外推修复版。

**独立行为复核：`pass`，限本次修复。** Linux x86_64 GNU，Daily `1.3.0-alpha.20261225001009`。
以 `102051d` 为底，只替换 `src/core/src/collection/` 下两项，SHA-256 如下：

- `vector.cj`：`e597616f29b2bbf8789137c6e38d2008ec63df5eddd8484ce1c12e26fdd3873d`
- `vector_test.cj`：`f678ce9144afad35074fc1f1b854bdf7501e3536dbc1dd5674e2a91bacce0abd`

[包内回归](../../src/core/src/collection/vector_test.cj) `vectorFilterFailureAfterMovingReferences`
核对 `1,3,4,5` 的对象身份、异常原对象、旧迭代器失效、恢复追加和无命中保留迭代资格；
`vectorOptionalFilterKeepsUnvisitedTail` 区分 `None` 与未处理项；`vectorGenericCapacityAndFastPaths`
复抛已捕获的 `OutOfMemoryError`，不代表持续内存耗尽时的运行保证。两档集合包各 97 项通过。
独立消费方 `Vector<Node>` 穷举长度 0–8 的全部掩码及每个抛错位置，两档各 511 组成功、3,586 组抛错，
核对回调顺序、重入拒绝、保留项及尾段身份、迭代与后续修改。仓外 `SHA256SUMS` 摘要
`874c909a8b469e56f62ad13ee3fe95f8047bfe71e09b1d9764c817a2b9ab93c6`。
独立检视认可在 `finally` 一处移除 `[write, read)`，不重复调用谓词，不引入暂存数组；
§2.5 统一度量 `not-run`。`cjcompat` 对修复前后静态库判 API 兼容、ABI 不兼容，须重编。

**性能仍未签收。** 同版 `-O2` 跨包调用方在独立服务器 CPU 12、NUMA 0 轮换原版、修复版及标准库，
每类保留 12 窗，共拒绝 6 窗。每臂每窗 5 个整进程样本、预热后 7 个进程内样本，
校验和均为 `3655688489566208`。按样本合并后取中位数，修复版 / 标准库（整进程、进程内）：
`Int32` 1.023、1.036；`UInt64` 0.938、0.679；双字段值类型 0.938、0.928；双字段引用类型 1.149、1.031。
值类型进程内修复版 / 原版为 2.712，分批中位数从 7.26 到 25.69 ms，尚不能归因于单一操作。
仓外 `checks.sha256` 摘要 `35d46b3cf2e29d89e32a13614dd74e690be6522249315f3d0d0b81cfc754bfa9`。
这是整窗隔离的诊断数据，不能替代 `pyperf --rigorous` 和滑窗复核。

另在同一服务器以原二进制记录 GC，六对窗口中一对超限拒收，余下五对的原版和修复版每进程均有一次
启发式 GC。GC 周期不等于暂停时间，未取得逐批重叠证据。另一个仓外候选先定位首个命中，
再无条件搬移幸存项。按相同负载与窗口规则，双字段值类型进程内耗时为修复版的 0.405 倍，
但整进程为 1.066 倍，双字段引用类型整进程为 1.016 倍，未采用。以上结果不与前一轮合并。
仓外 `diagnosis.sha256` 摘要 `071303b3dcbcc104372ba8949012348a2b87574305cd5ed8858fe10ce0a7a979`。

### D077-FILTER：候选交付与接收差距

以上述修复为候选。相对 `117ae2f0…`，Daily 只变更 Vector 实现和测试，打包另含
`docs/oros/api.md` 的已提交变更。三门同用 Linux x86_64 GNU、Daily `1.3.0-alpha.20261225001009`，
核心 2,455/2,455、场景 203/203、矩阵 97/97，双轮 167 项制品一致。独立复核逐项匹配归档 604 个成员。
相对前一锚点，静态与 `combined` 的 `oros.collection.cjo` 均为 API 兼容、ABI 不兼容。
重定位后，`-O0` 和 `-O2` 消费方分别加载归档内 `liboros.so`，各通过上述 4,097 组检查。

|仓外证据|SHA-256|
|---|---|
|`fixed-run/release-anchor.json`|`40558857a793dedefd6e904ea3043263da7892efaa8d0017930d618756569a87`|
|两轮 `artifacts.sha256`|`935d4fb9e6035d36b8de00905ea200dc4cb5bc526abc734c5f64ff3dbf00a952`|
|`candidate.tar`|`2ec93c08ac47cb041cf39d5894dd9586d9948f8c20b5934e5752c0ea0d81af93`|
|`envelope/public/receipt.json`|`6209f86f029eba4ec061758bb999b1739b40eb01a42cfbe7d24d747b047fb653`|
|`json/combined.sha256`|`1f494ec65971ab86326a964f6631a7dd868f25d3bc65c254d52b4cc28fef196d`|
|`inspection.sha256`|`eea1d431e8afb389dd7541088516a886139c02e2c7c8e7bd2e5ff9aee76d8799`|

**DR-03。** 两轮各 29 项 JSON 制品，另随包交付 yyjson 许可。静态与归档内 `combined` 的
`small`、`edges` 各 4,096 个整数，内存与流式每项四份文档，八项均为 1,097,728 字节，
输入和工作校验和逐项一致。只记录本次观测，不重签 Y08。`oros_linux_{os,sqlite,pcre2,zlib}` 均未随包交付。

**DR-05 未签收。** 按[交付入口](../oros/release-ledger.md#现版候选从三门到接收)生成收据。
本地三负载回放只验证功能和证据链。以 `11baa5ca` 留存的六组原表、标记和计划运行
[诊断入口](../../tests/supplemental/assemble_signoff.py) `probe`，退出 3：
976 `partial`、103 `not-run`、20 `n/a`。全部 1,099 行存在旧路径定位缺口；155 行另有其他诊断，
其中 102 行缺判别标记。诊断未生成签收证明。`MAN-P1-CLOSE-EXIT` 缺失原路径时仅在诊断模式保留
未关闭状态和具体原因；正式组装与重放仍拒绝该错误。新评审表须核对实现与断言，不按文件同名转授资格。

对照 `0631bb73…` 与 `40558857…` 两份锚点，按 D-064 归类 102 个缺失定位：37 个迁移后字节相同，
57 个内容变化，6 个缺少至少一侧的门清单绑定，2 个无直接对应文件。后者是旧 `core/src/json/parser.cj`
与 `core/src/json/renderer.cj`，涉及 22 个 ID，应按现版解析、渲染和数字契约逐项复审。
仓外 `locator-review.tsv` 摘要 `5dabf24d5151b1d9c326c70808280dc64cc6eea5001de9f6ffae57fee451dc23`。
本表仅供定位，不改变上述诊断或替代断言审查。

### B3：归档 2ec93c08 的计时准入

[摘要清单](../../evidence/yjson/yjson-b3-2ec93c08/SHA256SUMS)：
`7d58fc4742b82f6375cc55d58c85c19216dba7e9ab4ee67a1ae851c3e4f1c870`。
[输入和封存结果](../../evidence/yjson/yjson-b3-2ec93c08/pins.tsv)仅对应上方三门锚点 `40558857…`。
[39 条输入](../../evidence/yjson/yjson-b3-2ec93c08/qualified.tsv)逐项核对来源：36 条绑定归档，
另 3 条为启动器准备、Java 启动及历史报告读取。七库只跑正确性预检。11 个配置的 333 个文档示例、
七个程序、13 项仓颉基准输入、4,594 个精确数值用例和六个独立消费者通过。
原生 ASan/UBSan、强制标量、10,000 次差分、20,000 次固定种子随机输入及两种共链接均通过。

`Y08-PERF` 本轮经授权，时钟和证据保全分别独立审阅。使用 `1.3.0-alpha.20261225001009`、`-O2`，
Value 基线按 Y01 清单逐件恢复所链接的 47 项输入；Typed/DOM 和 Native 基线为 `419990fa…`。
仓颉候选来自归档源码，原生候选链接归档内三个静态库，两侧驱动同用 Clang 23.1.7。
[六个程序及计时点](../../evidence/yjson/yjson-b3-2ec93c08/clock-sites.tsv)重新冻结。
独立服务器 CPU 36、内存节点 1，CPU 37 每 1.5 ms 观察频率；进程分别等待 40 ms、消耗 40 ms 线程 CPU 预热，
正常 GC、128 MB 堆。预检每项交替执行八对、每次 48 份文档，要求观测／原样中位数比在 `[0.99,1.01]`。

[预检结果](../../evidence/yjson/yjson-b3-2ec93c08/items.tsv)：前两项通过，第三项 `typed-base`
小整数渲染的原样中位数 6,273,889 ns，观测中位数 5,802,399.5 ns，比值 `0.924848925443`。
执行器退出 2，未运行第 4–8 项或任何正式批次。独立复算[全部 48 窗](../../evidence/yjson/yjson-b3-2ec93c08/windows.tsv)，
24 个观测窗共 364 个有效频率读数，最少 3 个，最大间隔 1.537574 ms。
[离线复算通过](../../evidence/yjson/yjson-b3-2ec93c08/verify.log)只证明停止判定正确。
此项比较同一个基线程序在两种观测条件下的表现，不能归因于 Oros 或宣称回退。
按第三项的**实际先后顺序**分组，原样先跑的 4 对中，观测／原样中位数比为 `1.038905`，
观测先跑的 4 对为 `0.984788`。原样和观测各 8 个样本的 CV 分别为 18.71%、14.88%；
仅 3 对观测耗时较低。分组结果方向不同但均超限，不能据此确定顺序或观察器是原因。
下次设计审阅应先区分顺序、预热和观测器效应，预先固定分组方式，不以事后分组替代原判据。
正式 20 项对照和两项仅候选均为 `not-run`，不触发仅适用于完整有效批次的 CV 重跑规则。
共享基准锁由远端 worker 在启动容器前取得，覆盖运行至容器退出。传输、封存与回收不在其持有期，
不能证明调用方在整次交接期间持有共享锁。该限制不改变预检失败，后续方案需明确全程锁的持有者。

### B3 R2：正式计时

**`Y08-PERF`：`regression`，未签收。** [R2 清单](../../evidence/yjson/yjson-b3-2ec93c08-r2/SHA256SUMS)
SHA-256 `7f6bcf6b2f2bf172806b3f30f15b3e1a8e2bb0a6c12e66a38c77a301df293a4e`。
本轮单独授权，时钟与证据保全分别独立审阅。沿用归档 `2ec93c08…`、锚点 `40558857…`、
同一工作负载 `b23c15ed…` 的六个程序及运行库，不重编、不混入首轮样本。
[输入和封存摘要](../../evidence/yjson/yjson-b3-2ec93c08-r2/pins.tsv)包括独立保存的租约与 worker 日志。
调用方在上传前取得服务器共享基准锁，将持锁的文件描述符传给 worker，核对取回的结果摘要后才释放。
两份记录的设计和锁文件身份一致；协作锁不能证明整机没有其他负载。

**预检。** 设备、绑核、内存策略、预热、时钟点和频率要求沿用首轮。每项 32 对，A 为原样、B 为观测，
按 `ABBA BAAB` 重复 8 次。每臂各有 16 对排在首位，全部样本纳入中位数比。[8 项](../../evidence/yjson/yjson-b3-2ec93c08-r2/items.tsv)
均在 `[0.99,1.01]`。第 3 项全体比值 `0.994385`；原样先跑、观测先跑分别为 `1.013252`、`1.004916`，
前 4 对和后 28 对分别为 `1.034041`、`0.994385`。
[预注册分组](../../evidence/yjson/yjson-b3-2ec93c08-r2/contrast.tsv)仅作诊断，不用于挑选或剔除
[512 个窗口](../../evidence/yjson/yjson-b3-2ec93c08-r2/windows.tsv)或归因。

**正式批次。** 每项 11 轮，每次 48 份文档。基线先运行 6 次、候选先运行 5 次。
[逐项结果](../../evidence/yjson/yjson-b3-2ec93c08-r2/cases.tsv)按每份文档的中位耗时（ns）比较，
候选／基线须 ≤1.05，每臂样本 CV 须 ≤5%。20 项对照 16 项达标，以下四项不达标：

|输入与操作|候选／基线|基线 CV|候选 CV|判定|
|---|---:|---:|---:|---|
|Typed `small` 解析|1.055753|0.79%|1.28%|回退，11 对均较慢|
|Typed `small` 渲染|1.336789|12.59%|13.02%|回退且波动超限，9 对较慢|
|Typed `edges` 渲染|1.011631|14.17%|1.85%|仅波动超限|
|Value `edges` 内存渲染|0.753503|5.28%|3.86%|仅波动超限|

原始表：[Value](../../evidence/yjson/yjson-b3-2ec93c08-r2/value-samples.tsv)、
[Typed/DOM](../../evidence/yjson/yjson-b3-2ec93c08-r2/typed-dom-samples.tsv)、
[Native](../../evidence/yjson/yjson-b3-2ec93c08-r2/native-samples.tsv)、
[仅候选的两项精确数字](../../evidence/yjson/yjson-b3-2ec93c08-r2/exact-samples.tsv)。
[首批](../../evidence/yjson/yjson-b3-2ec93c08-r2/attempts.tsv)已有比值超限，优先判回退，退出 2，
不重跑，不进入成功后四项分配检查。独立审阅复算了 462 个正式窗口的顺序、校验和、时钟差值与全部分类。
256 个带观测的预检窗口和 462 个正式窗口的有效频率读取最少 2 次，最大覆盖间隔 1.566 ms。
[离线复核通过](../../evidence/yjson/yjson-b3-2ec93c08-r2/verify.log)证明的是本轮未获接受的判定。

### B3：Typed 整数数组优化

`oros.json` 源码清单（含测试）修改前 `f39296bb16bfc543626df92b1788f967bfcde8bc6e7d2b76f021690ad42c7ef9`，
修改后 `ef27e54ed71ea299636e1d82cce3530d4147f79cbdb0236a2080fbf9022e0f62`。
`JsonRegressionTest` 覆盖分隔符、溢出位置、宽度切换、限额及嵌套读写。原版同包 `-O2` 嵌套读崩溃；
数组与列表仅对内置整数数组改用等价 fast/raw 入口。`compactArrayMapReservesItsOwnClosingDelimiter`
覆盖缩减预留后恰好写满及下一键前仅剩一字节。独立静态检视复核读写分派和容量修正。
JSON 包 `-O0`、`-O2` 各 611/611，Native primitives 3/3，外部 Pure、Native 修改前后
288 组输出及 14 组错误码与字节位置一致；`cjcompat` 判定 JSON 静态包 API、ABI 兼容。

**§2.5 人工差异审查。** 以上两份清单按非空、非纯注释行比较，四份 `lib_json_*.cj` 的有效行数：
`direct_writer` 2761 → 2732、`fast_reader` 2350 → 2347、`generated_support_v1` 951 → 938、
`sequence_codecs` 749 → 722。前三份原已超过 800 行，未增加；保留原有缓冲区、游标及状态的归属。
缓冲区 `writeCompactInt64Array` 17 → 25 行，增加宽整数预留检查，仍低于 40 行；
字符串字段入口复用字节入口（32 → 5 行），`readRawInt64ArrayChecked` 16 → 13 行，
游标 `readRawInt64Array` 25 → 12 行。`sequenceCursors` 用 5 行集中处理两类容器的分派。
以上是修改前后快照对照，不是受信分支基线。未用版本化语言夹具测量其余函数及复杂度、
嵌套、参数和方法数量，记 `not-run`，不据此判自动门禁通过。

独立服务器 Linux x86_64 GNU，Daily `1.3.0-alpha.20261225001009`、`-O2`、CPU 36、NUMA 1、
128 MiB 堆。用 `src/json/json_qualification/typed_dom_bench` 比较两个源码静态消费方和 R2 的 `typed-base`。
每份输入 4096 个整数，每进程预热 40 ms CPU 后计 24 份文档，另排除第 0 轮；三臂六种排列各两轮。
输入与工作校验和逐次核对。下表为进程内中位数（ns/文档），CV 为修改后 12 个样本的标准差/均值。

|输入与操作|修改前|修改后|typed-base|修改后 CV|
|---|---:|---:|---:|---:|
|小整数解析|257110|208893|244180|0.7%|
|小整数渲染|159984|41420|110334|1.0%|
|边界整数解析|475186|389093|476598|1.4%|
|边界整数渲染|277804|260411|275114|2.1%|

仓外 `verified/files.sha256` 摘要 `f13a3179ff7489fb7f1fbe4d17e8631587e4b42234e491250e2b23fc363dc633`，
`verified/timing.tsv` 摘要 `504d8d599db79370e3b510d9fbaf8cc00ce11ae9fdd7ce87a0d7487f0f9ea2f5`。
仅作定位，不替代新制品三门、正式计时、分配检查或签收。

### B3 R3：发布三门与计时预检

[证据清单](../../evidence/yjson/yjson-b3-709f3d36-r3/SHA256SUMS)
`7f1d8697984fd7f9ded5b00bf7b03236ff995535f5ed223141f143332567f81f`。
[输入与收据](../../evidence/yjson/yjson-b3-709f3d36-r3/pins.tsv)绑定 `9763fa5a` 加工作树增量，
以 1184 项冻结输入为准。Linux x86_64 GNU，Daily `1.3.0-alpha.20261230001009`。

- 原轮 Daily 在 `cancelledBlockedSenderStopsItsStreamAndSiblingsKeepCompleting` 抛出 `NoneValueException`，
  原二进制同类定向 3 项通过，原因未定。停止并行构建后新根重跑，打包 A 因宏示例围栏混入 `main` 失败。
  改为使用文档中的顶层声明后，四例均通过，但无诊断的 `Json-build.log` 被空日志门禁拒绝。
  三轮失败分别保留，不复用其制品或收据。
- `run_macro_docs.py` 记录实际生成源码摘要及编译器退出码，移除前置文件重复模型。
  变异模型、错误预期输出和旧空日志均被拒绝。独立审查确认未放宽判据。
  §2.5：`main` 有效行 39 → 43，保留分离声明及绑定编译结果所需代码，未新增控制分支；
  未经版本化夹具实测的复杂度指标记 `not-run`。
- 新根 `final-run` 三门退出均为 0。核心 2458、场景 203、矩阵 97 全过，双轮 167 项一致；
  8 条宏编译记录均匹配源码且退出 0。独立复核归档 `709f3d36…` 的 604 项成员，
  其中 311 个 core 文件含 29 个 JSON 源文件，与冻结和计时消费输入一致。重定位及收据验证通过。
- [资格输入](../../evidence/yjson/yjson-b3-709f3d36-r3/qualified.tsv) 39 项，36 项绑定新归档，另 3 项限于启动器或历史报告检查。
  333 个文档用例、七库正确性、4594 个数值用例、原生 ASan/UBSan、10000 次差分及 20000 次固定种子模糊测试通过。
- [协议](../../evidence/yjson/yjson-b3-709f3d36-r3/protocol.md)与[准入](../../evidence/yjson/yjson-b3-709f3d36-r3/approval.tsv)：
  独立核准六个程序的时钟位置和证据保管。CPU 36、NUMA 1、CPU 37 观测；共享锁从上传前持有至取回结果。
  [前三项](../../evidence/yjson/yjson-b3-709f3d36-r3/items.tsv)各 32 对均通过。
  第 4 项 `typed-candidate/small/typed-render` 第 3 窗口两次命中 `0x53fcda`，差值 2330395 ns 与输出一致。
  [频率记录](../../evidence/yjson/yjson-b3-709f3d36-r3/coverage.tsv)以计时起点为零，只有第 60 次读完全落在窗口内；
  1.5 ms 周期不能保证该长度的窗口取得两次读数。
- [封存复核](../../evidence/yjson/yjson-b3-709f3d36-r3/verify.log)及独立复算确认 `preflight/invalid`，退出 2。
  尝试 195 个预检窗口，完成 194 个；`windows.tsv` 仅含前三个完整项目的 192 个窗口。
  正式批次和分配检查均未执行，不重跑，不判性能回退或达标，不授予 DR-05 签收。

### B3 R4：0.5 ms 采样预检

[证据清单](../../evidence/yjson/yjson-b3-709f3d36-r4/SHA256SUMS)
`a4fc7c352061d4053d94674d14a4d0b15deb3a989166d9127abd0cec1ae006ed`。
沿用 R3 冻结归档 `709f3d36…`、工作负载 `0ad4b50f…`、Daily `1.3.0-alpha.20261230001009` 及全部时钟位置，
不包含后续 WebSocket 测试修复。独立评审批准新设计 `808c82ae…` 与证据保管。

- `observer.c`、`runner.py`、`verify.py` 仅调整采样周期 `1.5 ms → 0.5 ms` 与缓冲上限 `32768 → 98304`（保持 49.152 s 跨度），
  保留至少 2 次有效读、单次读 ≤ 0.5 ms、三种间距 ≤ 3 ms。15 项离线边界/负控夹具通过。
- [协议](../../evidence/yjson/yjson-b3-709f3d36-r4/protocol.md)与[准入](../../evidence/yjson/yjson-b3-709f3d36-r4/approval.tsv)：
  独立服务器 CPU 36、NUMA 1、CPU 37 观测，单次执行，共享锁 inode `238962706`。
- [封存复核](../../evidence/yjson/yjson-b3-709f3d36-r4/verify.log)确认 `preflight/perturbation`，退出 2；
  远端封存摘要 `fcddc3ec91c005a195837b87cbaccc592316eda8ab1e68c7f46e4a5d6444c121`。
  [三项结果](../../evidence/yjson/yjson-b3-709f3d36-r4/items.tsv)（各 32 对 / 64 窗）：
  `value-base/small/render-stream` `0.999430732682`（pass）、
  `value-candidate/small/render-stream` `1.000567779983`（pass）、
  `typed-base/small/typed-render` `1.034244368550`（perturbation，stock CV 15.2%、full CV 19.5%，
  `stock-first` `1.104171`、`full-first` `0.960127`）。
- 全部 96 个观测窗无频率覆盖错误（item 1: 72–75 读、max gap 549,113 ns；item 2: 53–56 读、549,200 ns；
  item 3: 10–18 读、538,526 ns）。正式窗口 0/462，未执行分配检查，不判性能达标或回退，不授予 DR-05 签收。
- 后续诊断见下节，不改变本轮判定。

### B3：Typed 小整数渲染离散度

[证据清单](../../evidence/yjson/yjson-b3-709f3d36-render/SHA256SUMS)
`e3d76b0ba6bb4057c3a14a6d6cadd0467bcae908496d8863279260dc56e0b0cc`。
[输入绑定](../../evidence/yjson/yjson-b3-709f3d36-render/pins.tsv)沿用 R3 归档与工作负载、R4 计时点和观察器。
独立服务器 Linux x86_64 GNU、Daily `1.3.0-alpha.20261230001009`、`-O2`，CPU 36、NUMA 1、CPU 37 观测。
各进程等待 40 ms、消耗 40 ms 线程 CPU 预热，调用方预热 8 次后计 48 份 4096 个整数的文档。

**定位。** 独立诊断在计时点记录线程 CPU 时间、缺页和上下文切换，不混入下方确认样本。
[线程记录](../../evidence/yjson/yjson-b3-709f3d36-render/thread.tsv)中，默认配置 32 窗每窗主动切换 47–48 次。
墙钟减线程 CPU 时间仅在 2.42–2.53 ms 间变化，而线程 CPU 时间在 2.58–6.64 ms 间变化。
不能把离散度简单归因于等待时长。上游写出每份数组先按每项 4 字节、再按 21 字节预留。
运行时分区申请可能受分配速率限制。另用运行时日志确认 `cjAllocationRate` 生效，三档各 12 窗，
10240、65536、262144 MB/s 的主动切换分别为 47–48、0–30、0 次，未记录 GC 启动。
该对照支持分配节流参与波动，不能据此断定每次切换的具体调用点。

**确认。** 恢复原 `clock.so`，关闭诊断日志，不改变堆、GC、时钟、输入或程序。
在 R4 控制包副本用 `patch -p1` 应用[环境差异](../../evidence/yjson/yjson-b3-709f3d36-render/runner.udiff)，
将[诊断入口](../../evidence/yjson/yjson-b3-709f3d36-render/diag.py)置于 `control/`，在相同隔离容器中
以 `python3 -I -B /bench/control/diag.py` 执行。交替基线与候选顺序，每四轮交换配置先后，
每组 32 对，原样和观测各先跑 16 次。[全部 256 窗](../../evidence/yjson/yjson-b3-709f3d36-render/windows.tsv)
输入／工作校验和均为 `11776251035153390370`／`658896`。128 个观测窗最少 4 次有效读，最大间距 548260 ns。

[汇总](../../evidence/yjson/yjson-b3-709f3d36-render/summary.tsv)为整窗中位数及样本标准差／均值。
固定 `cjAllocationRate=262144` 后，基线原样／观测 CV 为 2.17%／1.51%，候选为 1.10%／1.14%；
两者观测／原样中位比分别为 1.008875、1.000860。该参数也显著改变基线中位数，并非只降低统计噪声。
正式采用前须统一两侧和分配检查的环境，更新独立校验器，重新冻结、评审和授权。未修改默认运行配置或历史判据。

### B3 R6：发布三门与正式验收

**`Y08-PERF` 限定签收。** [清单](../../evidence/yjson/yjson-b3-51f8622a-r6/SHA256SUMS)
`0c04ae835b0ed5d8f1652c18cd315043fe6e5ad198e4d6478bf357c5d204a850`。
[收据摘要](../../evidence/yjson/yjson-b3-51f8622a-r6/pins.tsv)绑定 1185 项输入 `1125e3b4…`、
发布锚点 `89ccd5ee…`、归档 `51f8622a…` 和接收收据 `005f5f94…`。
相对 `b83a23a` 仅增加下述 DOM 写入器和两份 JSON 测试、HTTP/2 测试屏障和 WebSocket 取消用例的修改。
两组代码独立检视无阻塞。SSE 沿用该提交。冻结后的 `src/platforms/linux/src/{linux,probe}.cj`
和 `tests/consumer/qualification/probe_qualification.cj` 不在结论内。

- Linux x86_64 GNU，Daily `1.3.0-alpha.20261230001009`，`-O2`。Daily 核心 2466/2466、
  消费场景 203/203、矩阵 97/97。两次独立打包各校验 224 份日志，167 项制品清单一致。
  归档 604 个成员、重定位、311 个 core 文件和三个原生链接输入已核对。
  [资格表](../../evidence/yjson/yjson-b3-51f8622a-r6/qualified.tsv) 39/39，36 项绑定归档，
  另三项限历史报告或启动器。333 个文档用例、七库正确性、4594 个数值向量、原生 ASan/UBSan、
  10000 次差分及 20000 次固定种子模糊测试通过。
- [协议](../../evidence/yjson/yjson-b3-51f8622a-r6/protocol.md)、
  [输入](../../evidence/yjson/yjson-b3-51f8622a-r6/inputs.tsv)与
  [准入](../../evidence/yjson/yjson-b3-51f8622a-r6/approval.tsv)：独立核准六个程序的
  [计时点](../../evidence/yjson/yjson-b3-51f8622a-r6/clock-sites.tsv)和证据保全。
  沿用 R5 的 13 个运行库文件，未换入本机更新的加载器和 libc。独立服务器 CPU 36、NUMA 1，
  CPU 37 每 0.5 ms 采样。双方均为 `cjAllocationRate=262144`、128 MiB 堆、正常 GC。
- [预检](../../evidence/yjson/yjson-b3-51f8622a-r6/items.tsv)每项 32 对，8 项全通过。
  [四批](../../evidence/yjson/yjson-b3-51f8622a-r6/attempts.tsv)各 462 窗；前三批分别有 2、3、2 项
  CV 超过 5%，无比率超限，按协议整批重跑，不合并样本。
  [第 4 批](../../evidence/yjson/yjson-b3-51f8622a-r6/04-cases.tsv)为首个合格批次：
  20 项对照最大中位数比 0.965400（上限 1.05），最大样本 CV 4.3692%，另两项精确数字仅测候选。
  [边界整数 DOM 渲染](../../evidence/yjson/yjson-b3-51f8622a-r6/04-typed-dom.tsv)
  基线／候选 1229852／901374 ns/文档，候选 11/11 对更快。
  [分配检查](../../evidence/yjson/yjson-b3-51f8622a-r6/allocation.tsv)四组双方均为 274432 字节/文档。
- [封存重放](../../evidence/yjson/yjson-b3-51f8622a-r6/verify.log)退出 0。独立复核确认同一把锁覆盖传输、
  执行和取回，封存 `77704b2d…` 中 18467 个文件与重放一致。512 个预检窗和 1848 个正式窗逐窗核对；
  2104 个观测窗各命中两次，至少 4 次有效读取，最大间隙 1.041450 ms。统计与同源交付两项独立复核均接受。
  不重判 R5，不推及默认分配速率、后续工作树、DR-05 或一般发布资格。

### B3 R5：固定分配速率正式计时

[清单](../../evidence/yjson/yjson-b3-709f3d36-r5/SHA256SUMS)
`04237dd105a07f254ffcf05349962bf1a82a503cf169ec2b25c238720ecf2e5b`。
[输入](../../evidence/yjson/yjson-b3-709f3d36-r5/inputs.tsv)沿用 R3 归档 `709f3d36…`、
Daily `1.3.0-alpha.20261230001009` 及六个程序，不含后续 WebSocket 测试及 SSE 变更。
[协议](../../evidence/yjson/yjson-b3-709f3d36-r5/protocol.md)与[独立准入](../../evidence/yjson/yjson-b3-709f3d36-r5/approval.tsv)：
预检、正式、分配检查均固定 `cjAllocationRate=262144` 和 128 MiB 堆；不代表默认配置。独立服务器
CPU 36、NUMA 1，CPU 37 每 0.5 ms 观测。离线验证两种观测模式均拒绝缺失或错误速率。
本地 8 路分配冒烟匹配 4 行参考表，不计作正式分配验收。

- [8 项预检](../../evidence/yjson/yjson-b3-709f3d36-r5/items.tsv)各 32 对全部通过。
  [Typed 小整数渲染基线](../../evidence/yjson/yjson-b3-709f3d36-r5/contrast.tsv)
  观测／原样中位比 1.002993，原样／观测 CV 为 2.45%／1.30%。
- [第一批](../../evidence/yjson/yjson-b3-709f3d36-r5/01-cases.tsv)20 项比率均达标，
  仅候选精确数字 `parse-exact-stream` CV 为 6.55%，超过 5%，允许整批重跑。
- [第二批](../../evidence/yjson/yjson-b3-709f3d36-r5/02-cases.tsv)最大 CV 4.01%。
  19 项对照达标，`edges/dom-render` 基线和候选中位数分别为 1,142,292 和 1,228,608 ns/文档，
  比率 1.075564，超过 1.05。两批候选分别胜 5/11、2/11 对，第一批比率 1.004934。
  配对胜数只作定位，不替代预注册统计量。两批 Typed 解析和渲染均在门槛内。
- [批次判定](../../evidence/yjson/yjson-b3-709f3d36-r5/attempts.tsv)与[封存复核](../../evidence/yjson/yjson-b3-709f3d36-r5/verify.log)：
  独立核对 512 个预检窗口和 924 个正式窗口，未复用样本；1180 个观测窗至少 4 读，最大间隙 0.581 ms。
  [收据](../../evidence/yjson/yjson-b3-709f3d36-r5/pins.tsv)绑定同一把锁和远端封存。
  `formal/regression`，退出 2，不进行第三批或正式分配检查。

### B3：边界整数 DOM 渲染优化

[证据清单](../../evidence/yjson/yjson-dom-render-709f3d36/SHA256SUMS)
`bd482785eebb50230e5ef295541544ec8826bdce890769a0df565ed3e7c78f00`。
[输入与验证摘要](../../evidence/yjson/yjson-dom-render-709f3d36/pins.tsv)中的 `before` 和 `indexed`
为独立重编的修改前后静态包，不是对原归档换库。使用同一 `typed_dom_bench` 消费方和
[三个程序](../../evidence/yjson/yjson-dom-render-709f3d36/arms.tsv)，`upstream` 为 R5 的 `typed-base`。

- 长整数按四位一组确定十进制宽度，从最终位置每次写两位，内存和流目标共用；
  保留流目标的原预算检查与刷新边界。[仅改数字写出](../../evidence/yjson/yjson-dom-render-709f3d36/digits-only.tsv)
  未改善边界整数 DOM 中位数。随后对内存紧凑数组的后续 Int64 元素保留下标推进与逗号，
  省去临时路径入栈和出栈。首项、对象、换行与流目标仍走语义路径。
  [两臂筛查](../../evidence/yjson/yjson-dom-render-709f3d36/screen.tsv)不与最终样本合并。
- 独立服务器 Linux x86_64 GNU，Daily `1.3.0-alpha.20261230001009`，库与消费方 `-O2`，
  CPU 36、NUMA 1，CPU 37 每 0.5 ms 观测。128 MiB 堆、正常 GC、`cjAllocationRate=262144`。
  每个进程先等待 40 ms、预热 40 ms 线程 CPU，调用方预热 8 次，计时 48 份各 4096 个整数的文档。
  三臂六种排列各两轮，[144 窗](../../evidence/yjson/yjson-dom-render-709f3d36/windows.tsv)均核对顺序、
  输入及工作校验和、时钟命中、计时差值和频率覆盖。
- [中位数与样本 CV](../../evidence/yjson/yjson-dom-render-709f3d36/summary.tsv)：边界整数 DOM 候选／修改前
  0.767166，候选／上游 0.782637，候选 CV 4.98%，接近 5%。小整数 Typed 候选／修改前 1.024693，
  12 轮均慢于修改前，候选／上游 0.960646。限于此配置和负载，不能推断 R5 两批差异的原因。
- `decimalWidthsPreserveAdjacentDomValuesAndBudgets` 覆盖十进制进位、极值及字节预算；
  `compactIntegerRunAdvancesTheNextFailurePath` 验证混合数组的错误下标、转义字段与失败后继续写。
  JSON 两档各 613/613，Native primitives 3/3，数值 oracle 4594/4594，静态包 `cjcompat` API、ABI 兼容。
  外部消费另对两份固定输入和含 20000 个随机整数的混合文档核对紧凑、流、限额和缩进结果。
- §2.5：两份快照按非空、非纯注释行统计，`lib_json_direct_writer.cj` 2732 → 2723，
  `writeInt64` 4 → 12，两个目标的数字写出 52 → 43、64 → 55。保留短数字分支与各目标不同的容量契约，
  抽取 13 行共同写出逻辑。不作为受信基线，未用版本化工具测量的复杂度指标记 `not-run`。

### WebSocket HTTP/2 取消测试竞态修复

`src/core/src/http/http2_connection.cj` 与 `src/core/src/http/websocket_http2_crossclose_test.cj`。
原 Daily `20261230` 二进制在 `cancelledBlockedSenderStopsItsStreamAndSiblingsKeepCompleting` 第 85/100 次复现 `NoneValueException`：
对端收到 1 字节 DATA 仅证明首写发出，客户端可能尚在两轮写之间，取消时 `websocket.cj:791` 抛无 `cause` 的 `ContextStopped`。
新增 `@When[test] Http2Connection.awaitBlockedSenderForTest(deadline)`，在 `awaitBlockedClientSend` 中复用同一 4 秒期限等待
`flow.sendEnrollmentsForTestLocked() > 0` 后再取消，不放宽 `IOException(Cancelled)` 或兄弟流断言。
同版 SDK `-O2` 链接原 Daily 库定向运行 `WebSocketHttp2CrossCloseTest.*` 100 轮 × 3 例通过（300/300）。
未重跑全量 Daily，不改变发布归档 `709f3d36…`。

### DR-05：候选补证

[补证清单](../../evidence/daily/dr05-2ec93c08/SHA256SUMS)：
`0d60393274f37f083e466b544f9c3cfc6634cd5f318b8ebd59abdafa9a042ebb`。
[临时索引复核](../../evidence/daily/dr05-2ec93c08/review.tsv)只选实际完成的五组补证：
19 个文件、15 个 ID，56 个判别标记和 1 条普通引用。按原始命名空间检查仍缺 47 个文件，
包括另行核对的[重定位引用](../../evidence/daily/dr05-2ec93c08/relocation.tsv)。不能据此更新历史结论。

`40558857…` 的新评审工作表保留六组原表、1,099 个 ID 和原始摘要。旧路径改按 D-064 投影后，
原校验器通过 87 个 ID 的 323 对源码选择器和同门日志（Daily 192、打包 131），并核对四个重定位
ID 的 15 条引用，含四个实际装载路径与四个动态依赖。源码和实现定位分别还有 378、227 个 ID
需要评审，二者有重叠。22 个 JSON ID 已定位现版流程，`JSON-INTEGER-OVERFLOW` 与
`JSON-NONINTEGER-REJECTION` 依 D-018 被取代；不能把旧拒绝标记当作合法数字的现版断言。

- `MAN-SYNC-KIND-TYPED`：归档 `combined` 的 `cause_index.cj` 消费验证 6 个有效元组及 20 个越界。
- `Y03-RECEIPT-EXACT`：常规 `cjpm` 构建两次中止，改由 `cjc` 链接重定位工程的静态库。
  两路均对 `40737.6` 和 `407376.0e-1` 完成数值对账后因缺 `DELIVERY-SHA256SUMS` 退出 3；
  `40737.7` 均在中位数检查退出 4。只验证数值，不是正式接收。
- M33 依次独立核对锚点、Daily 退出码、收据及 40 项载荷后，单独准入 `aa9a5c7b…` 的 ELF。
  三项实际关闭次数为 3、8、5，重复关闭负控按预期拒绝。取消注销正例和两个负控分别退出 0、11、12，
  实际返回顺序可区分。文件补证 PR01、PR04、PR05、PR15、PR24、NE10 均通过且拒绝各自一对逆序事件。
- 流与进程五项通过独立复核：TCP 和管道均无预取，接管回滚时组装方与提供方各关闭一次；
  丢弃句柄后原 `waitpid` 仅结算一次；无主回收与提前退出分别核对外部原 PID 和 `ECHILD`。
  两轮 `process-tool` 与归档成员逐字节一致。仓外 `supplement/events.sha256`：
  `3dac6d9c8f0c5a6eff883216fd41f36a0cd31248009a871c46bc6c7d28a859be`。
- 托管同步正例的环形缓冲区检查通过。串行重建后，旧数组负控期望读路径 64 次分配调用、
  写路径 64 次描述符构造，分别只观察到 1、0 次。原脚本到此失败，后续独立诊断不改写结果。
- 仓外 `dr05/independent.sha256`：`09ffde0cac6256d7652d609d839260f799bb401cc7e9b62d8a357d1c8880d454`。
  单项结果未代签原表。旧 `finishTerminal` 符号和 `TaskScope` 机器码布局已不适用；
  旧 `fs` 单文件假设也不再成立。resolver 仍需当前版本的独立准入。

**DR-05 增量复核，未签署。** [增量清单](../../evidence/daily/dr05-2ec93c08-extra/SHA256SUMS)
`b185c4a42f5f8932ef416a884cf2ffe7e2f0e1d761ad0aafa60287af3bde7024`，
仓外 `dr05/updated.sha256` 摘要 `73aaf9098dd00cb4b6a64582cce45c45923ddaa849be5840a720fbf83e0825f0`。
[新增 55 个判别标记](../../evidence/daily/dr05-2ec93c08-extra/delta.tsv)涉及 14 个 ID。
单独复核的环形缓冲区正控只选 `wrappedReserveKeepsBackingUntilGrowth` 一项；
负控在容量足够时故意克隆 backing，同一用例以 `sufficient reserve replaced ring backing` 报错。
独立重放 `fs` 导入对照，两侧各创建 4 个线程。均不替代未通过的整组检查。

[两种隔离消费](../../evidence/daily/dr05-2ec93c08-extra/isolation.tsv)分别固定 34 和 74 项工具链输入。
包模式按实际依赖补入 `std.math.numeric`、`std.random`、`std.ref` 三个接口文件后重新独立审阅。
直接编译与包管理器模式均通过 `-lm` 正控、八项缺库负控、八个动态依赖核对及 `PASS bytes`。
CJPM 内嵌私有 zlib，结论只覆盖消费者不依赖这些提供库。

当前临时索引绑定 37 个文件，[仍缺 29 个原路径](../../evidence/daily/dr05-2ec93c08-extra/outstanding.tsv)，
退出 3。16 个为旧重定位命名空间（15 个直接引用和共用库），不能按同名直接签收。
其余 13 个为文件观察 4、托管异步 5、托管同步 2、resolver 和作用域排空各 1。
这些是文件计数，不是通过或失败的义务数。

**V2 命名空间对账提案，尚未签收。** 保留原 37/29 结果，另按当前收据的 `relocation/`、
`install/` 及实际 loader 目标核对 16 个旧路径。新表共校验 351 条替换或新增引用：
323 个源码选择器、15 条重定位引用、1 条 SDK、4 条输入路径、8 条双轮 `combined` 对照。
候选所需的 66 个文件中已覆盖 53 个，仍缺上列 13 个。合并索引另含 5 个未引用文件，不计入分子。
仓外 `dr05/v2-local/projection.sha256` 摘要 `7727c564575ffd0508013224a88a00fe4cd6b84029d079f05a2462d4bbe1e254`。

初步诊断另列 36 个 ID 的 142 条非定位问题，不代表其余义务已通过。针对其中的网络和 JSON 项，
单独核对拨出与接受描述符的非阻塞和 `close-on-exec`、UTF-8 字节位置、D-018 的宽整数及小数／指数。
两轮打包源码、日志和 Daily 网络记录的替代断言提案见仓外 `dr05/new-assertions.tsv`，
摘要 `94a2c3ddb40f52bfa147bd20eeb98166c86ebfb1bd18d961c0b822b0a0da5426`。
未将 D-018 新断言套入旧拒绝义务，也未据此派生 P1 出口。

**`MAN-SYNC-UTF8-NO-ALLOCATION` 仍未通过。** 对同一变异消费程序 `bcf543ad…` 分别观测内联分配、
慢路径和汇合位置，读路径 `63 + 1 = 64`，写路径 `64 + 0 = 64`。独立复核确认两个调用点的分支与汇合位置。
旧观察器漏计内联分配；该二进制的阶段计数未逐线程、逐调用配对，不能外推正例。仓外 `dr05/inline.sha256`
摘要 `917cc3ab44acf11d9faac17a1475997e35198b236eb652bc7377ddcdee211f2b`。

五读者对照单独运行。每类每臂 4 个样本，每个样本读取 64,256 字节，校验和 8,032,000，
40 个样本均无 GC 且观测堆增量为零。旧对照要求变异组堆增量为正，因此没有有效的 `hit-verdict.log`。
仓外 `dr05/reader-compare/reader.sha256` 摘要 `4d32031fc537abc7e285b4969d822ec8fb2f7afecee39028fe18465a8e64a1c8`。

另做强制逃逸诊断，仅在仓外变异库让五种读者保留最近一次成功命中的单元素数组。正例二进制未变，
两轮反序对照共 40 份，读取数、校验和与 GC 均符合原检查。正例 20 份堆增量全为 0，
变异 20 份为 1,542,496–1,542,512 字节。独立复核只确认观察窗口能识别这种逃逸分配；
不替代原装箱和数组负控，不签收普遍零分配。仓外 `dr05/escape-control/witness.sha256` 摘要
`126999649e19868396dba9b5f36c6097e911b9c662445e41d0ee8a30f46d7ef7`。

### DR-05：709f3d36 补证

[清单](../../evidence/daily/dr05-709f3d36/SHA256SUMS)
`5719bb4c827924611efeecc7ca199d666228762da85764868e3021492befa18e`。
[候选绑定](../../evidence/daily/dr05-709f3d36/pins.tsv)为 R3 三门锚点 `3eec2623…`、归档 `709f3d36…`、
收据 `30826855…`，不是旧版 `2ec93c08…` 的续签。不使用 R5 的测量环境替换接收方环境。

- [未签索引](../../evidence/daily/dr05-709f3d36/paths.tsv)：原包 21 项附件与 47 项新证据逐一核对，
  其中 5 项不在 66 个目标内，绑定 63 项。[195 条引用](../../evidence/daily/dr05-709f3d36/references.tsv)
  有 179 条判别标记、8 条普通引用、8 条缺证。323 对源选择器与同门执行标记均匹配。
- 独立核实 resolver 13 项、作用域排空 11 个有序事件及 5 项反例、4 份文件观察日志、
  托管异步工具、peek、文件观察、关闭与 FD 复用 3/8/5 次及重复关闭反例、取消返回次序、
  六组文件场景与逆序反例、五组流与进程断言。两种隔离 bytes 消费均通过，CJPM 自带 zlib，
  结论限于消费者无提供库依赖。环形缓冲区正例通过，替换 backing 的负控被指定用例拒绝。
- `MAN-FS-SURFACE-ABSENCES`：旧 `fs-api.log` 要求单文件三类型；D-044 增加三个类型。
  双轮静态消费与重定位 combined 均通过外包接口派发、读回与回调计数，`supports` 均不可访问。
  两轮静态中间件的 `oros.io.cjo` 字节不同，不属于 167 项制品差异。未证明 Linux 原子发布行为。
- `MAN-SYNC-UTF8-NO-ALLOCATION`：旧 `arrays-negative.log` 读／写只计 1／0，而指定变异 ELF
  实测内联＋慢路径分别为 63＋1、64＋0。[旧装箱负控](../../evidence/daily/dr05-709f3d36/legacy-box.tsv)
  没有预期堆增量，故无有效 `hit-verdict.log`。独立检查拒绝该结果，不采信外层脚本打印的成功行。
  [显式装箱变异](../../evidence/daily/dr05-709f3d36/explicit-box.udiff)保留最后一次命中的盒子；
  [40 个样本](../../evidence/daily/dr05-709f3d36/explicit-box.tsv)每次读 64256 字节、校验和 8032000、GC 0，
  正例堆增量为零，变异 1028096 或 1028104 字节。仅证明观测可区分该变异，不补签旧负控。
- [非定位诊断](../../evidence/daily/dr05-709f3d36/nonlocator.tsv)共 31 条、6 个 ID，另有 1792 条定位诊断
  涉及全部 1099 个 ID。[74 条替代引用](../../evidence/daily/dr05-709f3d36/proposals.tsv)均已重新核对，
  含 56 个不同选择器；D-018 的宽整数与小数保真不能算作旧拒绝断言通过。
  `probe` 退出 3，1077 `partial`、2 `not-run`、20 `n/a`，未生成签收证明。
  `MAN-P1-CLOSE-EXIT` 另有 358 项前置未关闭。必须另审新版定位与断言，不能把文件覆盖率视为签收率。

### BoundedDeque 增量三门复核

相对上一轮锚点 `f9834931…`，发布输入仅变化 [bounded_deque.cj](../../src/core/src/collection/bounded_deque.cj)
与 [bounded_deque_test.cj](../../src/core/src/collection/bounded_deque_test.cj)。
Linux x86_64 GNU，固定 Daily `1.3.0-alpha.20261225001009`、`-O2`。
仓内 6 项队列回归及 1 项仓外 21,228 组合环绕/空槽释放检查在 `-O0`、`-O2` 均通过；
`cjcompat` 判定静态及 `combined` `oros.collection.cjo` API、ABI 均兼容，
新旧 `liboros.so` 双向跨版外部消费在 `-O0`、`-O2` 下 6/6 全通过。
同轮核心 2454/2454、场景 203/203、矩阵 97/97、双轮制品及锁文件 167 项一致，独立重放通过。
仓外 `release-anchor.json` SHA-256 `117ae2f044b3eb01878ddc8705379b0c3a5def35fc234f59f87230dcd02ba992`，
`artifacts.sha256` SHA-256 `8a92e58901727466a9f03961bf04cd1385a0318e49715d60b01ae600d9b7bf4f`，
补充跨包验证清单 `external.sha256` SHA-256 `8e0847186c45ff0455b7dd240b734f43a5eeba0fc9ac83904a29cc927e374946`。
冻结后 `vector.cj`、`vector_test.cj` 与 `docs/oros/api.md` 另有变更，不在本轮范围内。

### TCP 存续期选项参数保真

`WS-SOCKET-OPTION`：Linux x86_64 GNU，固定 Daily `1.3.0-alpha.20261225001009`、`-O2`。
[批次回归](../../src/core/src/io/tcp_stream_options_test.cj)核对按序读取、生产者异常身份和接纳前拒绝。
[收发回归](../../src/core/src/net/tcp_stream_options_test.cj)在 GC 压力下核对 Provider 收到的选项和值，
每组 30,000 次，覆盖 1、65535、65536、65537、131072 和 `Int32.Max`，不以系统回读值替代请求值。
将同一测试作为独立包编译，静态库、`combined` 各配 `-O0`、`-O2` 调用方：
旧锚点 `4b78058a…` 四组均检出错误；新候选两轮共八组均通过。`cjcompat` 对 `oros.io` 判定
API、ABI 兼容，对 `oros.collection` 判定 API 兼容、ABI 不兼容。

同轮核心 2452/2452、场景 203/203、矩阵 97/97、双轮制品及锁文件 167 项一致，独立重放通过。
仓外 `release-anchor.json` SHA-256 `f983493127cb1071090352922e4dc4d1233dfd90b71b9e8ce5784ccfb1db4be1`，
`artifacts.sha256` SHA-256 `2549de012cc2744b1432f749dfdf5d0ba11d540c006035db348f3cb152fff736`，
补充跨包验证清单 `external.sha256` SHA-256 `0e27ae3bf209fe390b93a683ec402329676acaf1a6b3959344426a6844917910`。

## D-056：请求正文和解码预算

`P3-01 / WS-04`，依据 [D-056](../../DECISIONS.md#d-056双协议流式正文限额与-gzip-请求总期限)。

|义务|实现|判别断言|
|---|---|---|
|WS-UPLOAD-LIMIT|`Http1MessageBody.bounded`|未知长度、单次探测、恰好到限与超限、失败进度、借用及重开、H1 线字节与 H2 流级退役。|
|WS-GZIP-TOTAL|`GzipClient.request`|客户端与父截止取早，准入停止零发送、缓冲解码按精确前缀失败、额度归还及复用。|

## D-055：UDP 结果与 TCP 监听

`P3-01 / WS-03`，依据 [D-055](../../DECISIONS.md#d-055udp-结果所有权和监听失败归属)。

|义务|实现|判别断言|
|---|---|---|
|WS-UDP-OWN|`UdpReceiveResult`、`LinuxUdpSocket.receive`|输入别名、截断、空报文、IPv4 上限、IPv6 较长报文、连续接收。|
|WS-BIND-ERR|`createNetworkListener`、原生监听结果|两种入口地址占用保留原因与尝试地址；相同 errno 的其他阶段不误报。|
|WS-END-CLOSE|`LinuxTcpListener.close`、`LinuxUdpSocket.close`|在途接收被唤醒、关闭后拒绝、重绑与重复关闭。|

## D-054：显式静态解析和 DNS 组合

`P3-01 / WS-03`，依据 [D-054](../../DECISIONS.md#d-054静态-hosts-详细查询与显式-dns-组合)。沿用 `oros.net`，不增加生产依赖。

|义务|实现|判别断言|
|---|---|---|
|WS-HOSTS-1 静态结果|`DnsHostsFile.lookup`、`HostsLookupResult`|规范名、别名独立、去重及截断、快照所有权、无 TTL、缺名与族空，旧入口不变。|
|WS-HOSTS-2 显式选择|`DnsHostsFile.withDns`|外部消费者检查精确命中不发包，未命中按原名应用搜索策略，尾点、端口、停止、时钟和借用关闭边界。|

## D-052 / D-053：响应快照和 TLS 证据

[决策](../../DECISIONS.md#d-052共享响应快照和可选的-http2-声明长度限制)、[公共接口](../oros/api.md)、[具名通过记录](../../evidence/wirestack/wirestack-d052-053/unit-cases.txt)与[运行摘要](../../evidence/wirestack/wirestack-d052-053/runs.sha256)。专项验证，不替代整树交付。

|义务|实现与依据|判别断言|
|---|---|---|
|WS-HEAD-1：最终头与有序信息头|`HttpAdaptiveResponse.metadata`、`Http2Stream.acceptResponseHead`|`examples/h2_loopback/src/response_metadata_test.cj` 两项：共享快照不读正文，100/103 不混入 200，数组修改不影响后续读取；默认计数与显式保留、16/17 条上限见 `src/core/src/http/response_metadata_test.cj`。|
|WS-HEAD-2：独立尾部和授权|`HttpResponseMetadata`、`Http2Stream.receivedMetadata`|HTTP/1.1 末块及 H2 末尾 HEADERS 分开验证，原快照不变；撤销后不能新取 H2 头。|
|WS-HEAD-3：声明与实际长度|`Http2ResponsePolicy.admit`、原 `http2ResponseRemaining`|缺失、零、等于上限、超限、冲突、HEAD/304 和 CONNECT；核对流号、重置码和兄弟流数据。|
|WS-TLS-PEER-1：能力和退役|`TlsSession.peerEvidence`、`TlsPeerEvidenceReporting`|`unsupportedPeerEvidenceDoesNotImplyAnAnonymousPeer`、`abortWaitsForAdmittedPeerEvidenceAndRefusesNewQueries`。|
|WS-TLS-PEER-2：验证与恢复|`AwsLcEngine.peerEvidence`、`awsPeerEvidence`、原生 `oros_tls_engine_peer_chain_der`|`verifiedPeerEvidenceSurvivesEngineCloseWithoutConfusingSniAndPins`、`peerReportAcceptsTheFullAlpnProtocolNameRange`、`disjointAlpnIsRefusedDuringTheNativeHandshake`、`tickets.cj` 的双版本真实客户端及服务端。|

## Y06 增量：LinearRegex 与 Schema

[复跑与契约](../oros/json-linear-regex.md)；基线 `e62db95961`，限本次源码，不覆盖历史签收。

|义务|实现|断言与证据入口|
|---|---|---|
|LR01–02 同输入、阶段与分配归因|`src/json/json_qualification/linear_regex/src/main.cj`|`inputs.sha256`、`measure.py` 的退出码、分阶段耗时和 self 重写摘要；计数仅用隔离构建|
|LR03 标量边界、去重及资源上限|`linear_regex_match.cj`|`LinearRegexTest` 的空环、边界、精确扣费与 `differential.py`|
|LR04 长度判定与错误顺序|`boundedScalarCount`、`validateStringKeywords`|`scalarBoundsShareOneValueAndKeepViolationOrder`；节点与文档视图|
|LR05 引用和路径|`resolveReference`、`json_schema_paths.cj`|`repeatedReferencesChargeEvenOnHitsAndResetAfterFailure`、资源与方言回归|
|LR06a 同预算计费|`LinearRegexBudget`、`compileJsonSchemaRegexes`、`SchemaRegexTable`|`tableChargesStartAndEachAttemptAndFallsBackBeforeExecution`、`tableBudgetSpansPatternsAndResetsAcrossConcurrentValidations`；共用额度、超限、并发及恢复|
|LR06b 确定化上界与回退|`SchemaSubsetBuilder`、`isAnchoredAscii`|`boundedTablesAgreeWithNfaAcrossNullableAndOverlappingAlternatives`、`asciiRangeAndStateCapsNeverTruncateTheLanguage`、`schemaTableCapCountsDistinctPatternsAcrossTheGraph`；8/9 范围、16/17 子集、32/33 状态、64/65 模式|
|LR06c 大图|`src/json/json_qualification/linear_regex/`|`measure.py` 校验冻结原图旧版必须超限、新版必须成功，`boundaries.py` 校验同图三个位置的非法字符均报 pattern 违规；不比较不同完成量的性能|
|LR07–08 语义差分与消费对照|`src/json/json_qualification/linear_regex/`|`run_standards.py` 两通道、种子 20261221、同侧输入摘要；本地计时不签性能门|

[非网络增量复核](../oros/non-network-completeness.md#非网络增量复核)按 `ea48b6a` 核对 D-042（B1）、TC-01/02 与双工清理（B2）、Y02–Y08（B3）、注钟管道、字段工具、拆分取消及测试双工（B4）、TC-08 只读试用（E1）。编号沿用审查矩阵；[补验回执](../../evidence/non-network/non-network-ea48b6a/supplement.sha256)与原交付锚点分列，B3 不继承旧 Y08 资格。

[B3 交付复核](../oros/non-network-completeness.md#b3-交付复核)单列 `defc8f16d1` 加 Java 工具修正的 Y07、Y08 证据。[外部摘要](../../evidence/non-network/non-network-defc8f1/external.sha256)绑定 `final/` 三门及等字节导出消费；不覆盖旧断言映射或正式性能门。

## DR-04：网络第一阶段

`P3-01`、[D-066](../../DECISIONS.md#d-066网络第一阶段优化与原生复制)。下表为待验义务，非发布签收。

|义务|实现|断言|
|---|---|---|
|NET-OPT-BUILD|发布清单与重放工具|核验生产链优化、重定位、纯库链接及原 OOM 门槛|
|NET-OPT-COPY|`ByteView.copyToNative`、`LinuxStreamEngine`|`examples/bytes` 切片、空值、容量、重叠；流双向守卫、失败前缀与 ack|
|NET-OPT-CHUNK|`LinuxNetworkEngine`|`net-stream-parity` 的上下限、双向读写、并发额度及恢复|
|NET-OPT-WAKE|`SystemClock`|到期、撤销、重复撤销和已认领回调静默；注入时钟仍走原协议|
|NET-OPT-JOB|`StreamJob`|流和 TCP 控制共用委托；准备失败、停止、封存和退役窗口|

**NET-OPT-BUILD：纳入 D-073 八项增量的冻结候选通过。** 相对 `93cf0a1e…`，发布输入仅变化
七个集合文件及 API 手册。首次跨 SDK 的双轮结果被拒绝；固定 Linux x86_64 GNU、Daily
`1.3.0-alpha.20261225001009`、`-O2` 后同源码重跑，核心 2430/2430、消费场景 203/203、
矩阵 97/97，两轮集合 OOM 对照及 167 项制品一致性通过，独立重放 `verify_delivery.py` 通过。
仓外 `release-anchor.json` SHA-256 `2f9c0b2e71d8c2388386165c7e1b4a6f50009ffe2d3e56610c214ad86d103d3d`，
`artifacts.sha256` SHA-256 `eeb7a12909132e096c4ef277462a963f3a37a0df38dc5813e475eeda044c5773`。
只覆盖该锚点，不续签冻结后修改。

**NET-OPT-BUILD 后续冻结候选：三门通过。** Linux x86_64 GNU、Daily `1.3.0-alpha.15`、`-O2`。
[发布入口](../oros/release-ledger.md#4-复现方式)同轮 Daily 2411/2411（含下方历史 41 项）、203 个场景和
97 项矩阵通过；两轮 `order`、`index`、`clear` 均在 8 MB 捕获真实 OOM、验证原子性和恢复，
128 MB 对照成功。两次独立打包的 167 项逐件一致，`verify_delivery` 通过。
仓外 `release-anchor.json` SHA-256 `a3def0c6e0f21397bef3da08f8e3abdb41f3124c5eff14eefe5ff3f2222658fb`，
`artifacts.sha256` SHA-256 `2aa31a0c6626898e9d7023ad39414be650e41607eeed827ddeabe9afd139b5d5`。
结论仅绑定此锚点；未覆盖冻结后的变更或独立交付签收。

**历史阻断记录**（`5a2fd64` 加 [D-066 选定输入](../../evidence/wirestack/dr04-d066/selected.sha256)，
未合入并行集合改动）。`NET-OPT-BUILD` 为 `fail`：[原集合消费程序](../../evidence/wirestack/dr04-d066/oom.tsv)
在原 8 MB 限制下三项均退出 1，缺少捕获及恢复标记。完整 [Daily 未通过项](../../evidence/wirestack/dr04-d066/daily.tsv)
共 41 项；其中 19 项在仅将原版 `src/core/cjpm.toml` 改为 `-O2` 时也复现相同失败类别：
集合 13、HTTP 文件正文 1、HPACK 2、JSON 3。另 22 项未做同样对照，不能据此推断共同根因。
其余四项有[专项结果](../../evidence/wirestack/dr04-d066/stream.tsv)和
[仓外证据摘要](../../evidence/wirestack/dr04-d066/witnesses.sha256)，记 `partial`，不替代完整验收。

[协议构建记录](../../evidence/wirestack/dr04-d066/protocol.tsv)覆盖 12 个消费目标。完整脚本在外部密钥
待决回调检查时达到外层 3600 秒时限；保留原轮，核对输入摘要后在副本上单独通过余下的 TLS 1.2/1.3
待决回调、负编译及归档复核。分段记录不计为单轮全门通过。发布工具后续收紧了目标包名与收据前置
校验，已跑自测和实际编译日志复核，未重签失败候选。

## DR-04：网络第二阶段

[候选设计](../engineering/IMPLEMENTATION_PLAN.md#p3-01--dr-04网络第二阶段候选设计)，下列为评审条件，不是签收结论。

|义务|对照|必须区分的结果|
|---|---|---|
|NET-OPT-READY|相同调用方和负载，仅改变空闲唤醒后的首次尝试|已就绪时少一次零超时轮询；未就绪不忙等，停止先胜零尝试，已领取许可的实际前缀仍交付；异步热启动、双工、额度拒绝和控制顺序不变。|
|NET-OPT-NOTIFY|在 READY 上只增加通知首发|正常发送减少可写轮询；注入首次发送背压、中断、断连及撤防竞争，核对首因、记录数、逐条 ack、退役和 join。|
|NET-OPT-DIRECT|原生实现固定，单独切换 Direct 等待状态|对照 Async 和 Direct 的空操作、Busy、取消、截止、失败身份、自等拒绝及作用域退出；比较每请求分配和端到端耗时，不能以少建句柄代替实测。|

[候选记录](../engineering/PROGRESS.md#dr-04网络第二阶段候选未签收)对应以下断言，非整树发布结论：

- READY：`ol_stream_try_woken_tcp` 只复用首次许可路径；`SR-STOP`、`SR-RETRY`、`SR-UNKNOWN`
  分别检查许可胜序、无进展重试和不可用进度下的退役屏障。
- NOTIFY：`notify_probe.c` 的 `tcp_first_hint` 以真实 TCP 读触发首发，在完整队列锁协议下
  制造背压、注入 `EINTR` 或 `EPIPE`。故障时由生产路径唤醒对端，成功记录仍交付原字节。
  `SR-COMPLETION-BRIDGE` 要求九条通知事件按序出现；旧日志、缺失、重复和乱序反例均拒绝。
- DIRECT：`engine_test.cj` 的 `directWriterWaitsForDeliveryAndSharesTheAsyncSlot` 检查同槽拒绝、
  归还后重用与交付顺序；`directReadPreservesReservationFailureAndRecovers` 核对原异常与空操作预留。
  `SR-CLOCK`、`SR-AUTHORITY`、`SR-OBSERVERS` 补充截止、作用域与观察者证据。

## DR-04：W7 网络验证

[范围与判定](../oros/wirestack-matrix.md#dr-04安装版网络对照与长稳)；
[输入与记录](../../evidence/wirestack/dr04-5a2fd64/SHA256SUMS)。沿用 D-011，未更改历史映射。

|义务|入口|可复核结果|
|---|---|---|
|W7 安装消费与对照|`bench/network/build.sh`、`bench/network/run.py`|静态链接隔离；`measured.ndjson` 逐轮收发与校验；H1 未达参考线|
|W7 有界协议负载|`bench/http_core/run.py`|`http-functional.records` 的字节、终态、复用和并发检查；仅功能|
|W7 混合长稳|`bench/soak/run.py`、`bench/soak/src/`|`preflight-app.records` 与 `preflight-resources.ndjson` 为短测，不能代替 24 小时|

## DR-03：现版证据

[输入清单](../../evidence/non-network/dr03-ed10a01/inputs.sha256)绑定 `ed10a01f` 的源账本、三门、
V2 收据、归档和外部夹具。`observed` 表示定位到实测事件或指定范围内的组证据，不替代独立 `pass`。
以下 ID 与历史表一致，不按新路径重算历史摘要。

| 范围 | 反查方法 |
|---|---|
| Y01／Y08-API | [声明索引](../../evidence/non-network/dr03-ed10a01/json-api.tsv) 的 `api_line` 是 [API 原表](../oros/yjson-api.tsv) 含表头物理行号；同名重载按该行的属主和完整声明区分。 |
| Y02–Y08 回归 | [事件](../../evidence/non-network/dr03-ed10a01/json-events.tsv)和[分组](../../evidence/non-network/dr03-ed10a01/json-groups.tsv)的 `ledger_line` 互斥覆盖[断言原表](../oros/yjson-assertions.tsv)第 2–4056 行。按 `witness` 和 `line` 定位，原始行号不是测试 ID。 |
| Oros 自有 JSON／序列化 | [58 项索引](../../evidence/non-network/dr03-ed10a01/json-oros.tsv)对应[原义务](../oros/yjson-oros-obligations.tsv)；共享消费场景不重复计作独立用例。 |
| Y08 交付与资源 | [示例身份](../../evidence/non-network/dr03-ed10a01/json-doc-examples.tsv)、[分配观测](../../evidence/non-network/dr03-ed10a01/allocation.tsv)、[夹具源码](../../evidence/non-network/dr03-ed10a01/json-sources.sha256)、[事件摘要](../../evidence/non-network/dr03-ed10a01/json-witnesses.sha256)、[分组摘要](../../evidence/non-network/dr03-ed10a01/json-group-witnesses.sha256)。 |
| P4-01 | [82 项映射](../../evidence/non-network/dr03-ed10a01/p4-observations.tsv)按 `suite`、`id` 回指各批 `acceptance.tsv`；[事件摘录](../../evidence/non-network/dr03-ed10a01/p4-events.tsv)去除颜色、进程号和单测用时；[原件摘要](../../evidence/non-network/dr03-ed10a01/p4-witnesses.sha256)保留原始字节身份。 |

`SHA256SUMS` 只校验本轮留存文件。各 `.sha256` 是仓外原件索引：`source/` 为冻结仓库，`gates/`、
`release/` 为三门根，`daily/` 为其中 Daily，`public/`、`installed/` 分别为收据目录、解包根，
`external/` 为按文件名列出的外部输入，`p4/` 和 `supplement/` 分别为 P4 工作区和补验目录。
JSON 包测试日志按文件名登记，`programs/` 等是专项输出，不是仓内文件。
重放结论见[非网络复核](../oros/non-network-completeness.md#dr-03现版专项复核)。

## 终端消费扩展（D-043 至 D-045）

下列各子项独立判定。独立消费与测试编号不代表签收；源码绑定和发布状态见 [PROGRESS](../engineering/PROGRESS.md)。

|义务族|独立判据（按后缀区分）|场景／测试|
|---|---|---|
|TC-01|a 视图边界；b 早判非法；c Alt 等宽后恢复|S001–002 / T001|
|TC-02|a 跨块无别名；b 单字节替换；c 结束重启；d 长度失败不提交|S001–002 / T001|
|TC-03|a 负限不读；b 只探一字节；c 原异常；d 非法计数拒绝|S003 / T002|
|TC-04|a 整写；b 精确失败；c 显式刷新；d 无可写字符串别名|S004 / T002|
|TC-05|a 绝对边界；b STS 词法；c 极值和溢出；d 前缀不变|S005 / T003|
|TC-06|a 缺省与空；b 快照；c 仅展开主目录前缀|S006 / T003|
|TC-07|a SDK 等价；b 敏感搜索；c 筛选顺序|S007 / T004|
|TC-08|a 名字和域；b 普通文件；c 限额；d 增长与截断；e 释放|S008 / T005|
|TC-09|a 独占；b 精确写；c 复查；d 原子提交；e 身份清理；f 迟停|S009 / T005|
|TC-09g|暂存获取失败保留主错与有序次错；原 fd 恢复身份只用于清理；不删替换物；同根复用|S009 / T005|
|TC-09h|复查异常保持身份，撤销失败时保留原原因链和 I/O 进度；Error 不被覆盖；只撤销一次|S009 / T005|
|TC-10|a 显式搜索；b 提交与回滚；c 真实退出；d 逐路观察；e 合计仲裁|S010–011 / T006|
|TC-11|a 停止胜序；b 封存禁发；c 唯一回收；d 排空；e 槽位复用|S012 / T006|
|TC-12|a 保存冲突；b 剪贴板分类；c 默认链接隔离；d 终端恢复；e 构造回滚|S013–014 / T007|
|TC-10f|提交后认领前取消或到期，零启动|S012 / T006|
|TC-11f|主动清组后即使 EOF 也不是 Finished|S012 / T006|
|TC-12f|父目录被替换时拒绝发布，保留 dirty|S013 / T007|

### 实现、断言和复核入口

|义务|实现与断言|执行范围|
|---|---|---|
|TC-01、02|`text/utf8_scan`、`encoding/utf8_decoder` 同名包内测试；`examples/text`、`examples/encoding_stream`；下游 `AuditInputTest`、`Utf8StreamDecoderTest` 和 `Audit20261003PtyUtf8Test`|逐切点、空块、缓存别名、错误重扫及重启。02d 以 `checkedOutputSize` 验证算术，未构造超过 4 GiB 的真实字符串。|
|TC-03、04|`io/tools`、`io/standard_stream` → `standard_stream_test`、`examples/sync`；下游 `capabilities_render_test`、`media_boundary_test`、`MarkdownStudioSyntaxConfigBoundaryTest`|探测后后缀、负计数、真实短写前缀与保留数组、配置与媒体上限。|
|TC-05、06|`text/parse/parse`、`env/env` → `integer_literal_test`、`expand_user_home_test`、`examples/tools qualify-environment`；下游 `GifAsciiOptionParsingTest`|STS 字面量差分、区间、实时点查与快照。独立进程检查 NO_COLOR；调试器观察帧预算缺省、空、17、删除分别为 32、0、17、32。|
|TC-07|`text/search` → `search_test`、`examples/text`；下游 `InteractionBoundaryTest` 与 `WorkbenchModelTest`|整串小写差分、动作、标签和数字 ID。|
|TC-08、09|`rooted_file.cj`、`file_publish.cj`、`ol_file_publish.h` → `tests/consumer/src/file_publish.cj`、`examples/linux_file`|`fs-publish.log` / `FS-PUBLISH`：打开后增长和缩短、写入 2 字节后失败、刷新与关闭失败、替换暂存项、冲突与重入。`ol_probe_renameat` 在实际改名成功后、返回前扣留，取消不改写成功。|
|TC-09g|`ol_file_stage_begin_v2`、`ol_remove_stage`、`stageFailure` → `tests/consumer/native/file_publish_probe.c`、`tests/consumer/src/file_publish_early.cj`|`FS-PUBLISH` 分模式核对 14 次失败后重试、2 次替换物保留、7 条错误链。真实关闭后注错；不以历史无 early 事件的结果代证。|
|TC-09h|`abortPublication` → `callbackFailures`、`publishChecks`、`ol_test_stage_aborts`|`FS-PUBLISH`：两种模式各抛普通异常、I/O 异常、Error，实际替换暂存文件。6 次撤销、4 个 `ESTALE` 次错、原异常和替换物保留；撤销成功不改旧链。|
|TC-10、11|`process/tool`、`process/capture`、`src/platforms/linux/src/tool_*`、`ol_process_tool.h`、`ol_process_wait.h` → `capture_test`、`examples/process_policy`、`examples/process`、`tests/consumer/src/tool_run.cj`|`process-tool-run.log` / `PROC-TOOL`：发布取消但延迟通知、认领前撤销、权限、无解释器、退出 127、三路背压和封存回收。原生信号与回收按同一通道核序。|
|TC-12|下游 `examples/markdown_studio/src/file_studio_test.cj`、`src/platforms/linux/integration_test.cj`、`build_linux.sh`|默认和选配真实 PTY、保存与冲突、缺失文件父目录替换、驻留写入者和链接隔离。构造失败回滚按所有权逆序检视，未注入所有分配故障。|

独立检视及复审：标准流用真实写入前缀、负返回量和不会自捕的拒绝断言；暂存文件保持 inode 引用并保留清理错误；进程在预留后重采停止，按真实启动失败身份重试，并在控制关闭完成后合并释放错误；下游在首次检查缺失文档前绑定父目录。相应定向复审无遗留阻塞项，不代替发布证据。

[十四篇提案](../oros/design.md#4-官方边界与交付闭包)给出规范；[实施计划](../engineering/IMPLEMENTATION_PLAN.md)分配责任，[验收标准](ACCEPTANCE.md)定义判定。此页是全库能力族的索引；工作包开工时把适用要求拆成原子义务，未拆项不能判通过。历史 E 组及原始日志索引见 [PROGRESS.md](../engineering/PROGRESS.md)，仅适用于对应的冻结输入。整改候选的验证及裁决见[独立交付审查](../oros/delivery-audit.md)。

## 依赖与实施顺序

当前有两个生产 `cjpm` 模块：`oros` 包含纯基础包、`oros.io` 及纯上层协议，`oros_linux` 提供可选的原生后端。下图只画模块清单的直接路径依赖；子包间的 `import` 不另算模块。

```mermaid
flowchart LR
    Fault[consumer：故障注入] --> Linux[oros_linux]
    Fault --> Core[oros：纯基础]
    Linux --> Core
```

目标生产图的直接边以 [P1 基础依赖图](../oros/design.md#2-基础依赖图)和[全库包表](../oros/packages.md#1-生产包职责与阶段)为准；[选配、宏和测试边](../oros/packages.md#2-非核心依赖与可选集成)不属于默认闭包。下图仅画跨阶段的交付前置，不把资格前置误写成生产依赖：

```mermaid
flowchart LR
    Base[共享类型与作用域] --> IO[同步 I/O、Async/Direct、内存管道]
    Base --> Host[公共 Provider 接入]
    Host --> Notify[通知桥与队列]
    Notify --> Leaf[Linux 叶子资格]
    IO --> FS[fs 集成]
    Leaf --> FS
    Leaf --> Stream[TCP 与 OS pipe 资格]
    IO --> Tool[数据与 CLI]
    Stream --> Process[process]
    Stream --> Net[net]
    Tool --> App[配置与 HTTP 应用]
    Net --> App
```

## 架构与交付义务

| ID／规范 | 范围与负责工作包 | 实现或验收入口 | 基线状态 |
| --- | --- | --- | --- |
| `ARCH-PUBLIC`：[平台 §2–3](../oros/platform.md#2-源码事实与库层决策) | 仅公开标准 API；不改官方工具链，不借用兄弟包 `internal`；全部包 | 各生产清单和 imports；现有独立 `consumer` 及 `budget-negative` 只约束已执行的接入路径 | 原型部分实证；正式闭包待审 |
| `ARCH-OPTIONAL`：[包边界 §2](../oros/packages.md#2-非核心依赖与可选集成)／Native §11 | 纯库、HTTP 核心和主包分别不强绑 native、TLS、宏或 testing；`P0-01`、`P0-02`、`P0-03`、`P1-11`、`P3-01` | 独立纯库／正常 provider 构建和最终制品；正式模式、combined、HTTP/TLS 以后各自取证 | 原型正常构建资格由 `P0-01` 单列 |
| `ARCH-EXACT`：[平台 §4](../oros/platform.md#4-精确-io-的适配判定)／同步接口 §4 | 分资源提供精确失败量，不用通用 std OutputStream 假定进度；`P1-03`、`P1-10`、`P2-03` | Linux 叶子 `ol_io_once`、`returnRecord`；失败前缀、M4、M28、M31；stream 不复用许可 | Linux 叶子已运行切片；非通用资格 |
| `REL-SCOPE`：[总体 §4](../oros/design.md#4-官方边界与交付闭包)／[平台 §1](../oros/platform.md#1-固定源码与证据层级) | 保持规范闭包并按 SDK、ABI、平台、依赖、许可和版本独立验收；`P0-03` 与各阶段出口 | 十四页同源；可复现制品及外部消费矩阵 | 规范目录齐全；无发布资格 |

## P0-01 原型构建工程化义务

以下判定适用于实验模块名、静态库和指定 Daily 配置，不批准正式布局或运行契约。

| ID／来源 | 实现 | 独立断言与证据 | 结果 |
| --- | --- | --- | --- |
| `PKG-PLAIN`：包边界 §2.2／Native §11.4 的纯库闭包 | `examples/pure_io/cjpm.toml`、`main` | `E-P0-001`：未生成 native archive 即构建；`pure-build.log`、`pure.symbols` 与 `pure.dynamic` 无 provider；`pure.log` 确认区间数据和一次关闭 | 通过该配置 |
| `PKG-BYTES-LARGE`：§2.7 的复制成本与正确性 | `examples/bytes/src/large_overlap.cj` | `E-P0-003`：默认小用例在无 native 链接下运行；`large` 用例在 `cjHeapSize=8gb` 预算内通过，见 `bytes-large.log` | 该配置通过；旧实现的反例见 `PROGRESS.md` |
| `PKG-SELECT`：包边界 §2.2 的显式 provider | `examples/linux_file/cjpm.toml` 的 `[ffi.c]` | `E-P0-001`：空目录 `missing-native.log` 精确拒绝；`linux-build.log` 传入自建 archive 的目录，`linux.symbols` 有 `ol_engine_take` 而无夹具 interposition | 通过该配置 |
| `PKG-ARCHIVE`：Native §11 的自有 C 构建闭包 | `src/platforms/linux/build_native.sh`，原注入 `scripts/validate.sh` 不挪用该归档 | `E-P0-001`：`archive.members` 只有 `ol_native.o`；`archive.undefined` 引用真实 `pread`／`pwrite`／`close`；无测试外部替换符号；`native-build.log` 记录编译 | 通过；原型仍有内建探针控制 |
| `PKG-CONSUME`：Provider §12 的独立公开接入（构建切片） | `examples/linux_file/src/main.cj`，不启用 probe | `E-P0-001`：Async 定位短写、Direct 定位短读、目的后缀、共享游标、文件 close 和引擎 shutdown；`linux.log` 与 `AabAAAA` 文件断言 | 通过该示例；不代表 Provider 全部条款 |
| `PKG-PROVENANCE`：[验收 §2](ACCEPTANCE.md#2-交付资格五道门槛) | `scripts/validate_packaging.sh` 的独立源码快照、Daily／架构拦截及制品摘要 | `E-P0-001`：`source-check.log`、`sdk.txt`、`platform.txt`、`artifacts.sha256` | 通过该配置；未发布制品 |

## P1-01a 字节视图义务

实现统一在 [`byte_view.cj`](../../src/core/src/bytes/byte_view.cj)，外部断言在 [`examples/bytes`](../../examples/bytes/src/main.cj)。`E-P0-002` 记录纯链接和公开断言；`E-P1-005` 验证迁移没有破坏 provider 路径。零拷贝与复制的成本结论来自源路径审阅，不用输出正确推导分配次数。

| ID／Foundation §2 | 实现 | 断言／证据 |
| --- | --- | --- |
| `BV-ARRAY` §2.2、2.4 | `init(Array)` 保存描述符、`size` 为字节数 | `aliasesAndSnapshots`：非零起点嵌套视图跟随原数组修改；空区间长度为零 |
| `BV-UTF8` §2.3 | `init(String)` 仅取公开 `rawData` 描述符 | `utf8`：子字符串的六个 UTF-8 字节、非字符边界切片；修改快照不影响字符串 |
| `BV-BOUNDS` §2.5–2.6 | 索引范围检查、`slice` 先用减法检查 | `rangeBoundaries`：精确尾端空切片、负值、上界与 `Int64.Max`；`aliasesAndSnapshots` 检查相对索引 |
| `BV-COPY` §2.7 | `copyTo` 在标准复制之前检查目的描述符 | `overlappingCopies`：独立描述符双向重叠与前后缀；`rangeBoundaries`：不越目的边界，空操作也校验偏移 |
| `BV-COPY-LARGE` §2.7 的 memmove 结果保证 | 固定源码的 `Array.copyTo` 对动态长度按 `INT32_MAX & ~7` 上升分块；`copyTo` 以同一上限切分，并对同存储的前向重叠逆序 | `bytes large`：一发跨越分块边界的 2 GiB 前向重叠；旧实现稳定失败，`E-P0-003` 通过 |
| `BV-SNAPSHOT` §2.8 | `toArray` 对已验证范围取描述符并直接 `clone` | `aliasesAndSnapshots`／`utf8`：原数组、视图、多个结果互不混淆；空结果合法 |
| `BV-PURE`：包边界 §2.2、Foundation §1 | `src/core/cjpm.toml` 无外部依赖；旧声明删除 | `bytes-build.log`、`bytes.symbols`、`bytes.dynamic`；迁移后 M27 写入区间及原矩阵 |

## P1 能力族

“缺失”描述源码，“未验证”描述证据；有原型不等于符合正式 API。M、PR、NE 和同步／异步轨迹作为原子义务的反查入口，不代替义务清单。

本次 Linux x86_64 Daily 重新验收见[正式发布复核](../oros/release-signoff.md)：按候选分别列出实际读取的断言、原始证据及未闭项。本页的 `E-*`、场景数与阶段出口均限其历史输入。例如下文 `APP-EXIT` 的 11 个 OS 退出属于 `E-P3-031`，不是后续候选的用例数。

| ID／规范来源 | 工作包 | 实现与现有断言 | 尚未闭合 |
| --- | --- | --- | --- |
| `BYTES-VIEW`：[Foundation §2](../oros/foundations.md#2-byteview) | `P1-01a` | `oros.bytes.ByteView` 的实现、测试和证据见上表 | 只覆盖视图，不代表 `BYTES-STORAGE` 或 `P1-01` 已完成 |
| `BYTES-STORAGE`：[包边界 §3.1](../oros/packages.md#31-存储文本与流) | `P1-01` | `src/core/src/bytes/byte_buffer.cj`：增长、压缩、前缀复用、视图与快照。`examples/sync/src/storage_qualification.cj` 从公开入口施加实际堆上限 | `E-P0-004`；`E-P1-050` 独立验证 append／reserve 分配被拒后状态不变、原对象可用，视图和快照按契约保持。 |
| `TIME-DOMAIN`：[Foundation §5](../oros/foundations.md#5-monotonicinstant)／Provider §3.6 | `P1-01`、`P1-05` | `src/core/src/time/clock.cj:ClockDomain/MonotonicInstant/Clock/WakeToken/SystemClock`；`IOOptions.deadline` 已改型；`examples/time` 断言跨域拒绝、Duration 与同域解码；`timer-quiet`、M31 保持 | 跨域 deadline 在 `start`／`terminal` 变更前拒绝；其他 SDK 的时钟源未验证 |
| `PATH-LEXICAL`：[包边界 §1](../oros/packages.md#1-生产包职责与阶段) | `P1-01` | `src/core/src/path/path.cj:Path`：保留拼写、`join`、`parent`、`fileName`、`isAbsolute`、`normalize`、按拼写等值与哈希；含 NUL 拒绝 | `examples/path` 覆盖 22 行词法矩阵与 11 行 join；Linux 剖面（`/` 唯一分隔符）；不做文件系统或符号链接解析。见 [D-010](../../DECISIONS.md) |
| `TEXT-PURE`：[包边界 §3.1](../oros/packages.md#31-存储文本与流) | `P1-02` | `src/core/src/text/text.cj`：`runeCount`、`isAscii`、`sliceRunes`（按码点）、`byteOffsetOfRune`、`escapeAscii`／`unescapeAscii`、`isTrimmed` | `examples/text` 覆盖码点切片边界、非法范围、UTF-8 透传与非法转义拒绝；格式化与解析分别留给 `oros.text.fmt`／`oros.text.parse` |
| `CONC-STOP`：[Foundation §3–4](../oros/foundations.md#3-cancellationtoken) | `P1-02` | `src/core/src/concurrent/scope.cj`；`examples/concurrent` 断言已取消时订阅前交付、注销抑制未执行回调、重复取消只一次 | 分配失败路径未实测；并发交错仅有外部单线程断言与 Daily 场景 |
| `CONC-SCOPE`：[Foundation §6](../oros/foundations.md#6-最小任务作用域) | `P1-02`、`P1-05` | `spawnScoped`、`TaskScope`、`RetirementRegistration`；`examples/concurrent` 断言退出等待退役、重复退役无副作用；`scope-exit`、`observer-isolation`、M10、M34 | 登记失败与 identity 复用未在外部夹具单独断言 |
| `CONC-PIPELINE`：[包边界 §1](../oros/packages.md#1-生产包职责与阶段) | `P1-02` | `src/core/src/concurrent/channel.cj:Channel`（硬容量、`trySend`、close 后先排空再 End）、`scope.cj:Limiter/Permit`（阻塞与 `tryAcquire`、锁内幂等归还） | 通用完成设施（Promise 类）未实现；阻塞等待中的 send／acquire 无内建停止通道，由调用方作用域组织 |
| `SYNC-CAP`：[同步接口 §3–4](../oros-io/interfaces.md#3-基础能力接口) | `P1-03` | `src/core/src/io/contracts.cj`：`Reader`／`Writer`／`ByteWriter`／`Flusher`／`Seekable`／`Sized`／`Resizable`／`ReaderAt`／`WriterAt`／`BufferedRead`，`SeekFrom.Begin` 对齐规范，`IOErrorKind` 补齐 12 类与 `CopyException` | `examples/sync` 断言精确进度（含 `readToEnd` 的探测字节计数）、异常分类、截断后游标不动、越尾空视图与写端点溢出拒绝；标准 `Resource` 关闭顺序由既有 `BufferedWriter` 路径覆盖 |
| `SYNC-MEM`：[同步接口 §5](../oros-io/interfaces.md#5-内存介质) | `P1-03` | `src/core/src/io/{memory_stream,bytes_reader,byte_queue}.cj`：独占 `MemoryStream`、共享视图 `BytesReader`、环形 `ByteQueue` | `E-P1-026` 覆盖零容量、首次增长、`takeBytes()` 后容量归零、`consume(0)` 无操作和 `clear()` 保留容量；`E-P1-027` 覆盖 O(1) exact-fit 转移：`MemoryStream` 的 `used == bytes.size`、`ByteQueue` 的 `head == 0 && count == storage.size` 时直接转移 backing array，其他布局整理复制；转移后可继续使用且容量归零。 |
| `SYNC-VIEW-GROWTH`：[同步接口 §3.14、§5](../oros-io/interfaces.md) | `P1-03` | `examples/sync/src/storage_qualification.cj`：`storagePeekLifetime`、`storageGrowth`。`scripts/validate_packaging.sh` 分进程调用 control／capped 两模式 | `E-P1-050`：真实分配拒绝、同实例恢复、只在有效期内观测旧视图；默认消费不要求子进程或低内存配置。 |
| `SYNC-WRAP`：[同步接口 §6](../oros-io/interfaces.md#6-缓冲与组合) | `P1-03` | `src/core/src/io/{buffered_reader,buffered_writer,reader_combinators}.cj`：通用 `BufferedReader<R>`／`BufferedWriter<W>`、`ChainReader<R>`／`LimitedReader<R>`；缓冲读取关闭前释放缓存，写缓冲保留部分进度／pending 后缀并检查定位边界，组合读取按 EOF 与限额推进且不接管下层所有权 | `tests/consumer/src/sync_buffered_reader.cj`、`sync_buffered_writer.cj`、`sync_reader_combinators.cj` 的定向场景覆盖游标、seek/length、关闭失败、精确部分错误与重试、嵌套 flush 进度、EOF／异常推进、限额边界和输入引用快照 |
| `SYNC-TOOLS`：[同步接口 §7–8](../oros-io/interfaces.md#7-整段工具函数) | `P1-03` | `src/core/src/io/tools.cj`：`readExact`／`writeAll`／`readToEnd`／`copy`，失败时携带已完成前缀与 `CopyException.pending` | `Utf8Reader`／`Utf8Writer` 见 `src/core/src/io/utf8*.cj`：严格解码、三种行结束符、按 rune 计数限额、`Faulted`、迭代器；`examples/sync` 的 `copy` 回归以 2 字节缓冲复制 5 字节，并经每次只接收 1 字节的目标 writer 验证内容与 5 次写入 |
| `ASYNC-LEAF`：[异步接口 §2–5](../oros-io/async/interfaces.md#2-取消选项与操作结果) | `P1-04`、`P1-05`、`P1-10` | `Operation`、`ProviderEngine`、`AsyncFile/DirectFile`；`p2-*`、`three-observers`、M8、M10、M11、M31、M34；`composition.cj` 的 `InheritedStopOffer` 在公开停止前向活动权威提出停止 | `composition_test.cj` 将回调固定在子通知前，对直接祖先、已加入关闭和纯 no-drain 分别验证 claim；独立 Linux 文件路径见 `async-composition`。不以文件结果代替内存或完整 provider 资格 |
| `ASYNC-COMPOSE`：[异步接口 §4、§6–8](../oros-io/async/interfaces.md#4-整段工具) | `P1-04` | 立即内存 `memory_readers.cj`／`memory_stream_io.cj`／`byte_queue_io.cj`；托管管道 `pipe.cj`／`pipe_state.cj`；整段工具、缓冲、组合读及严格 UTF-8，沿 D-012 继承时钟和停止上下文 | [P1-04 验收记录](../engineering/PROGRESS.md#p1-04-验收记录)：`E-P1-048` 工厂负编译、`E-P1-049` 表示上限断言与整包独立签收；源码锚点 `3c81a711c3`。不合并到叶子文件 M1–M36 或原生流 P2-03 |
| `TEST-SUPPORT`：[包边界 §3.3](../oros/packages.md#33-官方复用与测试) | `P1-03` | `src/core/src/testing/{scripted,manual_clock,scripted_retirement}.cj`：短传输、精确失败前缀、假时钟、托管晚完成与原权威退役 | `E-P1-051`：`examples/testing` 经真实 `ProviderEngine` 区分停止、封存、退役与作用域退出。Async／Direct 同槽 `Busy(0)` 不派发，封存前缀受接纳容量约束；委托前原 `Exception`／`Error` 不丢失，精确额度可复用。测试包不承担原生 provider 的退出及回收义务。 |
| `NIO-HOST`：[Provider §12–13](../oros/provider.md#12-合规检查表) | `P1-05`、`P1-07`–`P1-10` | `ProviderEngine`、`ProviderBinding/Host`、`Admission`、`LinuxBinding`；公开消费、三个负编译诊断、M12–M36 对应断言 | 原子合规核对；跨包时钟、能力声明／记录完整性、测试控制可见性；已核对缺口见 [PROGRESS.md](../engineering/PROGRESS.md) |
| `NIO-NOTIFY`：[Native §4–9、NE01–15](../oros/native-io.md#10-规范轨迹) | `P1-06`、`P1-10` | `ol_native.c` POSIX worker、loopback 与各队列；M5–M7、M19、M24；M6 数据通道与断连收拢见 `E-P2-019`／`E-P2-020` | `nm-m6-notify` 断言记录仍交付，日志保留实际 `deferred` 值；断连用 probe 条件栅栏证明停接纳、绑定退役与 `joined=1`。M6 场景不替代其余 Native I/O 资格 |
| `NIO-FILE`：[Native §12](../oros/native-io.md#12-最小验证方案) | `P1-07`–`P1-10` | `LinuxEngine.openExisting` 和叶子文件读、写、定位、查询、关闭；`scripts/matrix.py` 指向 M1–M36 断言 | POSIX Linux 文件原型；[发布账本](../oros/release-ledger.md#i1i7-逐项证据入口)另列 I1–I7 现行判据。历史映射不代候选取证，文件结果不授予 libuv、其他 SDK、平台或 stream 资格。 |
| `FS-SURFACE`：[包边界 §1](../oros/packages.md#1-生产包职责与阶段) | `P1-11` | 设计见 [fs.md](../oros/fs.md)：`oros.fs` 只提供 `oros.io` 能力的文件系统实现，目录／真路径／`FileInfo`／临时资源直接用 `std.fs`；实现见 `src/core/src/fs/fs.cj` 与 `src/platforms/linux/src/fs_backend.cj` | 六项义务均有证据：`FS-PURE`／`FS-ABSENT`／`FS-OPEN` 拒绝半边见 `E-P1-022`（`examples/fs`），`FS-OPEN` 成功半边／`FS-PROGRESS`／`FS-SHARE`／`FS-CLOSE` 见 `E-P1-023`（`tests/consumer/src/fs_matrix.cj`）；唯一已获资格后端只支持 `ReadWrite` 打开已存在文件；watch/mmap/锁明确不在范围 |

## P2–P4 范围与工作包分配

本表列出 P2–P4 的范围与工作包分配，不替代逐义务验收。已有实现和证据按各行标注；未实现与未验证项不能因相邻包通过而继承结论。

| ID | 负责工作包 | 需分别设计和验收的交付范围 |
| --- | --- | --- |
| `TOOLS-VALUE` | `P2-01`、`P2-01-collection` | binary、text.fmt、text.parse、collection、iter、algorithm、env；历史外部消费与评审修复见 `E-P2-001`／`E-P2-035`；`collection` 仅在出现明确收益需求时建设，[D-060 `LinkedHashMap` 义务](#p2-01-collectionlinkedhashmap-义务)（`T004–T007`）已独立验收通过（见 [acceptance.tsv](../../evidence/p2/p2-01-collection/acceptance.tsv)） |
| `TOOLS-DATA` | `P2-02` | `E-P2-002`／`E-P2-035` 对应历史内存编码、JSON、值树与显式 CLI。当前源码分别用 `examples/encoding_stream`、`examples/json_stream` 验证增量 I/O 与显式字段映射，用 `examples/tools` 验证运行时声明、`usage`、子命令和补全；派生宏单列可选，不由这些入口授予资格。 |
| `TOOLS-STREAM` | `P2-03` | `E-P2-059` 签收指定 Linux x86_64 Daily 正常静态 provider 的 TCP／OS pipe。`E-P2-018` 分别门控 TCP 哨兵子视图和 post-send `Cancelled(k)`，`E-P2-021`–`025` 分开半关闭、读退役、旧代完成与关闭。其余 `SR-*` 条款和范围见 [`provider-resource-kinds.md`](../oros/provider-resource-kinds.md)；不代证公开网络、进程或发布资格。 |
| `TOOLS-PROCESS` | `P2-04` | process，区分 exit、EOF、限额、取消、释放和回收；见 [`PROC-*`](#p2-04-进程管线义务) |
| `TOOLS-TERM` | `P2-05` | [八项工具链义务](#p2-05-工具链应用义务)已按 `E-P2-089` 独立签收；`term` 未选。 |
| `APP-NET` | `P3-01` | `E-P3-030` 整包技术签收。`E-P3-012`–`025` 验 TCP／UDP、明文 HTTP、显式解析及 URL；`026`–`030` 验端点 pin、取消／退役、交付前停止、登记回滚及通知故障。与文件矩阵分开。 |
| `APP-CONFIG` | `P3-02` | CSV、TOML 处理整段文本；TOML 限额度内子集，解析与渲染分别取证。`E-P3-002`／`E-P3-004` 是旧 CSV 解析／渲染、TOML 解析与配置、日志证据；TOML 渲染另见 `examples/tools`。文件／异步 sink 与 `config.deriving` 单列可选。 |
| `APP-EXIT` | `P3-03` | [配置与网络应用义务](#p3-03-配置与网络应用义务)已按 `E-P3-031` 独立签收；11 个 OS 退出、独立对端和最终制品摘要共同取证。 |
| `EXT-PLATFORM` | `P4-01` | os、crypto、tls、compress、archive、regex；确认 provider、ABI、许可、无降级 |
| `EXT-VALUES` | `P4-01` | random、uuid、semver、hash、numeric、glob；不得把普通随机用作安全生成 |
| `EXT-RESOURCES` | `P4-01` | cache、pool、db、metrics；驱动和导出器按独立制品验收 |

`P4-01` 先为已选条目登记子工作包和使用场景；未选择者不是已交付。完整项目交付以约定范围内所有工作包独立通过为准。

### D-051：归档索引与查询

[决策](../../DECISIONS.md#d-051第四批归档索引与查询)及[工作包](../engineering/IMPLEMENTATION_PLAN.md#d-051归档索引与查询)。按后缀分别裁决，第三方 provider 的交付不由核心通过推定。

| 包 | 义务与断言 |
|---|---|
| db | DB1 单语句与位置参数；DB2 五类值及二进制、空值；DB3 流式消费、提前停止和快照；DB4 SQL、行数和字节预算；DB5 提交与异常回滚；DB6 会话失效与池回收；DB7 借用停止及关闭；DB8 原生错误和外部重开 |
| os | OS1 容量单位及溢出；OS2 路径与 errno；OS3 共享、排他、竞争；OS4 释放、重复终结及跨进程 |
| regex | RX1 显式编译和错误偏移；RX2 整串与搜索；RX3 UTF-8 字节、空组和缺席；RX4 输入、模式、匹配、深度与捕获预算；RX5 关闭与结果独立 |
| numeric | N1 规范值、零分母；N2 精确四则及零除；N3 比较与散列；N4 空样本与奇偶中位数；N5 整数极值、均值与输入不变 |
| 组合 | X1 静态纯库不强制链接；X2 选配及漏装拒绝；X3 归档、锁、筛选、写入与统计外部消费 |

[独立逐项裁决](../../evidence/p4/p4-d051/acceptance.tsv)引用本节 ID 及 [API 契约](../oros/api.md#归档索引与查询d-051)。`914d32ead0` 的[原始 37 项](../../evidence/p4/p4-d051/selected.sha256)和[修订版 37 项](../../evidence/p4/p4-d051/accepted.sha256)仅差 `src/platforms/linux/oros_linux_pcre2/src/pcre2.cj` 及其测试。原版 RX5 失败，旧记录不追授。修订版另见[支持范围](../../SUPPORT.md#d-051归档索引与查询)和[验收索引](../../evidence/p4/p4-d051/signoff.sha256)。

- `core3.log`、`os2.log`、`sqlite5.log`、`space.log` 是同源专项运行的断言。其依赖清单与已推送版仅有 `src/core/src/archive/tar.cj` 的 `Byte` 到 `UInt8` 差异，不进入这些包的调用闭包。跨包索引应用使用新 TAR 实现重新构建。`rx-cjpm.log`、`app-test-cjpm.log`、`interop.log` 分别为修订版的 PCRE2 模块、应用清理测试和独立对端，未用初轮结果代替。
- [纯库外部断言](../../tests/supplemental/d051/pure.cj)分别链接普通静态模块和打包 A 重定位后的 `.cjo`、`liboros.so`；核对 `ldd` 后再用同一程序加载打包 B 的库。`values.log`、`combined.log`、`second.log` 对应三次执行。独立原生消费用 [SQLite](../../tests/supplemental/d051/sqlite.cj)、[OS](../../tests/supplemental/d051/os.cj)、[PCRE2](../../tests/supplemental/d051/pcre2.cj)，仅选择各自普通应用构建的静态模块及原生归档，`links.log` 由 `readelf -d`、`nm` 的动态库和适配符号分别判定。SQLite 先对新文件执行，再将其设为只读，以可读不可写的非特权身份传入原路径和指向它的符号链接。
- RX5 的 `original.log` 为同探针旧版失败；`production-check.log` 为修订版非单测 `.a` 与 `.cjo` 成对链接的结果。`limits-valgrind.log` 只覆盖[原生编译上限探针](../../tests/supplemental/d051/compile_limits.c)：链接 `-Wl,--wrap=pcre2_set_max_pattern_compiled_length_8` 后原值转发，两次设置成功，较大表达式实际触发系统引擎错误 120，不推断命中了 1 MiB 阈值。

[初轮源码](../../evidence/p4/p4-d051/selected.sha256)与[原始结果摘要](../../evidence/p4/p4-d051/receipts.sha256)分别相对初轮仓库和仓外专项目录。以下为定向验证映射，非发布裁决。

| 义务 | 实现、区分断言与实测入口 |
|---|---|
| DB1–4 | `src/platforms/linux/oros_linux_sqlite` 的 `ol_sql_prepare`、`bindAll`、`streamRows`、`decode` → `driver_test.cj` 验证无效语句无写入，NULL/空 BLOB/内嵌 NUL 区分，行与参数字节限额，超出行数不交付；`stoppingTheFirstRowNeverEvaluatesTheSecond` 对照第二行求值失败。`sqlite5.log`。 |
| DB5–8 | `src/core/src/db/database.cj`、`ol_sql_control` → `busyCommitRollsBackAndAllowsTheNextTransaction` 固定提交冲突；`ownership_test.cj` 对真实回滚、关闭次序及附错链、跨线程使用、取消和排空作断言；`temporarySchemaCannotShadowAPersistentTableAcrossLeases` 复开核对持久行。`sqlite5.log`、`index-interop.log`。 |
| OS1–4 | `src/platforms/linux/oros_linux_os` 的 `ol_os_space`、`ol_os_try_lock`、`HeldLock` → `os_test.cj` 验证 errno、竞争、符号链接、旧锁重复关闭和重借；[空间探针](../../tests/consumer/native/os_space_probe.c)仅在测试链接时包裹 statvfs，检查零单位、三种溢出和原输出不变。`space.log`、`os2.log`、`index-interop.log`。 |
| RX1–5 | `src/core/src/regex` 与 `src/platforms/linux/oros_linux_pcre2` 的 `ol_rx_compile`、`ol_rx_match`、`Program` → `regex_test.cj`、`pcre2_test.cj`：UTF-8 编译偏移 4，空/缺席捕获、首尾锚定和起点重置；匹配、深度和堆限额分别观察 -47、-53、-63，关闭后旧结果可读。`core3.log`、`pcre3.log`。 |
| N1–5 | `src/core/src/numeric` 的 `Rational`、`describeIntegers` → `numeric_test.cj` 对照约分与等价散列、非机器宽度数、同号和异号极值、奇偶中位数和输入快照。`core3.log`、`daily-final.log`。 |
| X1–3 | `readelf -d`、`nm` 核对各选配和纯值组合；分别去掉三个归档须命中对应缺库诊断。示例 `release_test.cj` 验证双错主因；[Python 对端](../../tests/consumer/interop/archive_index_interop.py)实测跨进程锁、数据库冲突回滚和精确输出。`final-links.log`、`no-*.log`、`index-test.log`、`index-interop.log`。 |

### D-050：资源复用与指标

[选择与边界](../../DECISIONS.md#d-050第三批资源复用与指标)对应 [P4-01 子工作包](../engineering/IMPLEMENTATION_PLAN.md#d-050资源复用与指标)。以下后缀分别裁决，不以示例代替逐项检查。

| 包 | 义务及区分断言 |
|---|---|
| cache | C1 非法限额；C2 访问提升与容量淘汰；C3 写入 TTL 等号过期、命中不续；C4 覆盖换序、过期先于淘汰；C5 移除、清空与并发 |
| pool | P1 限额与即时拒绝；P2 复用、幂等归还、丢弃；P3 空闲到期；P4 创建失败及回滚；P5 有界 FIFO、不插队；P6 取消与注销；P7 同域限期、异域拒绝；P8 关闭拒绝与在借保留；P9 等待排空、取消与超时；P10 销毁失败、回调退出及自等拒绝 |
| metrics | MTR1 单调计数、MTR2 有符号仪表、MTR3 分桶和总量、MTR4 溢出不改状态、MTR5 注册限额及名字冲突、MTR6 并发与快照隔离、MTR7 文本语法及输出预算、MTR8 无隐式传输的独立消费 |

[接口](../oros/api.md#资源复用和指标d-050)及[独立裁决](../../evidence/p4/p4-d050/acceptance.tsv)按以上 ID 关联。实现和同包测试位于 `src/core/src/<包名>/`；`prometheus/` 为 `metrics` 的子包。裁决中的 `core.log` 和 `static.log` 分别来自修订版四包测试和 [外部断言](../../tests/supplemental/d050/combined.cj) 的静态构建。`resource-policies.log` 属于完整 Daily。`metrics.txt`、`interop.log` 由归档示例与 Python 解析器产生；重定位消费另核对两份输出与静态结果一致。

[交接探针](../../tests/supplemental/d050/handoff.sh)在独立目录复制池、时钟及并发包，只在 `signal.sampled` 成功返回、外层 `finally` 尚未执行时暂停首次取槽的队首。使用 `bash tests/supplemental/d050/handoff.sh "$source" "$new_dir"`，源分别为[初审输入](../../evidence/p4/p4-d050/initial.sha256)与[修订输入](../../evidence/p4/p4-d050/selected.sha256)。`old.log` 必须观察到已取槽仍占等待位且下一人被拒，`fixed.log` 必须通过[同一组断言](../../tests/supplemental/d050/handoff_test.cj)。探针不进入产品构建。

下表与[初轮回执索引](../../evidence/p4/p4-d050/receipts.sha256)保留实现期的定向记录；初轮 `selected.sha256` 对应库内 `initial.sha256`。发布证据及范围见 [PROGRESS](../engineering/PROGRESS.md)。

| 义务 | 实现及断言 | 原始事件 |
|---|---|---|
| C1–C5 | `src/core/src/cache/lru_cache.cj`：`expire` 按写序、`promote` 按访问序。`lru_cache_test.cj` 的 `capacityAndAccessOrder`、`recentHitDoesNotProtectAnExpiredKey`、`delayedWriterCannotRegressExpiryOrder` 和 `concurrentReplacementHasOneFirstWriter` 核对等号过期、旧采样晚到与 16 个覆盖值守恒。 | `final-tests.log`：`oros.cache` |
| P1–P4、P8、P10 | `src/core/src/pool/pool.cj`、`admission.cj` 的租约、预留和销毁。`pool_test.cj` 覆盖满载、并发丢弃、到期、创建中封存、替换双失败窗口、三项全退役及原 `Error` 优先、自等拒绝。 | `final-tests.log`：`oros.pool` |
| P5–P9 | `src/core/src/pool/wait.cj` 与 `admission.cj` 的排队和观察者。`wait_test.cj` 用时钟登记、采样和注销固定窗口；核对停止优先于旧采样重试、到期优先于队满、撤销后零待唤醒，以及销毁未返回时槽位仍占用。 | `final-tests.log`：`oros.pool` |
| MTR1–MTR6 | `src/core/src/metrics/` 的 `instruments.cj` 和 `registry.cj`。`instruments_test.cj` 对照正负溢出前后、两种注册次序、桶边界及 8 个写者的中间快照 8 和最终计数 800。 | `final-tests.log`：`oros.metrics` |
| MTR7–MTR8 | `src/core/src/metrics/prometheus/text.cj` 只依赖样本。`text_test.cj` 核对整段文本、少一字节和正负大整数桶冲突。[应用](../../examples/archive_metrics/src/main.cj)输出由外部解析器消费；[Daily 入口](../../tests/consumer/src/resource_policies.cj)验证三包协作。 | `final-tests.log`：`oros.metrics.prometheus`；`interop.log`、`metrics.txt`、`final-daily.log` |

### D-049：版本化打包

[独立逐项裁决](../../evidence/p4/p4-d049/acceptance.tsv)以本节 ID 对应下表，源条款见 [API 契约](../oros/api.md#版本化打包与抽样d-049)。实现和同名测试按工作包后缀在 `src/core/src/` 下定位；Z 的 `codec.cj` 及测试在 `src/platforms/linux/oros_linux_zlib/src/`，原生函数在其 `native/`。`check_*` 位于 `tests/consumer/interop/bundle_interop.py`，`combined.cj`、`session.gdb` 位于 `tests/supplemental/d049/`。

[证据摘要](../../evidence/p4/p4-d049/receipts.sha256)为仓外原件索引：`targeted/` 对应专项原始目录，`delivery/` 对应三门运行目录，`acceptance/` 对应补证目录；表内 `core.log`、`provider.log`、`tools.log`、`missing.log` 属于专项，其余日志属补证。`repo/` 指仓库根。用 `sha256sum -c` 在按这四个前缀装配的目录中验证。`artifacts.sha256` 另以专项目录为根。原件不可得时重新取证，不以索引替代执行。

补证在指定 SDK 环境中将 `packaging-a/source/combined-delivery/oros` 整目录复制到 `$both/oros`，执行 `cjc --import-path="$both" -L "$both/oros" -loros tests/supplemental/d049/combined.cj -o "$accept/consumer"`，以该目录为 `LD_LIBRARY_PATH` 首项检查 `ldd` 后运行。对专项 `app/release/bin/main` 执行 `gdb -q -nx -batch -ex "set \$expected=$status" -x tests/supplemental/d049/session.gdb --args "$exe" "$op" "$format" "$in" "$out"`。成功组为 `Hello Oros` 的 gzip 编解码，失败组为非 gzip 文本、需要 `hello` 字典的 zlib 流、解压为 20 MiB 零字节再加 `X` 的 gzip 流；分别期望退出 0 和 3。

[决策](../../DECISIONS.md#d-049版本化文件包与抽样复核)与[工作包](../engineering/IMPLEMENTATION_PLAN.md#d-049版本化打包与复核)。以下 ID 后缀逐项裁决；实现和同包 `*_test.cj` 位于 `src/core/src/<包名>/`，压缩协议在 `src/core/src/compress/`，Z1–Z6 的实现和测试另在 `src/platforms/linux/oros_linux_zlib/`。外部工具 [bundle](../../examples/bundle/src/main.cj) 和[格式互操作](../../tests/consumer/interop/bundle_interop.py)覆盖跨包消费；执行证据见 [PROGRESS](../engineering/PROGRESS.md)。

| 工作包后缀 | 义务及断言 |
|---|---|
| glob | G1 原路径分段；G2 单码点和范围；G3 递归通配零段与多段；G4 坏模式拒绝 |
| semver | V1 完整语法与原文；V2 数字不窄化；V3 预发布排序；V4 元数据不参与优先级；V5 半开区间 |
| uuid | U1 严格文本；U2 16 字节网络序与无别名；U3 v4 位域；U4 错长与熵源失败 |
| random | R1 固定序列；R2 正上界及非法调用不推进；R3 洗牌排列；R4 不放回且不改输入 |
| hash | H1 三种算法独立向量；H2 跨块与种子；H3 快照；H4 复位 |
| compress | Z1 三种格式互操作；Z2 输入上限与探测；Z3 输出上限；Z4 截断、损坏与尾随；Z5 读写失败精确前缀；Z6 显式链接与确定释放 |
| archive | A1 USTAR 双向；A2 ZIP32 Store 双向；A3 Deflate 显式选择；A4 路径与重名；A5 条目及字节限额；A6 头、目录、长度与校验；A7 短写与进度 |

## yjson 并入义务

适用 [D-018](../../DECISIONS.md#d-018json-保留合法十进制数字的原字面) 与 [Y01 固定清单](../oros/yjson-intake.md)。这一交付线承接 `P2-02/TOOLS-DATA`、`P3-02/APP-CONFIG`，并重跑 `TERM-JSON`；状态见 [独立恢复点](../engineering/PROGRESS.md#yjson-独立恢复点)。首版审计原行和日志保持原样。

| 工作包及义务 | 需要区分的事实 |
| --- | --- |
| Y01：`Y01-PIN`／`Y01-API`／`Y01-TEST`／`Y01-LIC` | 双树、gitlink 与清单配对；公开声明含 C ABI；来源与断言双向可追溯；移植、替代、许可和不分发理由逐项记录。 |
| Y02：`Y02-ENGINE`／`Y02-DOM`／`Y02-CODEC` | `parse`、`parseFrom`、`render`、`renderTo` 与 typed codec 共用文法，无旧 parser 兜底；DOM 只显式复制；精确错误、重复键、深度与回放预算分别跟踪。 |
| Y03：`SER-VALUE-VARIANTS`、`Y03-NUM`／`Y03-CONVERT` | `Integer`/`Number` 两种表示；合法数字无损接纳，窄化显式拒绝，非法数字定位。取代历史 `JSON-INTEGER-OVERFLOW`、`JSON-NONINTEGER-REJECTION`。两种字节限额和转换所需位数分别断言；对极长指数不隐式求幂。 |
| Y03：`Y03-MAP`／`Y03-FORMATS`／`Y03-RECEIPT` | `peekKind` 不消费，直接填 `Value`，无双树。配置、TOML、CSV 各保留格式边界；纯库与 Linux 收据读取分别和原批次小数中位数对账，有重算哈希的数值反例。 |
| Y04：`Y04-IN`／`Y04-OUT`／`Y04-PROGRESS`／`Y04-LIMIT` | 单字节分片、UTF-8、数字、输入预算的 EOF 或多一字节、短写、零进度、原错误身份、循环零输出和深树；`TERM-JSON` 独立断言拒绝零启动与真实解码参数。 |
| Y05：`Y05-CODEC`／`Y05-LITERAL`／`Y05-PROTOCOL`／`Y05-DERIVING` | 无宏、选宏、已编译 V1 和错版四类独立消费；字段策略、数字精度和负诊断；生成字段映射不依赖 JSON DOM。 |
| Y06：`Y06-SCHEMA`／`Y06-PATH`／`Y06-POINTER`／`Y06-PATCH`／`Y06-MERGE` | 各算法公共 view、向量与工作预算；数字按数学等价或顺序判定，运算预算超限不转成 false；Patch 失败不污染原值。 |
| Y07：`Y07-OPT`／`Y07-SIMD`／`Y07-CUSTOM`／`Y07-YYJSON`／`Y07-FORMAT` | 显式安装和缺项拒绝；实际 scalar/SIMD 路径、边界、资源关闭、精确原数值、共链接隔离；国际化格式注册不改变 JSON 文法。 |
| Y08：`Y08-API`／`Y08-REGRESSION`／`Y08-PERF`／`Y08-FUZZ`／`Y08-MEMORY`／`Y08-CONSUMER` | 指定 Daily 及同一源码的发布三门，独立消费制品、性能和分配对照、确定性与随机语料、C sanitizers 分开记录。 |

## P2-05 工具链应用义务

依据：[独立应用出口](../engineering/IMPLEMENTATION_PLAN.md#p2-05-与-p3-03独立应用出口)。在同一正常静态应用上取得下列证据；`tests/consumer/interop/process_tool_interop.py` 从应用外观测。此表登记验收条件，不以用例存在表示通过。

| ID | 必须可区分的应用事实 |
| --- | --- |
| `TERM-FILE` | 真实文件恰好到字节上限时成功，多一字节记录实际探测量并退出 2；打开失败、参数拒绝分别识别，不启动任一阶段。 |
| `TERM-JSON` | 文件未超限时分别检验非法 JSON、结构深度上限和错误的顶层类型；源文本含转义时子进程收到解码后的准确字节。输入拒绝均为 2，且无子进程启动。 |
| `TERM-ARGV` | 两段使用绝对路径；第一段独立记录字面 `-F`、`--` 和完整筛选值，空格与 shell 元字符不改变参数边界。 |
| `TERM-CAPTURE` | stdout 和合并的 stderr 分别检查保留前缀、实际观察字节数、溢出及终态。超过限额继续排空，阶段向量独立于输出限额。 |
| `TERM-STATUS` | 操作系统收取真实退出码；普通成功 0，只有溢出 5，非零退出或信号 4，运行期 I/O／启动／回收错误 3。相同时出现的各故障与已取得的真实阶段结果均保留，优先级 `3 > 4 > 5`。 |
| `TERM-OBSERVE` | 同一捕获的两位观察者均登记后仅取消一位；它收到 `Cancelled(0)` 时真实子进程仍活，另一位取得放行后产生的字节和退出向量。 |
| `TERM-REAP` | 区分捕获结果发布、每个成功启动 PID 的实际 `waitpid` 消费、引擎停机与应用退出；不以 PID 消失、日志 `reaped` 或启动失败本身代替回收。 |
| `TERM-PACK` | 外部包用正常归档显式选用 file／stream／process；核对这三者的链接、网络／TLS／测试钩子缺席，并将应用 ELF、锁、输入和实跑日志绑定到同一发布凭据。 |

`E-P2-089`：`examples/process_tool/src/{input,cli,pipeline}.cj` 负责读取、解析、启动、观察和退出。`tests/consumer/interop/process_tool_interop.py` 及两个独立 C 夹具按每次启动、字节、原始写入与 `waitpid` 返回值核验上述分支。`scripts/validate_packaging.sh` 检查本应用 ELF 的 `ol_file_open`、`ol_stream_from_fd`、`ol_proc_new` 及未选配符号；`process-tool-interop.log` 和摘要绑定的 ELF／锁为证据入口。

`TERM-STATUS` 的回收失败另见 `E-P2-090`：同一生产 ELF 在两段 exit 均已封存后遭遇原始 `waitpid` 的内核 `ECHILD`，仍交付已取得的阶段向量，但停机失败、OS 退出码为 3。这条隔离负例不借用 `PROC-REAP-FAULT` 的库层结果。

## P3-03 配置与网络应用义务

[设计出口](../engineering/IMPLEMENTATION_PLAN.md#p2-05-与-p3-03独立应用出口)限于两段显式 TOML、数值 IP 和明文 HTTP/1.1；两组配置均不取机器环境。

| ID | 必须可区分的应用事实 |
| --- | --- |
| `APP-SOURCES` | 交换同两份来源时，分别核对 origin 和 target 的获胜来源。两个独立 listener 均已就绪；胜者只接纳一次，另一方零接纳；请求行与 `Host` 按实际接收字节核对。 |
| `APP-PREFLIGHT` | 非法配置与未选配的合法 `https` 分别拒绝，诊断能区分；两者均零拨号尝试、零实际接纳。配置诊断不泄露无关键值或请求密钥。 |
| `APP-BODY` | 固定长度和分块响应分别测试 65536 与 65537 个解码字节。成功输出逐字节相符；超限不输出第 65537 字节，不能把 chunk framing 当作正文。 |
| `APP-TRUNCATED` | 对端声明更长正文、发送已知非空前缀后 FIN；应用保留该前缀和累计 `bodyBytesRead`，最后的非空读为 `UnexpectedEof(0)`。不把前一次成功量抄进本次错误。 |
| `APP-CLOSE` | 分别观察响应归还、客户端及网络宿主关闭、对端真实连接结束和操作系统收取应用退出状态；清理不覆盖原协议失败。 |
| `APP-PACK` | `examples/config_http` 通过公共 `oros.toml`、`oros.config`、`oros.http` 和数值 TCP／stream 接入。其显式 Linux 根模块也带文件符号；不依赖 TLS、系统解析或进程装配，不能据共享网络对象声称此应用取得 UDP 资格。 |

实现与断言：`settingsFrom` 选出两个键各自的来源并在拨号前校验；`CountingDialer.connect` 对实际委托计数。`streamBody` 以 4096 字节缓冲读解码正文，到限后再读一个字节；`withCleanup` 分别记录响应、客户端和两个引擎的归还结果。`tests/consumer/interop/config_http_interop.py` 对照两处真实 accept、请求行和 Host，按字节比较 stdout；`tests/consumer/native/config_http_connect.c` 透传真实 connect，阻止 OS 提前退出代替应用释放。终版定向 11 个 OS 状态见 `config-http-interop.log`：合法完整分块的超限和大块尚在发送的超限分开验证，后者能击穿旧版仅因块头超过 1 GiB 就报错的行为。

## P2-04 进程管线义务

适用目标：Linux x86_64 POSIX、指定 Daily、显式静态 `oros.process` 后端。设计路径见 [P2-04](../engineering/IMPLEMENTATION_PLAN.md#p2-04linux-进程管线设计)，规范见 [Native I/O §8–10](../oros/native-io.md#8-各资源映射) 和[包边界](../oros/packages.md#1-生产包职责与阶段)。以下列验收断言，实测证据另记。并发用门闩、独立真实 fd／PID 记录或 `ManualClock` 固定因果，不靠 sleep。

| ID | 契约义务 | 判别断言 |
| --- | --- | --- |
| `PROC-ARGS` | 文字参数快照，绝对路径；完整验证 C 字符串边界、空缺省环境，不搜 `PATH` 或调用 shell | 子进程长度帧核对 `argv[0]`、空参数、UTF-8 和元字符、显式空变量与缺项、默认空环境。分别在 `ProcessCommand` 构造后改源参数数组、管线快照后且启动前替换原阶段数组，两者都不改变子输入。空阶段、相对路径、空 `argv[0]`、空环境名、环境名含 `=` 均拒绝；NUL 分别放入路径、`argv[0]`、夹具中每个后续参数位置、环境名和环境值。每个负例均拒绝且零 `pipe2`、零 spawn。缺失路径报所属阶段和 `ENOENT`；实际程序退出 127 仍得 `Exited(127)`。 |
| `PROC-ADMIT` | 子进程、会话、启动记录及字节、退出／回收记录的整体接纳；启动不等前段完成 | 分别钉住所占预算再申请，断言 `Busy(0)`、零 `pipe2`／spawn、未残留扣账；单次启动包太大为 `LimitExceeded(0)`。管线第一段确实写满数据 pipe、尚未退出时仍启动下一段并完整接收；失败尝试不消耗其他管线名额。 |
| `PROC-ADMIT-IO` | 私有宿主给已接纳的每次会话三个普通方向；终结不抢普通 credit | `N=1`：绑定槽、普通 credit、native 字节各独立减到比 `3`／`3`／`3 × B` 少一，或令 `chunkBytes` 超最小方向 payload 一字节，构造必须拒绝且零 spawn；在精确容量下以真实门闩固定 stdin 大于 pipe 容量且两路输出都产生背压，最终核对数据，不能出现额度 `Busy`。固定同方向首个请求未退役，手工视图的第二请求拒绝、捕获不会再发第二请求。`N=2`：其余预算充足，两个手工会话各占满三个方向仍并进，第三会话因会话额度零 spawn。普通额度满时控制释放仍入场。 |
| `PROC-ATTACH` | fd 只在单端成功时转移，子端阻塞；回滚不交部分视图 | 用原本打开且无 CLOEXEC 的额外 fd 与关闭的父侧标准端验证子侧只继承新 0／1／2、子端阻塞、父端非阻塞；成功管线无多余父写端延迟 EOF。分别注入视图构造失败、附接后未提交失败、成功转移一端后另一端失败，以及下游 spawn 失败。未提交 fd 由装配者持有且 flags 恢复，已提交 fd 由 provider 退役；原错误不被覆盖、无部分句柄。立即重用数值 fd 验证不会误关，同一已启动 PID 最终只回收一次。 |
| `PROC-ATTACH-STOP` | 停接纳与最终提交同门；只处理已 claim 的 spawn | 两轮分别停在最终提交前和提交后、调用返回前：停机先胜得 `Closed(0)` 且无句柄、预启动任务不进 I/O；提交先胜给完整句柄（随后可被关闭）。另固定 claim 后、PID 未登记前让停机先胜，成功 spawn 的 PID 仍收拢且未 claim 的下一段零 spawn。先锁存启动或接管原错的变体不得改报 `Closed`。回滚返回前断言局部 fd 已退役、预启动任务已退出、结果槽撤销、活跃字节与会话控制引用已归还；受管子进程仍可运行，最终另证回收。 |
| `PROC-EXIT` · NE11 | exit、两路真实 EOF、本地释放和实际回收是不同事件 | 后代分别持有 stdout 或 stderr 时，可先观察原子进程 exit，该读仍待决；反向固定两路真实 EOF，而子进程由独立门闩证明仍活。分别记录 EOF、端点释放、exit、reap。`Exited` 和 `Signalled` 都按各段输入顺序，互不覆盖。 |
| `PROC-STOP` · NE11、NE13 | 每次观察有独立停止，丢弃句柄不转移所有权 | exit、reap、capture 各以同一结果上的两个等待者作独立取消和 `ManualClock` 到期轮次。停止者返回 `Cancelled(0)` 或 `TimedOut(0)`，另一位获真实结果；取消、到期和丢弃观察时不出现关流、终止信号、回收者迁移，子进程仍写后发 marker。跨时钟域的 deadline 在改变状态前拒绝；迟到停止不改已发布结果。 |
| `PROC-REAP` · NE13、NE14 | 逐 PID 独占观察和消费；纯观察不回收；PID 名额及记录分别归还 | 在 A 的 `waitid` 与 `waitpid` 之间停住，A 的 exit 已可见、`isReaped=false`、两次 `shutdown` 未返回。B 的 exit／reap 在此窗仍可前进；引擎外子进程仍由其所有者回收。另钉住实际 `waitpid` 后而退出／回收记录未 ack，只有 PID 名额可先归还，旧记录不能复用或覆盖；保留真实 join／ack 顺序，检查每受管 PID 恰一次成功消费。 |
| `PROC-REAP-FAULT` · NE13、NE14 | 不支持自动回收；所有权故障不伪造 exit 或 reap | 在隔离进程分别设置 `SIG_IGN`、`SA_NOCLDWAIT`，均拒绝且零 spawn。再分别在可靠 exit 前与封存后制造 `ECHILD`，断言前者 `waitExit` 交付原错、后者仍返回原 exit；两轮 `waitReaped` 均失败、`isReaped=false`、无重试或名额复用。另挡住健康 PID 的 `waitpid`：故障已记录仍不能返回 `shutdown`；该 PID 实际回收且本地屏障完成后，重复停机才交付同一故障。 |
| `PROC-CAPTURE` | 三路和每段结果独立；前缀限额不截断数据排空 | 测精确上限、超一字节、零／空、零／非空；计数在表示边界饱和而仍排空，实际 I/O 部分量不变。三段管线的中间段实际填满 stderr 后退出非零，前后段也写 stderr marker，末段退出 0；核对合并管道的精确字节（用门闩固定写序）、末段 stdout 以及按阶段的退出向量。三端本地退役并取到各段 exit 后即使 reap 被门控也能取捕获结果。 |
| `PROC-CAPTURE-FAULT` | 一端失败不吞其他路终态、原错误或真实退出 | 两轮分别注入带实量的终态读错、stdin 部分写后 `EPIPE`。核对同次 I/O 前缀只累计一次、失败端真实释放且不是 EOF、原错误与释放错误可区分、另一路继续完整排空。让另一输出超限及某段非零退出／信号，断言同一捕获结果同时保留各项，而不是只抛一次总异常。 |
| `PROC-CAPTURE-BUDGET` | 单次输出、stdin 快照和活跃捕获字节分别计费，随真实寿命归还 | 活跃额度低于 `2 × chunkBytes` 拒绝构造；`stdoutBytes + stderrBytes == limits.totalBytes` 且 stdin 非空须成功；`limits.totalBytes` 更大也只按各路容量预留。三个预算分别超一字节，单调用确定超限得 `LimitExceeded(0)`；同一请求可单独接纳，但第一捕获暂占额度、仍有会话与 PID 名额时，第二调用得 `Busy(0)`；拒绝均零 spawn。总额度恰好容纳两笔时，两已接纳捕获同时收满前缀，不能中途追加扣账或因额度失败。最后一笔借用未退役时仍占额度；退役后保留已发布结果也能接纳下一次。部分分配失败保留原错、无残留额度；快照后改输入不改变 stdin。 |
| `PROC-SHUTDOWN` · NE11、NE13、NE14 | 撤销本地流不依赖后代 EOF；显式停机与通知硬故障共用屏障 | 手工子进程只在 stdin EOF 后退出，证实父写端释放先于 exit／reap。捕获时后代持续持写端，直接子进程已实际回收且未放行后代，仍能发布无伪造 EOF 的结果；分别钉住其捕获任务尚未退出、任务已退役但引擎最后控制引用未归还，两个停机调用均仍等待。放行后验证任务退出、结果移交、字节及引用归还都早于返回，已发布结果仍可读。另在同一私有宿主的另一会话注入真实通知硬故障，让采用默认且不屏蔽 `SIGPIPE` 的子进程在父读端释放后写；核对真实 `Signalled(SIGPIPE)`、准确前缀、无主动发信号。保持其 `waitid` 已出而 `waitpid` 未执行（见 `PROC-REAP`），断言 `isReaped=false` 且两次停机不交付故障；放行后核对健康 PID 恰一次实际回收、`isReaped=true` 及两侧退出确认，再返回同一原故障。外部流宿主与另一进程引擎仍能工作。 |
| `PROC-PACK` | 纯 `oros.process` 不拉原生归档；Linux 装配显式且不依赖 `oros.net` | 无归档独立项目实际构造和校验 `ProcessCommand` 并核对链接；正常静态选配运行多段管线及两路输出；选配漏 archive 以 process 原生符号的预期链接诊断失败。确认选配依赖闭包不含 `oros.net`；审核生产 archive 成员、最终 ELF 符号／依赖及公开 Cangjie 制品，均无测试探针。 |

**修前基线。** `E-P2-060／061` 定位单端接管与 fd 复用边界；其中早期诊断仍让停止先胜的手工／捕获获得句柄，首 PID 待登记时停接纳也未阻止下一段启动。局部 `openPipeline` 返回不等于最终提交。

定向修后证据（非整包签收）：`E-P2-062` 关闭旧派送超时；`E-P2-063` 为生产静态双段冒烟；`E-P2-064` 覆盖六方向同时占满、满载控制释放、部分 stdin 后 `EPIPE` 和三段 stderr 实际背压；`E-P2-065` 为独立子进程参数与环境长度帧，以及逐入口零 `pipe2`／spawn。各组对应独立冻结清单，不把它们合并为同源码 Daily。

`E-P2-066` 独立验证捕获计数饱和与单次失败进度。`E-P2-067` 在 `LinuxProcessEngine.commitSession` 两侧设门闩，以 `tests/consumer/src/process_commit.cj` 实测五个胜序（含早于停止的原错），原子进程由独立文件锁保持存活，区分退还本地控制与确认回收。该组关闭托管最终提交缺口，不是 `PROC-ATTACH-STOP` 的 native 首 PID 交接证据。

`E-P2-068` 把 native 首 PID 交接与托管最终提交纳入同一矩阵行；`069`、`070` 区分真实 `SIGPIPE`、通知原错及两位停机者的回收屏障。`E-P2-071` 覆盖 `N=1` 三根真实满管、精确输入输出及回滚后立即复用三端 fd；未将定向运行算作完整 Daily。

`E-P2-072`：`src/platforms/linux/native/ol_process.c` 的 PID 名额和记录预留分别归还；`tests/consumer/native/process_probe.c` 的 `record_credit` 固定 PID 空闲但队列仍占满的窗口。`PROC-ADMIT` 与 `PROC-REAP` 都要求实际的拒绝／消费／重新接纳事件。`PROC-PACK` 用独立的 `scripts/validate_packaging.sh`，正向 `process_policy`／`process`、缺归档、缺 `ol_process.o` 和不可见的资格函数四路分别判读；Daily 矩阵本身不授予制品资格。

`E-P2-073`：`src/core/src/process/capture.cj` 的 `feedInputInto`、`laneEndAfter`、`mergedRelease` 及其包内定向用例分别保留拒绝身份、EOF／停止先后和真实释放原因；`process-capture-progress`、`process-capture-fault` 另校验真实管线的前缀、独立释放和子进程状态。两类证据同时进入 `PROC-CAPTURE-FAULT`。

`E-P2-074`：`PreparedProcessCapture.awaitStreams` 在取得结算权前验证已经激活。`process-commit-stop` 以同一预启动载体先拒绝、后真实传输与回收，防止一次过早等待使后续收拢失效。

`E-P2-075`：`LinuxProcessEngine.stopDrivers` 在 native 关闭派送且 dispatcher 已退出后、销毁句柄前消费最后一个进程桥错误。`process-fault-sigpipe` 的 `processFinalWakeFailure` 独立观察真实对端关闭与原生 `EPIPE`，不以 stream 故障或测试注入的错误码代证。

`E-P2-077/078`：`process-observers` 以手动时钟先观测三位等待者实际登记；`process-wait` 在退出封存前后分别消费真实 PID。`LinuxProcessEngine.retire` 在等待任一捕获任务前先通知全部已释放会话，`process-inherited-shutdown` 用仍持锁的第一位原进程检验后一位捕获的独立发布；`Operation.await` 与 `stream-half-compete` 检验同一已完成操作的错误对象只物化一次。

`E-P2-079/080`：`process-exit-windows` 在每个输出已读出 `H` 后分别用真实 fd 的 `EAGAIN` 或 EOF 判定次序；不以退出或 `isClosed` 推断 EOF。`process-retirement` 验证 `ol_proc_new` 的部分回滚、`ol_proc_claim_stage` 的同锁仲裁、`ol_proc_plan_free` 对 manager 的最后一次唤醒和 `pthread_sigmask` 原始返回值。`process-inheritance` 在 exec 后读取实际信号处置和掩码，生产归档独立再跑两种 fd 布局。

### 当前源码与验证入口

以下是当前源码和定向断言的索引；引用的 E 组记录历史结果，不能据此签收当前候选。托管引擎在 [`oros_linux`](../../src/platforms/linux/src/process.cj)，由消费方的 `orosProcess=enabled` 编译条件显式选择；原生 `ol_proc_*` 在 [`src/platforms/linux/native/ol_process.c`](../../src/platforms/linux/native/ol_process.c)。运行行名即 `scenarios.tsv` 和同名日志的检索键。

| 义务 | 负责实现 | 能区分的观察与入口 |
| --- | --- | --- |
| `PROC-ARGS` | `ProcessCommand` 构造、`validateStages`／`ProcessLaunchVectors`、`ol_proc_stage_set` | `process-argument-boundaries` 对每个非法位置分别检查拒绝、零 `pipe2` 和零 spawn；独立 child 返回长度帧。见 `E-P2-065`。 |
| `PROC-ADMIT`／`PROC-ADMIT-IO` | `admit`、`findPipelineSlot`、`ol_proc_plan_new`、`ol_proc_release_records_locked`；构造时按三个方向配置私有 `ProviderEngine` | `process-native` 分别占住启动字节、PID 名额、事件记录；链接器拦截实际 `free`，区分清指针和释放三个原始分配，在首 PID 存活时复用未启动尾段槽。`process-single-session` 同一三端背压，`process-six-lanes` 两真实会话六方向满额且控制可入场。`E-P2-064`、`071`、`072`、`082`。 |
| `PROC-ATTACH`／`PROC-ATTACH-STOP` | `openPipeline`／`adoptTracked`、`commitSession`／`finishSetup`；`ol_proc_stage_actions`、`ol_proc_claim_stage`、`ol_proc_take_fd` | `process-inheritance` 查子 fd 与 flags；`process-attach-rollback` 和 `process-commit-stop` 查原错、fd 号重用、接纳双方胜序；`process-native` 查首子已启动而下段零启动。`E-P2-060`、`067`、`068`、`071`、`074`。 |
| `PROC-EXIT`／`PROC-STOP` | [`LinuxProcessChild`、`ProcessObservation.awaitObserver`](../../src/platforms/linux/src/process_observation.cj)；`deliver` 分开发布 exit 和 reap | `process-exit-windows` 独立扣住 stdout、stderr，覆盖先 exit 和先 EOF；`process-observers` 对三个等待入口分别拒绝外域、取消一位、使一位到期、向最后一位交付原结果。`E-P2-077`、`079`。 |
| `PROC-REAP`／`PROC-REAP-FAULT` | `ol_proc_wait_policy_ok`、`ol_proc_wait_child`、`ol_proc_slot_finish` 与 `ol_proc_take`；`LinuxProcessChild.loseWait` 和 `ProcessWaitCause` | `process-wait`／`process-observers` 区分 exit 封存前后真实 `ECHILD` 与原 PID 已回收；`process-wait-fence` 扣住另一健康 PID 的 `waitpid`，归还前两位停机者都不返回，归还后取同一原错。`E-P2-078`、`081`。 |
| `PROC-CAPTURE`／`PROC-CAPTURE-FAULT` | [`pumpInput`／`pumpOutput`、`PreparedProcessCapture.awaitStreams`](../../src/core/src/process/capture.cj) 与 `completeCapture` | `process-capture-progress`、`process-capture-fault`、`process-literal` 加包内数值边界用例，分别核对三段 stderr、原部分错误、独立释放、前缀与真实退出。捕获先于实际 reap 另验。`E-P2-064`、`066`、`073`。 |
| `PROC-CAPTURE-BUDGET` | `ProcessCaptureLimits`、`capturePipeline` 预留、`admit`、`releaseSession` | `process-capture-budget` 与 `process-close-ownership` 核对实际容量、活动会话阻塞、新旧结果独立、分配失败后同额度可复用。`E-P2-069`、`071`、`073`。 |
| `PROC-SHUTDOWN` | `fence`、`retire`、`stopDrivers`；`ol_proc_end_dispatch`、`ol_proc_take_fault` 和 native join | `process-inherited-shutdown` 分开结果、任务退出、控制引用；`process-stream-fault`／`process-fault-sigpipe` 分开两条桥的原 errno、健康子回收与外部宿主隔离。`E-P2-069`、`070`、`075`。 |
| `PROC-PACK` | [`src/platforms/linux/build_native.sh`](../../src/platforms/linux/build_native.sh) 分归档成员；[`scripts/validate_packaging.sh`](../../scripts/validate_packaging.sh) 检查最终链接与编译诊断 | **历史通过（`E-P2-087`）**：纯策略、显式静态选配、缺 archive／成员、未选配隔离分别验证。正常 `.cjo` 不可构造探针或调用资格工厂；正常 archive 与 file／process ELF 无测试控制定义或引用。 |

## P2-01-collection：LinkedHashMap 义务

适用目标：Linux x86_64 GNU、Daily `1.3.0-alpha.20261221001010`，纯 `oros` 静态及纯库 `combined` 构建。设计来源：[D-060](../../DECISIONS.md#d-060c2-插入保序映射-linkedhashmap)、[Collection §5](../oros/collection.md#5-c2保序映射和集合) 与 [API 手册](../oros/api.md#插入保序映射d-060)。**已由未参与实现的独立代码审查与验收复审签收 `12/12 pass`（[acceptance.tsv](../../evidence/p2/p2-01-collection/acceptance.tsv)、[selected.sha256](../../evidence/p2/p2-01-collection/selected.sha256)、[receipts.sha256](../../evidence/p2/p2-01-collection/receipts.sha256)）；限本节目标、纯库静态及重定位 `combined`（排除 `src/core/src/testing/*`）与 Daily `collection-values` 消费，不扩展至 `LinkedHashSet`/`Vector` 或旧版基线，独立服务器正式性能对比仍为 `not-run`。**

| 义务 ID | 契约义务 | 负责实现 | 判别断言与实测证据 | 状态 |
| --- | --- | --- | --- | --- |
| `COLL-LHM-CAPACITY` | 显式 `maxSize >= 0`（负数拒绝）、不按上限预分配、逻辑 `0 <= size <= maxSize` 与顺序槽 `size <= order.size <= maxSize`（不约束 `HashMap` 桶容量）、满表拒新键但允许覆盖 | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`init`、`put`、`nextOrderCapacity` | `capacityBoundsAndGrowthArithmetic` 验证 `-1`/`Int64.Min` 抛 `IllegalArgumentException`、`maxSize=0`/`Int64.Max`、`nextOrderCapacity` 边界无溢出；`examples/collection` 与 `collection-values` 验证满表拒新键但允许覆盖。`core-tests.log:43028-43029`、`static-main.log`、`collection-values.log` | pass |
| `COLL-LHM-ORDER` | 首次插入保序、覆盖不移位且保留最初键对象身份、删除后重插采用新键并排尾、位置读精确 | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`put`、`remove`、`keyAt`、`valueAt`、`insertNew` | `insertionOrderIdentityAndPositionalBounds` 用 `KeyBox(id, tag)` 核对覆盖保原 `tag` 与下标、中间删除压缩、重插换新 `tag` 居末及 `keyAt`/`valueAt` 越界异常；`flakyKeyDuplicateAddIfAbsentPreservesIndexAndOrder` 核对 `addIfAbsent` 命中重复键时不覆盖 `index`/`order`；`examples/collection` 外部复核。`core-tests.log:43030-43031,43052-43053`、`static-main.log`、`collection-values.log` | pass |
| `COLL-LHM-OPTION` | 区分已存 `None` 值与键缺失 | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`get`、`put`、`remove`、`valueAt`、`toArray`、`iterator` | `optionValuesRemainDistinctFromAbsentKeys` 验证 `put("k", None)` 后 `contains`/`get`（`Some(None)`）/`valueAt`/`toArray`/`iterator`/`remove` 与缺失键分离；`examples/collection` 与 `collection-values` 复核。`core-tests.log:43032-43033`、`static-main.log`、`collection-values.log` | pass |
| `COLL-LHM-LOOKUP` | 碰撞键独立定位、只读操作不重排且不失效、空表只读不调键回调 | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`contains`、`get`、`keyAt`、`valueAt`、`keys`、`toArray` | `hashCollisionsReadsAndEmptyNoCallback` 验证同散列不同键读写更新单删不遮蔽、只读不失效与空表读/删零键回调。`core-tests.log:43034-43035` | pass |
| `COLL-LHM-REMOVE` | 单次索引删除、左移后缀更新 `index` 且不重算后缀键散列／比较、缺失键无副作用 | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`remove` | `removeDoesNotRehashOrCompareSuffixKeys` 插入 4 项删首项，断言后缀 3 键 `hashCode`/`==` 零调用增量及缺失键删不失效旧迭代器。`core-tests.log:43036-43037` | pass |
| `COLL-LHM-CLEAR` | 先查重入；非空 `clear()` 先构造 `HashMap(0)` 原子替换索引再清零 `order` 并保留 `order` 容量（整体 `O(n)`，OOM 失败保持原表完整可用），空表 `clear()` 不失效 | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`clear` | `clearRetainsOrderCapacityAndEmptyClearPreservesTokens` 验证非空 `clear` 保留 `orderCapacityForTest` 且不缩容、空 `clear` 保 `it1=None` 且保留未尽 `it2` 后续修改 `CME`。`core-tests.log:43038-43039` | pass |
| `COLL-LHM-ITER` | 共享 `ModToken`：成功写／替换（含同值）／实删／非空清空使未结束迭代器抛 `CME`（再次调用仍抛），已结束保持 `None` | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`ModToken`、`LinkedHashMapIterator` | `sharedModTokenAllBoundaryCases` 覆盖消费中写/同值覆写/实删/非空清、空表未 `next` 即写、末项未 `None` 前修改、共享令牌 `it1` 尽而 `it2` `CME` 与无变化不失效。`core-tests.log:43040-43041` | pass |
| `COLL-LHM-SNAPSHOT` | `keys()` 与 `toArray()` 按插入序返回独立数组快照 | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`keys`、`toArray` | `snapshotsAreIndependentAndMatchLinearModel` 验证返回数组隔离与 5,000 步（5 个上限 × 1,000 步，高限键域覆盖扩容与满表）固定种子随机混合序列逐操作对齐线性模型。`core-tests.log:43042-43043`、`static-main.log`、`collection-values.log` | pass |
| `COLL-LHM-REENTRY` | 单一 `accessState` 重入守卫、检查优先级、查找允许嵌套只读、异常/错误后恢复与延迟发布不改 `order` | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`accessState`、`try/finally`、`put`、`remove`、`clear`、`stepIterator`、`insertNew` | `reentryPriorityLookupNestingAndErrorRecovery` 覆盖修改窗口（含 `put` 与 `remove`）拒全部读写/`clear`/有效及本表失效 `it.next()`、`count==0` 早退优先级、查找嵌套只读、`Exception`/`Error` 恢复与失败边界不改 `orderCapacityForTest`；`flakyKeyDuplicateAddIfAbsentPreservesIndexAndOrder` 验证 `addIfAbsent` 命中重复键保原子性。`core-tests.log:43044-43045,43052-43053`、`static-main.log` | pass |
| `COLL-LHM-OOM` | 延迟发布 `preparedOrder`、`HashMap.addIfAbsent` 或非空 `clear()` 构造 `HashMap(0)` 遭遇真实 `OutOfMemoryError` 时保持原表原子一致且恢复可用 | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`insertNew`、`put`、`clear`、`try/finally` | `examples/collection` 在 `ulimit -v 1048576`、`cjHeapSize=8MB` 对照 `128MB` 触发 `LinkedHashMap::insertNew`（`order` 数组与 `HashMap::addIfAbsent/resize`）与 `clear` 真实 `OutOfMemoryError`，断言原映射、旧迭代器与释放后恢复无洞写入/覆写/删除/清空。`oom-capped-{order,index,clear}.log`、`oom-control-{order,index,clear}.log` | pass |
| `COLL-LHM-RELEASE` | 删除、替换值、等键覆写丢弃传入键、清空、删后扩容与已失效/已结束迭代器均解除过期强引用 | [`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj)：`remove`、`clear`、`put`、`ModToken`、`LinkedHashMapIterator` | `weakRefReleasesRemovedAndReplacedEntries`、`weakRefReleasesClearedAndGrownEntriesAndIterators`、`weakRefReleasesAbandonedMapBehindLiveIterators` 核对键值/覆盖新传入键/删后扩容及遗弃表回收。`core-tests.log:43046-43051` | pass |
| `COLL-LHM-PACK` | 无反向依赖、`oros.collection` 可静态独立消费并进入纯库 `combined`，不暴露禁用边界 | [`src/core/cjpm.toml`](../../src/core/cjpm.toml)、[`src/core/src/collection/`](../../src/core/src/collection/linked_hash_map.cj) | `tests/consumer/negative/collection_{surface,unselected}.cj` 分别在静态与 `combined` 拒绝 `Map`/容器 `==`/`!=`/`hashCode`/`orderCapacityForTest`/`accessStateForTest`/`stepIterator`/`LinkedHashSet`/`Vector`/`nextOrderCapacity`；静态与 `liboros.so` 重定位两目录消费、Daily `collection-values` 隔离 overlay 全通过，`readelf`/`nm` 无原生及测试符号。`static-main.log`、`static.dynamic`、`static.symbols`、`static-collection_{surface,unselected}.log`、`combined-provider.dynamic`、`combined-provider.symbols`、`combined-app.log`、`combined-app.dynamic`、`combined-collection_{surface,unselected}.log`、`reloc-bin-main.log`、`reloc-rebuilt-main.log`、`collection-values.log` | pass |

## P2-01-collection-c1-c5：D-061 立项义务（待设计与实现）

依据：[D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5)、[D-062](../../DECISIONS.md#d-062接受最新-130-cjnative-daily-sdk)、[D-063](../../DECISIONS.md#d-063collection-专项受控-frozen-与具体类型增量追平标准库)、[冻结设计](../oros/collection-c1-c5-design.md)、[Collection 设计](../oros/collection.md) 与 [立项切片](../engineering/IMPLEMENTATION_PLAN.md#p2-01-collection-c1-c5d-061-立项切片)。以下 103 项原子义务于 2026-12-24（Daily `1.3.0-alpha.15 (cjnative)`、Linux x86_64 GNU、纯库静态及重定位 `combined` 消费）完成独立代码审查、C5 验收复审及独立 NUMA 服务器 `pyperf --rigorous` 采样；因 2026-12-25/26 依 `D-063` 变更了 `BitSet`、`BoundedDeque<T>` 与 `oros.algorithm` 绑定源码（原 2026-12-24 证据快照未就地修改）并新增 7 个零 `@Frozen` 具体 `Int64*` 容器，经 `CodeRevD063R2`（`PASS`）与 `AcceptRevD063R2`（`ACCEPTED_WITH_NOTES`）独立复审，当前状态为 **103/103 `pass`、`0 partial`、`0 stale`**（`COLL-BIT-*`/`COLL-DEQ-*`/`COLL-ALG-*` 已由 [D-063 快照](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)复采晋升为 `pass`；`COLL-C5-PERF` 已于 2026-12-26 完成 `D-063` Round 3 严格同版本 5 对重跑并按 `perf-notes.md` 收口门槛转为 `pass`：6/10 项 + `alg-int` `<=1.000×`，余 5 项底线 `alg-str` `1.012×`、`bi-map` R3 `1.020×`（`+0.306 ms`）、`multi-map` R3 `1.077×`（`+0.969 ms`）、`bit-set` `1.206×`、`vector` R3 `1.339×`（`+5.280 ms`），见 [perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md)）；不得与上方 `D-060` `COLL-LHM-*` 历史 `cd01e83` 快照混淆。

| 义务族（原子 ID 列表） | 目标包／切片 | 契约来源 | 验收证据 | 状态 |
| --- | --- | --- | --- | --- |
| `COLL-VEC-`: `CAPACITY`/`INDEX`/`RESERVE`/`INSERTALL`/`REMOVE`/`REMOVEIF`/`CLEAR`/`ITER`/`REENTRY`/`OOM`/`RELEASE`/`PACK`（12） | `oros.collection` / `P2-01-collection-c1` | [§1](../oros/collection-c1-c5-design.md#1-p2-01-collection-c1oroscollectionvectort) | [acceptance.tsv](../../evidence/p2/p2-01-collection-c1/acceptance.tsv) | pass (12/12) |
| `COLL-LHS-`: `CAPACITY`/`ORDER`/`DEDUP`/`LOOKUP`/`REMOVE`/`CLEAR`/`ITER`/`SNAPSHOT`/`REENTRY`/`OOM`/`RELEASE`/`PACK`（12） | `oros.collection` / `P2-01-collection-c2-set` | [§2](../oros/collection-c1-c5-design.md#2-p2-01-collection-c2-setoroscollectionlinkedhashsett) | [acceptance.tsv](../../evidence/p2/p2-01-collection-c2-set/acceptance.tsv) | pass (12/12) |
| `COLL-BIT-`: `CAPACITY`/`BOUNDS`/`MUTATE`/`MASK`/`SETOPS`/`ALIAS`/`ITER`/`OOM`/`PACK`（9） | `oros.collection` / `P2-01-collection-c3-bitset` | [§3](../oros/collection-c1-c5-design.md#3-p2-01-collection-c3-bitsetoroscollectionbitset) | [d063/acceptance.tsv](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)（保留 2026-12-24 快照） | pass (9/9) |
| `COLL-PQ-`: `CAPACITY`/`ORDER`/`OPTION`/`ATOMIC-PUSH-POP`/`REENTRY`/`CLEAR`/`ITER`/`OOM`/`RELEASE`/`PACK`（10） | `oros.collection` / `P2-01-collection-c3-priority-queue` | [§4](../oros/collection-c1-c5-design.md#4-p2-01-collection-c3-priority-queueoroscollectionpriorityqueuet) | [acceptance.tsv](../../evidence/p2/p2-01-collection-c3-priority-queue/acceptance.tsv) | pass (10/10) |
| `COLL-DEQ-`: `CAPACITY`/`WRAP`/`OPTION`/`CLEAR`/`ITER`/`SNAPSHOT`/`OOM`/`RELEASE`/`PACK`（9） | `oros.collection` / `P2-01-collection-c3-bounded-deque` | [§5](../oros/collection-c1-c5-design.md#5-p2-01-collection-c3-bounded-dequeoroscollectionboundeddequet) | [d063/acceptance.tsv](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)（保留 2026-12-24 快照） | pass (9/9) |
| `COLL-MM-`: `CAPACITY`/`ORDER`/`OPTION`/`LOOKUP`/`REMOVE`/`CLEAR`/`ITER`/`SNAPSHOT`/`REENTRY`/`OOM`/`RELEASE`/`PACK`（12） | `oros.collection` / `P2-01-collection-c4-multimap` | [§6](../oros/collection-c1-c5-design.md#6-p2-01-collection-c4-multimaporoscollectionmultimapk-v) | [acceptance.tsv](../../evidence/p2/p2-01-collection-c4-multimap/acceptance.tsv) | pass (12/12) |
| `COLL-MS-`: `CAPACITY`/`OVERFLOW`/`ADD-REMOVE`/`ZERO-PRUNE`/`LOOKUP`/`CLEAR`/`ITER`/`SNAPSHOT`/`REENTRY`/`OOM`/`RELEASE`/`PACK`（12） | `oros.collection` / `P2-01-collection-c4-multiset` | [§7](../oros/collection-c1-c5-design.md#7-p2-01-collection-c4-multisetoroscollectionmultisett) | [acceptance.tsv](../../evidence/p2/p2-01-collection-c4-multiset/acceptance.tsv) | pass (12/12) |
| `COLL-BM-`: `CAPACITY`/`BIJECTION`/`CONFLICT`/`OPTION`/`LOOKUP`/`REMOVE`/`CLEAR`/`ITER`/`SNAPSHOT`/`REENTRY`/`OOM`/`RELEASE`/`PACK`（13） | `oros.collection` / `P2-01-collection-c4-bimap` | [§8](../oros/collection-c1-c5-design.md#8-p2-01-collection-c4-bimaporoscollectionbimapk-v) | [acceptance.tsv](../../evidence/p2/p2-01-collection-c4-bimap/acceptance.tsv) | pass (13/13) |
| `COLL-ALG-`: `DISTINCT`/`GROUPBY`/`COUNTBY`/`SETOPS`/`EMPTY-ORDER`/`REENTRY-ERROR`/`PACK`（7） | `oros.algorithm` / `P2-01-collection-c4-algorithm` | [§9](../oros/collection-c1-c5-design.md#9-p2-01-collection-c4-algorithmorosalgorithm-增量) | [d063/acceptance.tsv](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)（保留 2026-12-24 快照） | pass (7/7) |
| `COLL-C5-`: `DIFF`/`RELEASE`/`OOM`/`CONSUMER`/`PACK`/`PERF`/`INDEPENDENT`（7） | 各自对应包 / `P2-01-collection-c5` | [§10](../oros/collection-c1-c5-design.md#10-p2-01-collection-c5验证成本对照与独立验收协议) | [acceptance.tsv](../../evidence/p2/p2-01-collection-c5/acceptance.tsv) | pass (7/7; `COLL-C5-PERF` D-063 R3 严格同版本闭合) |

## P2-01-collection-d076：优先队列进程内同频起跑

`COLL-D076-PQ`：按 [D-076](../../DECISIONS.md#d-076优先队列进程内同频起跑) 检查四类 D-075 调用方、
每臂同一二进制的 120 个整进程样本和 84 个进程内样本。保留全部尝试的轮序、频率、占用与校验和，
验收复核须拒绝频率越界、顺序错误、缺批、输入摘要不符或误收拒绝轮。原 D-075 记录不变。

[同版测量及输入摘要](../engineering/PROGRESS.md#oros-进度与恢复点)：显式与自然序各 4 组观测中位数满足双上限，
独立复核 `partial`，未签收。此结论只针对下列冻结候选。
历史 `queue_frequency.py` 复用 D-072 的 cgroup 计账。以下仅适用于原轮脚本，现版改用 [R1 入口](#d076-r1-隔离复测)。
在原轮已绑定 `bin/generic`、`measure.py` 和 `verified.tsv` 的严格测量包下，持有独立服务器 NUMA 锁时使用
`python3 -B queue_frequency.py collect NEW_OUTPUT --strict PROCESS_RUN`，复核使用
`python3 -B queue_frequency.py check NEW_OUTPUT --strict PROCESS_RUN`。脚本旁保留 `d072/paired.py`；
`strict.sha256` 与原始过程收据须先独立核对。`start-v2` 只按起跑频率筛选，退出读数缺失仍拒绝。
同一候选 `COLL-D075-PERF` 的 MultiMap 四组数值达标，采样资格 `partial`。其他旧结论不变。

### D-076 独立验收裁决

受审输入 `a35d93750ad1e5c410a31c91e41931cd6f40fc0d2b6e5b0345a8b354a9ea22f1`，
原收据 `99cedd90146c9e677a1b0b7801ea54bc2870e7b5e00e70b82455fd52aa7ebd68`。
[复核索引](../../evidence/p2/p2-01-collection-d076-review/receipts.sha256)
`521882729f9666560c33720e3488839bb0a11de3916f9bf52712d0dbeaa1a2a7`。
同目录 `sha256sum -c receipts.sha256` 和 `sha256sum -c probe.sha256` 只依赖随仓材料。
四份类型 JSON 保留逐样本秒数、原批次和 `start-v2` 全部尝试；`window_us` 和 `monitor` 的时间
均相对所在负载首个监视点，非相关进程名归为 `other`。已在干净目录复算比值及逐臂重叠表。
`origins.tsv` 是仓外原件的相对路径与摘要，含复核时补记的逐例日志、压力输出、监视记录和拒绝轮，
不是原采集时的封存证明。脱敏投影不能代替主机隔离证据或用于发布签收。

- **输入和数值 `pass`（限定本轮）**：独立计时审阅者逐文件核验 45 项输入、104 项收据和四类调用方。
  从原始 JSON、JSONL、TSV 重算 24 臂，队列 8 组主对照、8 组堆对照和 MultiMap 4 组比值与进度表一致。
  队列进程内 `pass`：53 轮中接收 48 轮，5 轮竞争拒绝，轮序、频率和每臂 84 批完整。
  低退出频率对照放行，起跑越界、频差超限、错误顺序、缺批、错误摘要及误收拒绝轮均拒绝。
- **D076-R1（P1，计时资格 `partial`）**：仓外 `tierShip/<类型>/measure.py:17–43,86–100,146–179`
  以首尾同时存活进程的窗口平均占用判定，短命进程可漏计，半秒监视记录未参加判定。
  [逐臂时间交叉表](../../evidence/p2/p2-01-collection-d076-review/overlap.tsv) 显示
  24 臂 pyperf 首末运行时间之间共 119 条监视读数达到单核 10%，如 `check76/PairValue/newMap76PairValue/load.tsv:88–90`
  连续三条超过 42%。这不能证明中位数失真，也不能据整臂均值确认隔离。MultiMap 进程内 63 批计数正确，
  但沿用相同首尾计账。先补同期完整计账；无法补证时用已退出竞争进程验证拒收，再在独占窗口重采。
- **D076-R2（P2，`COLL-MM-RELEASE`：`fail`）**：独立行为审阅者确认
  `src/core/src/collection/value_groups.cj:44–45,94,144–155` 将未满引用桶的前缀切片交付给调用方。
  `MultiMap<String, Item>(64)` 将同一对象加入一组，`removeAll` 后清空容器并替换所有可见位置；
  隔离创建帧、保留结果数组并观察至少五次 GC。长度 1、7、9 的原对象仍存活，8、16 及 `get` 对照均回收。
  [探针源码](../../evidence/p2/p2-01-collection-d076-review/main.cj) 和[两档结果](../../evidence/p2/p2-01-collection-d076-review/lifetime.tsv)
  均由 `probe.sha256` 绑定的源码与原始输出支持。原 `tierShip/lib` 及从受审源码重新编译的 `-O2` 静态库，
  分别搭配 `-O0`、`-O2` 消费方，结果一致。隐藏尾槽仍持有强引用，不是容器仍持有键组或可写别名。
  部分引用桶应在删除前复制有效前缀，完整桶仍可移交。复测须覆盖返回数组存活及分配失败不提交。
- **实现覆盖 `partial`**：两档各 93 个不同用例均通过，已测范围内未发现队列排序、比较失败回滚、
  借用边界或行复用错误。8 路压力针对有序映射和集合，不覆盖本版队列与多值映射的真实分配失败（`not-run`）。
  完整交付仍缺通用路径差分、回调抛错和原键身份断言，以及 D-068 冻结入口的逐项收益和状态提交保留依据。
  不以本轮记录重签历史 C5、整个 36 组或发布资格。

### D076-R1 隔离复测

`COLL-D076-PQ` 与 `COLL-D075-PERF` 的 MultiMap 窗口按 [完整 worker 隔离复测](../../DECISIONS.md#d076-r1完整-worker-隔离复测)
重新绑定。须用已退出的竞争任务验证拒收，逐段复核计账、拒绝重试、原始 worker 与最终样本的对应关系；
重放须拒绝缺段、摘要或判据不符。不改上方历史判定。

**已修复并重采，实测限定签收，详见[独立复核](#d076-r1-独立复核)。** [43 项输入](../../evidence/p2/p2-01-collection-d076-r1/inputs.sha256)
绑定含 R2 的集合源码、测试、派生工具和采样脚本。四类调用方由原 D-074 输入重新派生，与原 D-075 源码逐字节一致。
[收据](../../evidence/p2/p2-01-collection-d076-r1/receipts.sha256)
`21bde279b1d856270572882d79f5d4cf8992655abe8781310be43ba0c8a7e1e1`。
仓库根核验 `inputs.sha256`，证据目录核验 `receipts.sha256`。
`sources.sha256`、`binaries.sha256` 相对仓外 `build/`；`original.sha256` 相对该轮根目录，
`origins.sha256` 中各类型的输入来自 `host/`、输出来自 `sliding/`。原始 pyperf 元数据仅留仓外。

- [采集与重放](../../tests/supplemental/collection_measure.py) 在每类独立运行包中执行。先核对 `strict.sha256`、
  运行库与 `pyperf 2.10.0` 的 `runtime.sha256`。持有独立服务器 NUMA 锁，在 `systemd-run --user --scope -p Delegate=yes`
  的新作用域内运行 `python3 -B collection_measure.py collect CASE OUTPUT`；`CASE` 为 `multi-map` 或
  `priority-queue`，输出目录须不存在。离线复算按[现版重放要求](#d076-r1-check-修复验证)核验清单，超出主对照上限返回非零。
  队列自动调用 [同频脚本](../../tests/supplemental/queue_frequency.py)，不以 63 批旧口径代替同频结果。
- [工作进程启动器](../../tests/supplemental/collection_worker.py) 在执行前将 Python worker 移入独占子组，
  校准、预热及派生进程全部计入。`pidfd` 通知退出，控制器不扣除。首轮试验对约 20 ms 尾段单独判定，
  连续 6 次拒收而停止，未出成绩。改为重叠滑窗后从新目录重采，未混用试验数据。
  [真实对照](../../evidence/p2/p2-01-collection-d076-r1/control.json) 由
  [测试入口](../../tests/supplemental/test_collection_worker.py) `--host` 产生：已退出竞争进程所在窗口峰值 37.704%，
  空闲对照峰值 3.227%。[11 个反例](../../evidence/p2/p2-01-collection-d076-r1/negative.log) 全部拒绝。
- [逐次记录](../../evidence/p2/p2-01-collection-d076-r1/windows.jsonl) 各行为类型、负载、入口、worker 序号、
  尝试序号、是否接收、采样点、秒数。采样点依次为相对起点的纳秒、根和顶层总 CPU 增量（微秒）、子组 CPU 微秒。
  逐组连续性由原件核验。`control.json` 各项为是否接收、峰值百分比、采样点。
  例：`UInt64` 自然序 worker 17 首次全程 9.649%，窗口 33.627%，拒收。
  [逐臂结果](../../evidence/p2/p2-01-collection-d076-r1/arms.tsv) 含全部主、堆对照。24 臂共 2,880 个有效整进程样本，
  逐 worker 对应最终 JSON 的校准、预热及样本。
- [进程内原始轮次](../../evidence/p2/p2-01-collection-d076-r1/inproc.jsonl) 各行为类型、负载、原轮次和同频轮次。
  MultiMap 41 次尝试接收 36 轮，每臂 63 批。队列 `start-v2` 56 次尝试接收 48 轮，每臂 84 批，
  192 次起跑 3,599,999–3,600,000 kHz，退出频率各臂中位数 3,404,205–3,580,996 kHz，不据此筛选。
  另存原 63 批队列结果。新候选比值见[进度表](../engineering/PROGRESS.md#oros-进度与恢复点)。

#### D076-R1 独立复核

两名未参与实现的审阅者分别检视计账链路、从原始记录独立复算。
[复核收据](../../evidence/p2/p2-01-collection-d076-r1-review/receipts.sha256)
`4c9b9f947e836e14781cc489d59519a83e7af84d319c083ff1d343f4262afcfd`，在所在目录核验。
`audit.sha256` 绑定仓外独立复算脚本与原报告。限定输入为
`98d8558a23bc263b63a778f121f634ddba80e6e2c7c46e543a5519239924e0cb` 和上方收据。
复核结束时工作树的 `bounded_deque.cj` 和 `bounded_deque_test.cj` 已变；集合源码取冻结 `build/pkg/`
对应文件后 43 项均匹配，不外推到变化后的工作树。

- **采样隔离及数值 `pass`**：2,186 项原件摘要均匹配。独立核对退出进程对照、全部 worker、
  校准、预热、逐轮频率及进程内校验和，[数值与投影](../../evidence/p2/p2-01-collection-d076-r1-review/numbers.json)
  一致。130 次 worker 拒绝、5 轮 MultiMap 拒绝和 8 轮同频队列拒绝均未混入中位数。
  12 组主对照和 8 组堆对照满足双上限；整进程校验和来自同命令另跑，非逐次计时输出。
  [8 路离线重放](../../evidence/p2/p2-01-collection-d076-r1-review/status.tsv) 原件均退出 0。
- **D076-R1-CHECK（P2，`partial`）**：[真实副本反例](../../evidence/p2/p2-01-collection-d076-r1-review/missing.log)：
  仅删除 `Int32/sliding-multi-map/oros/1.jsonl` 首行 `cpu` 的倒数第二点。
  `collection_worker.py:50–57` 将 251.888 ms 与 21.056 ms 合并后的 272.944 ms 视为合法尾段。
  `collection_measure.py:115–120` 核验首尾跨度和 worker 输出摘要，未校验计账文件摘要，`check` 仍退出 0。
  [受信清单比对](../../evidence/p2/p2-01-collection-d076-r1-review/binding.log) 能拦截，未发现本批原件缺段。
  正式重放应强制核对受信计账摘要或等效的独立完整性记录，并用此反例及完整原件复核。修复前不得仅凭 `check` 签收。

#### D076-R1-CHECK 修复验证

**定向验证及[独立复核](#d076-r1-check-独立裁决)通过。** [现版工具输入](../../evidence/p2/p2-01-collection-d076-r1-check/inputs.sha256)
从仓库根核验，[修复收据](../../evidence/p2/p2-01-collection-d076-r1-check/receipts.sha256)
`d35269ead79c6629fdfdc04fd8348367540e8660b57526b2e5150d5892c03223` 从所在目录核验。
`runner.sha256` 绑定仓外差分验证脚本。原轮 `partial` 保留，不改采样、尾段容差或历史原件。

`check` 必须传 `--origins 清单 受信摘要 类型/运行目录`。受信摘要取自已核验的原轮收据，
不得用待查文件现算的摘要代替。清单按原轮格式绑定每类 `strict.sha256` 和所选运行目录的全部文件，
包含拒绝尝试和队列 `start-v2`。在只读的原始单类型包中调用仓库现版脚本，不覆盖原脚本。
例：`REPO` 指向仓库，`RUN` 指向本轮仓外原件根目录，均用绝对路径。

```bash
cd "$RUN/host/Int32" &&
python3 -B "$REPO/tests/supplemental/collection_measure.py" check multi-map \
    "$RUN/sliding/Int32/sliding-multi-map" \
    --origins "$REPO/evidence/p2/p2-01-collection-d076-r1/origins.sha256" \
    ce96d77ac28d04d4619c70cfa1886c4a8fb6f59cc5d7c004c0b54fd8d120c160 Int32/sliding-multi-map
```

队列将三处 `multi-map` 换为 `priority-queue`。单独运行 `queue_frequency.py check` 时也传同一组
`--origins`，`--strict` 指向已绑定的队列运行目录，位置参数必须是其 `start-v2` 子目录。
[验证结果](../../evidence/p2/p2-01-collection-d076-r1-check/status.tsv)：8 路原件退出 0，输出与原轮逐字节一致；
原删点副本因 `oros/1.jsonl` 摘要不符退出 1。共 11 个反例均未输出成绩。

#### D076-R1-CHECK 独立裁决

**`pass`，限定签收并关闭 D076-R1-CHECK。** 两名未参与修复的审阅者分别核对新旧代码与独立执行 CLI。
签收绑定输入 `1876785223e595d1dff07acf0dc8c02df6f99c0f2d64a24dee2d1cdce143134e` 和上方修复收据。
[复核收据](../../evidence/p2/p2-01-collection-d076-r1-check-review/receipts.sha256)
`b93aee9366a07c581282187d60d5172f4c1b3487a93d6fb31735330288f821c6` 在所在目录核验，
`inputs.sha256` 从仓库根核验，`independent.sha256` 对应仓外独立验证程序、状态表和报告。

- [41 项复验](../../evidence/p2/p2-01-collection-d076-r1-check-review/status.tsv)均通过：5 个受信摘要、4 份清单、
  8 路主入口、4 路队列直接入口、原反例新旧对照 2 项及其他 18 个拒收用例。
  表中 `score_leaked` 表示检测到成绩输出，完整原件和旧版漏判行预期为 `YES`。
- [原件与反例比对](../../evidence/p2/p2-01-collection-d076-r1-check-review/identity.log)：
  2,186 项原件摘要匹配。副本仅缺 `oros/1.jsonl` 倒数第二个监测点，另 182 个文件逐字节一致。
  旧入口退出 0 并给出成绩，现版退出 1，指出该文件摘要不符。现版全部拒收用例均未输出成绩。
- 限于只读原始包、由已核验收据提供受信摘要、使用现版两个入口。未改变尾段容差，不重判历史性能或发布资格。

### D076-R2 修复验证

**独立裁决：`pass`，D076-R2 已关闭。** 仅签收 `COLL-MM-RELEASE` 的隐藏尾槽引用反例及本次新增复制的失败原子性。
保留上方原候选的 `fail`，不重判 D076-R1、其他 OOM 窗口、性能或整包资格。
[输入清单](../../evidence/p2/p2-01-collection-d076-r2/inputs.sha256)
`44276085b3b9d7f85986f5602b4fe4c922955661902651f47516233ddb9897a7`，
[收据](../../evidence/p2/p2-01-collection-d076-r2/receipts.sha256)
`6c9efdba4d6c52fdaed474f635dd294868042a7557d8987ec191f5f4bca96442`。
从仓库根校验输入，在证据目录校验收据。Linux x86_64 GNU、Daily `1.3.0-alpha.20261225001009`。

- `ValueGroups.detach` 在移除键组前复制未满引用桶的有效前缀；完整独占桶仍移交，整数行内区仍复制。
  不改公开签名；调用方应重编，不能假定只替换库即可更新已内联的 `removeAll`。
- `multiMapDetachedArrayReleasesOverwrittenReferences` 在旧版两档均失败，新版 `-O0`、`-O2`
  各 16 个 MultiMap 相关用例通过，新增用例各重复 5 次通过。原独立探针和扩展对照均在覆盖返回数组后保留该数组：
  旧版 1、7、9 项及 17 项移除前 9 项后仍保留对象，新版均释放；8、16 项满桶与 `get` 对照正常。
- [分配压力探针](../../tests/supplemental/d076/multi_map_detach.cj) 以 `-O0`、`-O2` 分别消费 `-O2` 静态库，
  限制虚拟内存 1 GiB，`control` 用 128 MB 堆、`capped` 用 8 MB 堆。`full` 65,536 项均能移交；
  `partial` 65,537 项仅受限堆拒绝复制。核对失败后的计数、顺序、迭代位置和重试结果，成功后旧迭代器失效。
  [8 路结果](../../evidence/p2/p2-01-collection-d076-r2/pressure.tsv)。四类 D-075 调用方仅复核校验和，不作性能结论。

两名未参与修复的审阅者分别检视代码与独立复编验收。39 项修复输入、15 项收据均匹配。
与原 `check76/pkg` 比较，仅 `value_groups.cj` 和 `multi_map_test.cj` 有差异。
[独立复核收据](../../evidence/p2/p2-01-collection-d076-r2-review/receipts.sha256)
`d4c64223778d27d78061cad475585d628bdcb12331157ffaa7a233b67b434679`，输入从仓库根核验，收据从所在目录核验。

- **引用回收**：分别从旧、新源码编译 `-O2` 静态库，`-O0` 和 `-O2` 消费方均复现旧版反例，修复版原探针 5 组均释放。
  [扩展探针](../../evidence/p2/p2-01-collection-d076-r2-review/extended.cj) 另测 9 组重复引用与 6 组不同对象，
  覆盖移除前缀、缩容、重插和改写返回数组。两档修复版直接存储的原对象均无残留；旧版部分桶各保留一个。
  二级 `Child` 弱引用在两版均有延迟清除的观测，不对其回收时点作保证。
- **复制失败**：[复编压力输出](../../evidence/p2/p2-01-collection-d076-r2-review/pressure.log) 的 8 路结果均与原对照一致。
  仅两档受限堆部分桶记录 524,312 字节分配失败；满桶在同等压力下仍能移交。
  失败后仍能从原迭代位置读取，重试返回全部原对象，提交后旧迭代器失效且重插无别名。

## P2-01-collection-d075：通用集合等语义对照

独立于 [D-074](#p2-01-collection-d074通用泛型容器)。按 [D-075](../../DECISIONS.md#d-075通用集合等语义对照)
绑定库、四类调用方和原校验和；未独立签收。

| 义务 | 实现与断言 | 证据要求 |
| --- | --- | --- |
| `COLL-D075-INPUT` | 显式队列及两种标准库模型使用同一三路比较函数，分组读取与整组删除交付独立数组 | 原、派生调用方清单与 72 臂校验和；其他负载不变 |
| `COLL-D075-PERF` | 四类各九组主对照，队列自然序和显式分开，堆另列 | 同一 SDK 与绑定，每组整进程和进程内耗时中位数均不高于 std；筛查不替代严格采样 |

[当前候选与证据摘要](../engineering/PROGRESS.md#oros-进度与恢复点)：`INPUT` 已比对 72 臂，复核待办。
`PERF` 为 `fail`。5 组严格对照中，`Vector<Int32>`、两种整数 `MultiMap` 和引用类型显式队列均超出至少一项上限；
引用类型自然序队列满足双项上限。其余 31 组只作筛查。
派生入口为 `python3 tests/supplemental/collection_equivalent.py D074_ROOT NEW_ROOT`；
`D074_ROOT` 含 `Int32`、`UInt64`、`PairValue`、`PairRef` 各自的 `src/collection.cj`，
输入摘要不符或输出已存在均拒绝。

## P2-01-collection-d074：通用泛型容器

依据 [D-074](../../DECISIONS.md#d-074通用泛型容器性能与可观察行为)，实现和同名包内测试均在
`src/core/src/collection/`。以下为候选义务，未独立签收。

| 义务 | 实现与断言 | 证据要求 |
| --- | --- | --- |
| `COLL-D074-SEQ` | `vector`：增长上限、谓词失败原子性；`bounded_deque`：沿用 D-067 的容量与环绕回归。两者均核对快照与迭代失效 | 两档优化级别的包内测试与引用释放对照 |
| `COLL-D074-KEY` | `linked_hash_map`、`linked_hash_set`、`multi_map`、`multi_set`、`bi_map`：碰撞删插、扩容、键身份、双射、嵌套只读、回调抛错与释放 | 差分、失败原子性和容量边界测试 |
| `COLL-D074-PQ` | `priority_queue`：1024/1025、自然序和显式比较器、比较失败不发布 | 比较轨迹、快照与出队序列 |
| `COLL-D074-PERF` | `bench/src/collection.cj` 原入口，Int32、UInt64、双字段值与引用四种实例 | 同版库和调用方，独立服务器逐臂校验和、整进程和进程内中位数均不高于 std，队列另列 std-heap |
| `COLL-D074-ABI` | 公开签名、冻结体依赖和配套重编 | 新库与重编消费者实测，不支持跨布局混装；独立复核 |

**复核修订候选**（Linux x86_64 GNU，Daily `1.3.0-alpha.20261225001009`，`-O2`）。
`BiMap.init`、`MultiMap.init`、`Vector.copyToCapacity` 取消冻结，相对撤销前同源码对照，
`cjcompat --api` 兼容、`--abi` 不兼容。重编静态与 `combined` 消费方各以 `-O0`、`-O2` 验证通过。
集合 91/91；`vectorInt32InsertShiftsOverlappingSuffixInPlace` 核对 `[1,4)` 右移至 `[2,5)`，
仓外正向逐项复制反例在末两项断言失败。隔离环境重跑核心 2447/2447、场景 203/203、矩阵 97/97，
独立双轮 167 项制品与锁文件一致，`verify_delivery.py` 复核通过。此锚点不含后续
[TCP 选项修复](#tcp-存续期选项参数保真)。
仓外 `release-anchor.json` SHA-256 `4b78058a50e3f2032cd70b74afdecca0104d34c5229d9bccef8865453cf7e9fd`；
`artifacts.sha256` SHA-256 `c3d1cc0f37e210531ba57545f0777ad2aa4a918d14d63e4e526dec5e235d0047`。
只绑定该候选，不覆盖后续输入，不改变性能判定。

## P2-01-collection-d073：字符串分组与小型自定义优先队列

[D-073](../../DECISIONS.md#d-073字符串分组与小型自定义优先队列)、
[测量输入](../../evidence/p2/p2-01-collection-d073/benchmark-inputs.sha256)、
[测试输入](../../evidence/p2/p2-01-collection-d073/inputs.sha256)、
[收据](../../evidence/p2/p2-01-collection-d073/receipts.sha256)。
两份输入仅队列测试不同：计时构建后强化反序比较器和变长字符串快照断言，生产源码相同。
收据相对证据目录，[原始摘要](../../evidence/p2/p2-01-collection-d073/raw.sha256)相对本轮仓外任务目录。

| 义务 | 验证范围 | 结论 |
|---|---|---|
| `COLL-D073-ORDER` | [定向测试](../../evidence/p2/p2-01-collection-d073/tests.tsv)：移动行、同前缀异键、重插、空迭代器失效、快照独立；队列 1024／1025 分界、反序、变长键、回退比较抛错、重入与原堆路径 | 四种静态库／调用方组合各 23 项通过；两档库配默认测试各补 2 项弱引用检查。优化动态库配两档调用方各 9 路校验和通过 |
| `COLL-D073-RESOURCE` | [压力对照](../../evidence/p2/p2-01-collection-d073/pressure.txt)：默认编译，8 MB 填堆失败后验证内容与旧迭代器，再释放压力重试，128 MB 对照 | 两路各两档通过。分组观察到 131088 字节分配失败；小队列观察到小对象分配失败，不据此宣称前缀数组分配点已命中 |
| `COLL-D073-PERF` | [实测表](../../evidence/p2/p2-01-collection-d073/paired.tsv)、[比值](../../evidence/p2/p2-01-collection-d073/verdict.txt)：6 臂各 120 个整进程样本，进程内正反交替 9 轮、每轮预热 1 批记录 7 批 | 所有校验和匹配，竞争峰值整进程 3.36%、进程内 1.68%。两项共 5 对双中位数通过，待独立复核 |

分组冻结热路径只作候选键验证及已有空槽写入，未命中、扩容和修复链接用普通方法。
小队列的回调窗口和插入提交留在普通方法，前缀不能代替比较器。自动复杂度度量 `not-run`，
未验证跨布局换库兼容性或重跑全仓发布门。

[键序敏感性补测](../../evidence/p2/p2-01-collection-d073/order-control.tsv)：在原 `MultiMap` 负载中仅改变追加顺序，
每轮值分别打乱 128 个键（固定种子），或每个键连续写入 8 个值。校验和不变。相同 CPU 和 NUMA 绑定，
9 轮交替、每臂预热 1 批取 7 批。D-073 进程内中位数分别比对应 std 低 19.3%、4.8%，但比 D-070
旧版高 1.5%、7.8%。顺序提示并非所有分布均有收益。此项仅测进程内，不替代原性能判据。

## P2-01-collection-d072：分离清空提交与迭代终态

依据 [D-072](../../DECISIONS.md#d-072分离集合清空提交与迭代终态)、
[本轮变更文件](../../evidence/p2/p2-01-collection-d072/selected.sha256)、[各组完整输入](../../evidence/p2/p2-01-collection-d072/inputs.tsv)
和[收据](../../evidence/p2/p2-01-collection-d072/receipts.sha256)。
`fixed` 是带同一组测试的拆分前对照。`joined` 同时拆分四处，`retained` 撤回其中的 `MultiSet` 拆分后交付。
早期筛选组 `before` 使用 D-071 的集成输入，不与本轮集成结果混算。

| 义务 ID | 判据与证据 | 本轮结论 |
|---|---|---|
| `COLL-D072-SCOPE` | [冻结体及普通方法](../../evidence/p2/p2-01-collection-d072/scope.tsv)、[构建组](../../evidence/p2/p2-01-collection-d072/variants.tsv) | 冻结声明仍为 145，最终三个入口合计有效代码行 82 → 52。`LinkedHashMap` 文件 418 → 422 行，为避免索引替换与槽位释放之间再跨库调用，保留独立提交函数 |
| `COLL-D072-STATE` | `biMapReentryAndWeakRefRelease`、`multiSetReentryAndWeakRefRelease`，`clearRetainsOrderCapacityAndEmptyClearPreservesTokens`、`linkedHashSetReentryClearAndFlakyGuard`；[受限堆与恢复](../../evidence/p2/p2-01-collection-d072/pressure.tsv) | 两版库 `-O0`、`-O2` 配 `-O0` 测试各 73/73。重入拒绝不推进，最后一项与已耗尽分开验证。保序映射扩容、索引与清空在 8/128 MB 下共 18/18 |
| `COLL-D072-ABI` | [逐程序加载结果与导入](../../evidence/p2/p2-01-collection-d072/cross.tsv)、[新增符号的指令调用点](../../evidence/p2/p2-01-collection-d072/codegen.tsv) | API 兼容、冻结体 ABI 不兼容。532 个旧动态定义全部保留，新增三个。旧程序配新库 12/12；新程序配旧库 8/12，四个 `-O2` 程序因缺少 `commitClear` 退出 127。静态消费 16/16，三项负编译符合预期 |
| `COLL-D072-PERF` | [拆分候选](../../evidence/p2/p2-01-collection-d072/ablation.tsv)、[分轮结果](../../evidence/p2/p2-01-collection-d072/inproc.tsv)、[配对汇总](../../evidence/p2/p2-01-collection-d072/pooled.tsv)、[采样窗口](../../evidence/p2/p2-01-collection-d072/windows.tsv)、[遍历与 GC](../../evidence/p2/p2-01-collection-d072/gc.tsv) | 首轮窗口隔离缺口已由下方 D072-R1 重采关闭。不替代 D-070 双口径对照或完整发布门 |

**独立重新验收：`SCOPE`、`STATE`、`ABI`、`PERF` 均为 `pass`。** 两名未参与实现的审阅者分别复核补证代码与结果。
原 `SCOPE`、`ABI` 的源码和配套升级边界不变；以下补证关闭两项缺口，仅限 D-072 的 `fixed → retained`。
[补证输入](../../evidence/p2/p2-01-collection-d072-recheck/inputs.sha256)、
[收据](../../evidence/p2/p2-01-collection-d072-recheck/receipts.sha256)。

- **D072-R1 已关闭**：[采样器](../../tests/supplemental/d072/paired.py) 在独立服务器 CPU 12、NUMA 0 使用
  cgroup v2 根累计 CPU 增量与一级分组增量之和的较大者，仅扣受测子进程 CPU。其他工作合计达到单核 10% 即拒收。
  [窗口与短命进程负控](../../evidence/p2/p2-01-collection-d072-recheck/windows.tsv)：负控在结束快照前已退出，三次均拒收；
  `fresh` 收 81、拒 27；`busy` 连续拒 12 后停止；空闲预检后 `extra` 收 512、拒 24。使用原二进制和库。
  [首轮](../../evidence/p2/p2-01-collection-d072-recheck/initial.tsv) 仅 `bi-empty` 和 `bi-one` 区间跨线，
  各保留 81 对并追加 512 对；按阶段分层、整轮配对重采 2,000 次。
  [回放](../../tests/supplemental/d072/replay.py) 与独立复算的 [15 项结果](../../evidence/p2/p2-01-collection-d072-recheck/pooled.tsv)
  一致，95% 区间上界最大为 1.045682。
- **D072-R2 已关闭**：[清空探针](../../tests/supplemental/d072/set_clear.cj) 用 `cjc -O2` 分别链接两版 `liboros.so`，
  `LD_BIND_NOW=1`、地址空间上限 1 GiB、`cjHeapSize` 分别为 128 MB 和 8 MB。
  [三组配套组合](../../evidence/p2/p2-01-collection-d072-recheck/pressure.tsv) 共 6/6。
  仅捕获 `LinkedHashSet<Int32>.clear()` 自身的 OOM；逐一核对 4,999 个元素的索引、顺序及旧迭代器剩余位置，
  释放压力后再清空，检查失效、耗尽和重新插入。

**首轮独立复核（历史）：代码通过，工作包暂不签收。** 两名未参与实现的审阅者分别检查代码和验收。
受审 `receipts.sha256` 摘要为 `732105a42ab0dc12b5c3751cad70fcb8b6415b1adb480eba3f123e64675f4ecc`；
仓外 `raw.sha256` 摘要为 `e10fda325efb9219adf1fd2c88bac2a212488df122893bd3fbd43ec5dbc8b94d`。
`SCOPE`、`ABI` 为 `pass`，仅适用于上述同布局输入与配套升级策略。代码复核未发现提交顺序、重入或终态释放回归。

- **D072-R1（P1，`PERF`：`partial`）**：仓外 `finalready` 和 `eligible72` 的 `driver.py:230–236`
  只遍历窗口结束时的进程。竞争进程即使占用单核超过 10%，提前退出后也不会进入最大值计算。
  两轮分别拒收 1、22 个窗口；已接收样本复算的 15 项区间上界最高 1.04565。未发现实际干扰的直接证据。
  需补充能覆盖退出进程的同期记账，或先验证短命竞争进程能触发拒收，再重采受影响负载。
- **D072-R2（P2，`STATE`：`partial`）**：[压力夹具](../../examples/collection/src/main.cj) 的 `executeClearUnderPressure`
  只使用 `LinkedHashMap<Int64, UInt64>`。需对非 `Int64` 的 `LinkedHashSet` 分别验证宽裕堆清空成功、
  受限堆新索引分配失败后元素与顺序不变、旧迭代器可继续，以及解除压力后清空和复用成功。
  现有集合重入、成功清空和弱引用断言不能替代这一失败窗口。

`split` 将扩容改为共享泛型分配和复制，`PriorityQueue<Int32>` 首次入队耗时变为 3.23 倍；`reset` 把索引创建也移入普通方法，
单项映射清空耗时变为 2.43 倍。两者均不采用。`retained` 先在具体类型路径准备存储，再由普通方法提交，迭代器失效仍在调用方执行。
三个新方法的独立符号中未见类型查询或对象分配调用点；这是静态指令检查，不是整个调用链的分配计数。
实测 `BiMapIterator.next` 在库内可合并 `finish` 的代码，不能把源级拆分等同于每次推进都跨库。

`joined` 的 `ms-scan` 先做 9 轮，再用原程序分别追加 36、108、256 和 1,280 轮。1,689 对样本的批中位数比
为 1.045（95% 区间 1.001–1.087），无法排除超过 5% 的退化。每进程五批耗时之和的比值为 1.005，
但不替换原判据。`MultiSet` 保留原冻结体和新增回归断言。

另按 [D-073](../../DECISIONS.md#d-073字符串分组与小型自定义优先队列) 的队列布局对齐 `livebase → current`，
两档库各 76/76，静态消费、同布局换库和三项负编译的结论与上表一致，不沿用前一布局的性能结果。
[跨布局反例](../../evidence/p2/p2-01-collection-d072/layout.tsv)：只用 `PriorityQueue<Option<Int32>>`，连续压入四项后读 `size`。
`fixed` 与 `retained` 编出的探针逐字节一致，配套运行均为 4，跨到 `current` 库均为 0；用 `current` 重编后为 4。
这两代布局不能混装，不能把同布局下旧程序运行成功推广到 D-073。

## P2-01-collection-d070：String 泛型容器

依据 [D-070](../../DECISIONS.md#d-070string-泛型容器性能对照)，
[输入](../../evidence/p2/p2-01-collection-d070/inputs.sha256) 对应末轮完整快照，含测试源码。
同一仓外基准 `src/collection.cj` 的 SHA-256 为 `23cded237ba6871545bacace863c11805286fcb96f5c639aba6eee54530d18d1`。
将 D-067 原编号编码为有固定前缀的 8 字节串，键值同步转换，按末三字节还原编号校验。
[基线](../../evidence/p2/p2-01-collection-d070/baseline.tsv)、
[首轮](../../evidence/p2/p2-01-collection-d070/first.tsv)、
[保序映射集成](../../evidence/p2/p2-01-collection-d070/integrated.tsv)、
[最终轮](../../evidence/p2/p2-01-collection-d070/final.tsv) 各自绑定独立制品，不挑选单项最优值。
[收据](../../evidence/p2/p2-01-collection-d070/receipts.sha256) 相对证据目录，`*-raw.sha256` 相对各轮仓外目录；
`checks-raw.sha256` 对应末轮。后续 `bi_map_test.cj`、`multi_set_test.cj` 另行补充的断言不计入本轮。

| 义务 | 断言与证据 | 结论 |
|---|---|---|
| `COLL-D070-STORE` | [定向用例](../../evidence/p2/p2-01-collection-d070/tests.tsv)：空串、零填充与长前缀、UTF-8、扩容、双向冲突、删后重插、快照、迭代失效、比较器和谓词抛错及重入 | 四种库／测试优化组合各 42 项通过，两档库配默认调用方各补 22 项，重叠 1 项，不作全包通过 |
| `COLL-D070-RESOURCE` | [压力对照](../../evidence/p2/p2-01-collection-d070/pressure.log)：默认编译，七路增长，8 MB 填堆捕获失败后重试并检查结果，128 MB 对照；[原始摘要](../../evidence/p2/p2-01-collection-d070/checks-raw.sha256) | 14/14；不代表所有分配点或优化级别 |
| `COLL-D070-CONSUMER` | 优化动态库配两档独立调用方各 9 路，原 `Int64` 9 路校验和与集合示例 | 通过；不宣称旧布局二进制兼容 |
| `COLL-D070-PERF` | [校验和](../../evidence/p2/p2-01-collection-d070/verified.tsv)、[原始摘要](../../evidence/p2/p2-01-collection-d070/final-raw.sha256)，两项中位数分别不高于对应 std 模型 | 9/11，`partial`；MultiMap 整进程和显式队列对有序列表未达标 |

短键按长度和至多八字节的可逆编码比较，长键散列命中复核完整内容。自然序堆缓存 UTF-8 前缀，
相等时比较原串。显式堆先只读下沉再回溯，比较器退出后才提交。集成版[比较序列重放](../../evidence/p2/p2-01-collection-d070/compare-trace.tsv)
列为调用次数、纳秒、结果累加值；含取参开销，只作诊断，不是耗时下界。
冻结取舍：向量遍历拆分让外部调用方能识别具体迭代器，代价是迭代器状态进入消费方；
分组只冻结查找和已有空槽写入，扩容、发布与向量谓词仲裁留在普通方法。复杂度自动度量 `not-run`；
独立复核、全仓发布门未执行。

## P2-01-collection-d071：Vector 通用写路径收窄

依据：[D-071](../../DECISIONS.md#d-071收窄-vector-通用写路径的冻结范围)、[集成输入](../../evidence/p2/p2-01-collection-d071/selected.sha256)、
[证据摘要](../../evidence/p2/p2-01-collection-d071/receipts.sha256)。`base → four` 用于筛选，`fixed → joined` 为含 `StringOrder` 的集成复验。
每对只差四处注解，测试源码一致。不同对之间有 String 专化差异，不跨对换库、计算收益或继承签收。

| 义务 ID | 判据与证据 | 本轮结论 |
|---|---|---|
| `COLL-D071-SCOPE` | [逐项处置](../../evidence/p2/p2-01-collection-d071/scope.tsv)、[构建组与导出](../../evidence/p2/p2-01-collection-d071/variants.tsv) | 上轮 79 项中各撤 2 项 F0、F3；另列 2 项新增迭代生命周期。成组撤销丢失导出不代表组内每项都必须冻结 |
| `COLL-D071-BEHAVIOR` | [vectorGenericCallbacksPreserveStateUntilCommit](../../src/core/src/collection/vector_test.cj)：`Int32` 源和谓词中途抛错、重入写拒绝、原迭代器继续可用、成功提交后失效 | 两档库配 `-O0` 测试；筛选对各 69/69，集成对各 72/72 |
| `COLL-D071-ABI` | [制品与消费](../../evidence/p2/p2-01-collection-d071/artifacts.tsv)：`units` 为两档通过数之和；每版四次静态、两档四个动态程序交叉运行两库，另有 11 个负载交叉校验 | 两对各自 `cjcompat --api`、`--abi` 均兼容，动态定义名、库 `.text` 及六个性能消费方分别相同；每对候选均通过三项负编译。不是 D-069 以前旧版的换库结论 |
| `COLL-D071-PERF` | [进程内对照](../../evidence/p2/p2-01-collection-d071/inproc.tsv)、[其他取舍](../../evidence/p2/p2-01-collection-d071/ablation.tsv)、[原始采样摘要](../../evidence/p2/p2-01-collection-d071/windows.tsv) | `finalchecks` 中两项读检查均须保留；`finaljoin` 中 `Vector<Int64>` 组合耗时比 0.994。仅作范围取舍，不是与标准库的整进程追平验收 |

`variants.tsv` 的参照组在 `reference` 列；`lost`、`added` 比较动态定义名。`d069`、`pilot1`、`pilot2` 是不同的探索输入。
四类弱引用令牌失效路径转为普通调用后，库内 `WeakRef.value` 前出现对象分配；`separate` 的活跃迭代器修改耗时增加 34%–49%。
`LinkedHashMap` 使用强令牌；独立试验中即使跳过无令牌调用，活跃修改仍慢 7.5%。五处均保留原实现。
`groups` 中显式比较器队列成组移除路径规划或堆提交的冻结，耗时分别为对照的 39.80 倍和 3.35 倍。

## P2-01-collection-d069：集合冻结范围收窄

依据：[D-069](../../DECISIONS.md#d-069收窄集合的-frozen-范围)、[候选输入](../../evidence/p2/p2-01-collection-d069/selected.sha256)、
[变更前输入](../../evidence/p2/p2-01-collection-d065/current-inputs.sha256)。下方 D-067 及此前数据限各自快照。

| 义务 ID | 判据与证据 | 本轮结论 |
|---|---|---|
| `COLL-D069-SCOPE` | [52 项原分类与处置](../../evidence/p2/p2-01-collection-d069/scope.tsv)，[试验组](../../evidence/p2/p2-01-collection-d069/variants.tsv) 的 `removed_scope_ids` 对应该表 `id` | 取消 19 项 F0、3 项 F3；保留项不是扩大冻结的授权 |
| `COLL-D069-BEHAVIOR` | `biMapBijectionConflictOptionAndRollback`、`linkedHashSetCapacityOrderAndIdentity`、`priorityQueueNaturalAndExplicitOrder` 及[跨包字符串自然序](../../examples/collection/src/main.cj) | 集合测试两档库各 61/61；仅取消 `natural` 冻结的反例在优化动态消费方触发 SIGSEGV |
| `COLL-D069-ABI` | 三包 `combined`，新旧库分别运行两档新旧消费方；比对动态定义和 `cjcompat` 判词 | 导出名称相同，旧例通过，API 兼容、ABI 不兼容；须重编，不作直接换库承诺 |
| `COLL-D069-PERF` | [分组及单项对照](../../evidence/p2/p2-01-collection-d069/ablation.tsv)、[进程内样本汇总](../../evidence/p2/p2-01-collection-d069/inproc.tsv)、[收据](../../evidence/p2/p2-01-collection-d069/receipts.sha256) | 仅作收窄取舍，含反向结果；未重跑整进程与 std 追平门，待独立复核 |

## P2-01-collection-d067：泛型容器与自然序队列

依据：[D-067](../../DECISIONS.md#d-067以泛型容器原入口为性能对照主体)、
[API 手册](../oros/api.md#集合容器与算法增量d-061)、
[源码输入](../../evidence/p2/p2-01-collection-d067/selected.sha256)。
D-065 的 `opt` 数字不作为泛型结果。库和调用方的优化级别分列。

`COLL-D067-PERF` 最新[完整矩阵](../../evidence/p2/p2-01-collection-d067/aligned.tsv)、
[收据](../../evidence/p2/p2-01-collection-d067/aligned-receipts.sha256)：
8 个泛型原入口和额外自然序入口共 11 对，整进程和进程内中位数均达标，待独立复核。
`multiMapRehashPreservesReusedRows` 验证重排行复用后的检索、顺序和删除；
`priorityQueueObjectComparatorRollback` 补充对象槽回滚。发布门另判。

`COLL-D067-PQ`、`COLL-D067-PERF` 前轮[五臂结果](../../evidence/p2/p2-01-collection-d067/heap-paired.tsv)
与[输入绑定](../../evidence/p2/p2-01-collection-d067/heap-paired.sha256)：两层提交、整数堆缓存子值。
泛型两入口对 `std-heap` 双口径通过，对 `std` 进程内仍未追平。`opt` 两组通过。`partial`。

`COLL-D067-PQ`、`COLL-D067-PERF` 后续[紧凑堆复测](../../evidence/p2/p2-01-collection-d067/heap.tsv)
及[输入绑定](../../evidence/p2/p2-01-collection-d067/heap.sha256)：
`priorityQueueGrowthFailureKeepsCustomOrder` 和 `priorityQueueComparatorFailureAfterDescent`
覆盖扩容及下沉时比较器抛错后的快照、迭代与重试。两入口对二叉堆均通过；
对有序列表进程内显式入口慢 5.8%、自然序慢 8.0%，
额外预热不替代原判据。下表为首轮结果。

| 义务 ID | 判据与断言 | 候选结果 |
|---|---|---|
| `COLL-D067-DISPATCH` | 仅完整 `Int64` 实参进入紧凑表；保留自定义键回调、混合参数、嵌套 `Option` 与快照 | [`-O2` 库、`-O0` 测试 57/57](../../evidence/p2/p2-01-collection-d067/release-library-tests.log) |
| `COLL-D067-OWNER` | `packedIteratorsKeepGenericOwnersAlive`：有效时保留公开容器，删键后拒绝推进；各容器既有失效与释放测试 | 默认测试模式通过；全优化 GC 检查见下 |
| `COLL-D067-PQ` | `priorityQueueNaturalAndExplicitOrder`、外部 `verifyGenericSurface`：自然序、降序、字符串、容量、失效与清空 | 静态、重定位三包 `combined` 示例与负编译通过 |
| `COLL-D067-MODES` | 比对 `BiMap`、两种队列、`Vector`、`LinkedHashMap` 返回值；避免 `-O2` 库向 `-O0` 调用方传递零值 | 四种静态组合、两种 `combined` 调用方一致 |
| `COLL-D067-PRESSURE` | 通用表、紧凑扩容、原地换值与恢复；8/128 MB 对照 | [40 路默认优化探针和 6 路优化库配默认调用方](../../evidence/p2/p2-01-collection-d067/pressure.log)通过。全优化示例的 3 路 8 MB 仍未捕获 OOM |
| `COLL-D067-RELEASE` | `cjpm test src/collection src/algorithm -j1`；对比 D-065 原始集合输入同级别构建 | 51/64，12 项 GC 失败、1 项 OOM 构造错误；[13 项名称](../../evidence/p2/p2-01-collection-d067/optimized-failures.txt)与基线一致。发布阻断 |
| `COLL-D067-PERF` | `oros` 与 `std`；`priority-queue` 加测 `natural`、`std-heap`，不得替代显式比较器 | [工作量校验和](../../evidence/p2/p2-01-collection-d067/workload-checksums.tsv)、[实测](../../evidence/p2/p2-01-collection-d067/perf.tsv)、[收据](../../evidence/p2/p2-01-collection-d067/receipts.sha256)。原泛型入口 7/8 达标；显式比较器两组未达标，自然序两组达标。`partial` |

## P2-01-collection-d065：具体集合与算法性能对照

最新[完整对照](../../evidence/p2/p2-01-collection-d065/current-matrix.tsv)中 12/13 对双口径达标。
仅位扫描修改后以[独立补测](../../evidence/p2/p2-01-collection-d065/current-bit.tsv)覆盖 `bit-set` 一对，
`bitSetBoundsWordEdgesAndMaxInt64`、`bitSetDifferentialMatchesBoolArrayModel` 等通过。
[当前输入](../../evidence/p2/p2-01-collection-d065/current-inputs.sha256)、
[收据](../../evidence/p2/p2-01-collection-d065/current-receipts.sha256)；
跨轮按受影响路径判定，非一次整包重测。下列历史签收范围不变。

依据：[D-065](../../DECISIONS.md#d-065集合与算法逐项对照标准库)、[实施切片](../engineering/IMPLEMENTATION_PLAN.md#p2-01-collection-c1-c5d-061-立项切片)。
以下为候选验证，D-063 及此前的 `pass` 仅适用于原快照。
[输入](../../evidence/p2/p2-01-collection-d065/selected.sha256)、
[串行回归](../../evidence/p2/p2-01-collection-d065/serial-tests.log)、
[OOM](../../evidence/p2/p2-01-collection-d065/oom-results.log)、
[首轮 WeakRef 失败与复跑说明](../engineering/PROGRESS.md)。

| 义务 ID | 实现与判据 | 断言／证据 | 状态 |
|---|---|---|---|
| `COLL-D065-VEC` | `int64_vector.cj` 有界增长、谓词失败不提交、按序压缩 | `int64VectorGrowthAndLatePredicateFailure`、`int64VectorContractsAndAtomicOps` | 实测通过 |
| `COLL-D065-MM` | `int64_multi_map.cj` 内联组转环、删组、复用、快照与迭代器 | `int64MultiMapPromotionDeletionAndReuse`、`int64MultiMapWrappedRingGrowthAndDifferentials` | 实测通过 |
| `COLL-D065-HASH` | `int64_hash.cj`、保序表、多重集、双射表的碰撞、扩容与回移 | `int64LinkedHashMapAndSetContractsAndDiff`、`int64MultiSetAndBiMapDifferential` | 实测通过 |
| `COLL-D065-BITS` | `bit_set.cj` 边界、有效字、位计数与扫描 | `bitSetBoundsWordEdgesAndMaxInt64`、`bitSetDifferentialMatchesBoolArrayModel` | 实测通过 |
| `COLL-D065-ALG` | `algorithm_fast_path*.cj` 密集与稀疏集合语义、字符串首次出现序 | `algorithmDenseMembershipAndSparseFallback`、`algorithmFlatTableEdgesAndResize` | 实测通过 |
| `COLL-D065-OOM` | 失败后数据、容量上限与重试 | `d063_oom.cj`、`d063_oom_targeted.cj`：8/128 MB 共 36 路；分组行分配已改变，旧 canary 不证明命中相同分配点 | 行为实测通过 |
| `COLL-D065-ABI` | `@Frozen` 可达入口、负编译与旧消费者 | 静态与三包 `combined` 示例、`collection_d063.cj`、D-063 `.cjo` 消费者加载新库；不代替全库发布门 | 定向实测通过 |
| `COLL-D065-PERF` | 逐对核对校验和及整进程、进程内中位数 | [校验和](../../evidence/p2/p2-01-collection-d065/workload-checksums.tsv)、[实测](../../evidence/p2/p2-01-collection-d065/perf.tsv)、[计时收据](../../evidence/p2/p2-01-collection-d065/perf-receipts.sha256)；11 场景含两种优先队列对照与两档整数迭代数 | 13/13 双口径达标，待独立签收 |
| `COLL-D065-REVIEW` | 独立代码及验收复审 | 绑定当前源码与本轮证据，不继承历史签收 | 待签收 |

## P2-01-collection-d063：D-063 受控 `@Frozen` 与具体入口义务

依据：[D-063](../../DECISIONS.md#d-063collection-专项受控-frozen-与具体类型增量追平标准库)、[实施切片](../engineering/IMPLEMENTATION_PLAN.md#p2-01-collection-c1-c5d-061-立项切片)、[API 手册](../oros/api.md#集合容器与算法增量d-061) 与 [证据目录](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)。经 `CodeRevD063R2`（`PASS`）、`AcceptRevD063R2`（`ACCEPTED_WITH_NOTES`）与定向 OOM 探针（[oom-targeted.log](../../evidence/p2/p2-01-collection-d063/oom-targeted.log)，`14/14` `-O0` `8MB`/`128MB`）及 `AcceptRevD063R3`（`ACCEPTED_WITH_NOTES`）独立复核，当前 **`10/10 pass`**（`d063_oom_targeted.cj` 已隔离 `allocEntryId`/`allocKeyId`、`preparedOrder` @ `limit=n+1` 与 `24576` 双表 rehash `nextRev` OOM）。

| 义务 ID | 契约义务 | 目标包／实现 | 实测判别证据 | 状态 |
| --- | --- | --- | --- | --- |
| `COLL-D063-FROZEN-ABI` | `BitSet` 与 `BoundedDeque<T>` 仅冻结 `D-063` 所列成员（`24` 源码 `@Frozen` + `8` getter = `32` `.cjo` `Frozen`），`WeakRef`/令牌不入 `.cjo` | `oros.collection` / `bit_set.cj`、`bounded_deque.cj` | `cjo-frozen-audit.log`、`combined-provider.symbols`、`negative-compile.log` | pass |
| `COLL-D063-ALG-STR` | `oros.algorithm` 零 `@Frozen` 新增非泛型 `groupBy`/`countBy` `String` 重载，无歧义、空输入零回调、零 `oros.collection` 依赖 | `oros.algorithm` / `algorithm_fast_path_string.cj` | `core-tests.log`、`cjo-frozen-audit.log`、`combined-app.log`、`negative-compile.log` | pass |
| `COLL-D063-I64-VEC` | `Int64Vector` 零 `@Frozen`、负/零/`1`/`Int64.Max` 上限、`nextOrderCapacity` 统一扩容、重叠 `insertAll`、重入与原子 `removeIf`、差分、`WeakRef`、OOM 恢复 | `oros.collection` / `int64_vector.cj` | `core-tests.log`、`oom-probes.log`、`static-consumer.log`、`combined-app.log` | pass |
| `COLL-D063-I64-LHM` | `Int64LinkedHashMap` 零 `@Frozen`、上限与 `keyAt`/`valueAt` 边界、保序覆写、差分、`WeakRef`、分配失败无 `entryHigh` 泄漏 | `oros.collection` / `int64_linked_hash_map.cj` | `core-tests.log`、`oom-probes.log`、`oom-targeted.log`（`allocEntryId` @ 65536/65537 + `preparedOrder` @ 16384/16385）、`CodeRevD063R2: CLOSED` | pass |
| `COLL-D063-I64-LHS` | `Int64LinkedHashSet` 零 `@Frozen`、上限与 `elementAt` 边界、满表重复添加不失效、差分、`WeakRef`、分配失败无 `entryHigh` 泄漏 | `oros.collection` / `int64_linked_hash_set.cj` | `core-tests.log`、`oom-probes.log`、`oom-targeted.log`（`allocEntryId` @ 65536/65537 + `preparedOrder` @ 16384/16385）、`CodeRevD063R2: CLOSED` | pass |
| `COLL-D063-I64-PQ` | `Int64PriorityQueue` 零 `@Frozen`、自然最小堆、上限边界、差分、`WeakRef`、OOM 保持与恢复 | `oros.collection` / `int64_priority_queue.cj` | `core-tests.log`、`oom-probes.log`、`static-consumer.log`、`combined-app.log` | pass |
| `COLL-D063-I64-MM` | `Int64MultiMap` 零 `@Frozen`、上限边界、回绕环桶扩容 >8/>16、删空键组、差分、`WeakRef`、分配失败无 `entryHigh` 泄漏 | `oros.collection` / `int64_multi_map.cj` | `core-tests.log`、`oom-probes.log`、`oom-targeted.log`（`allocKeyId` + `preparedOrder` @ 16384/16385）、`CodeRevD063R2: CLOSED` | pass |
| `COLL-D063-I64-MS` | `Int64MultiSet` 零 `@Frozen`、上限边界、键 `0`、`OverflowException` 优先、`delta: 0` 不失效、差分、`WeakRef`、OOM 保持与恢复 | `oros.collection` / `int64_multi_set.cj` | `core-tests.log`、`oom-probes.log`、`static-consumer.log`、`combined-app.log` | pass |
| `COLL-D063-I64-BM` | `Int64BiMap` 零 `@Frozen`、上限边界、严格双射与冲突拒绝、差分、`WeakRef`、双表扩容 OOM 原子保持 | `oros.collection` / `int64_bi_map.cj` | `core-tests.log`、`oom-probes.log`、`oom-targeted.log`（`24576` 双表 rehash `nextRev` OOM）、`CodeRevD063R2: CLOSED` | pass |
| `COLL-D063-PACK` | 7 个 `Int64*` 类型不实现 `List`/`Set`/`Map`、不定义 `==`/`!=`/`hashCode`，`int64_hash.cj` 内部辅助不可外部访问，纯库静态与 `combined` `liboros.so` 无禁用符号 | `oros.collection`、`oros.algorithm` | `static-consumer.log`、`static.symbols`、`combined-provider.symbols`、`combined-app.dynamic`、`reloc-app.log`、`negative-compile.log` | pass |
