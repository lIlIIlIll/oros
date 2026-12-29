# HTTP/2 协议切片（`oros.http.h2`）

`internal package oros.http.h2` 实现纯协议状态，父包 `oros.http` 接到已有的 `HttpDuplex`。§1–6 划分最初的 codec 切片与连接工作包；当前网络实测及未签收范围以 §7 为准。

## 1. 准入范围与边界

本切片只含**无 I/O、无等待**的线格式与连接状态：

| 已迁入 | 未迁入（连接工作包） |
| --- | --- |
| 帧信封模型与增量解析、序列化 | 读循环、单连接唯一读取者 |
| SETTINGS 协商状态（对端生效／本地宣告／获确认三个时点） | SETTINGS 发送、ACK 写出与超时 |
| HPACK 整数／字符串／Huffman／静态表／动态表／编解码 | 每连接压缩上下文的装配 |
| 头部块 CONTINUATION 组装 | 头部块到请求／响应模型的映射 |
| 非阻塞流控信用记账与状态转换 | 阻塞式 `reserveSend`、唤醒、实际发送 |
| 连接阶段机、PREFACE、PING／GOAWAY 编解码 | 传输读写、PING 定时、health close |
| 流状态机、流号分配、终止广播 | 每流 duplex 视图、写调度、连接池 |
| RST_STREAM / GOAWAY 协调（返回待发帧） | 帧入队、队列字节／条数限额、真实退役 |

`internal package` 的选择：子包名 `oros.http.h2`，仅由直接父包 `oros.http` 导入。切片内**没有** `import oros.http`、`oros.net`、`oros.io`、`oros.tls`、`std.net` 或任何 transport 类型；生产文件直接导入 `oros.bytes`、`oros.binary`、`std.collection` 与 `std.sync`。帧长度和网络序字段复用定宽读写，保留位及帧类型约束仍由协议层处理。

隔离验证：`tests/supplemental/h2-slice-replay.sh` 把 `src/core/src/http/h2/*.cj` 和 `bytes`、`binary` 的生产源码复制到独立 CJPM 工程，父包只导入切片读取默认帧限额。这样可以独立检查协议实现，不依赖父包其余部分。

## 2. 设计裁决的落点

独立评审要求修正的四处，均已落在实现里：

1. **帧解析与 DATA 准入解耦。** 帧解析器不再读取写调度文件里的 `Http2StreamBufferOwners`，也不再携带可转移的 host 预算凭据。准入经窄接口 `Http2ReceiveAdmission`（`tryAdmitData` → `Option<Http2DataClaim>`），实现在父包连接装配侧；入口不阻塞、普通耗尽不抛异常。拒绝路径在分配负载之前返回 `wasReceiveRejected` 的空负载帧；部分帧丢弃与帧被弃用时各释放一次，`takeDataClaim` 只转移一次。上限检查没有被删除换取解耦：`Http2Limits` 仍在解析前约束帧长、头部块、头列表与头字段数。
2. **SETTINGS 三时点显式化。** `advertisedLocal` 是"已写出但未获确认"，`peer` 在收到即生效，`acknowledgedLocal` 只在 ACK 解决最老待决批次时前进。`receive` 返回快照、窗口差值 `initialWindowDelta` 与待发 ACK；返回 ACK 不代表已发送。非法批次在构建完整下一快照后才提交，因此不部分生效。
3. **HPACK 表分别列源。** Appendix A 与 Appendix B 逐项对照 RFC 文本后再落表，许可与归属见 [`third_party/rfc7541/LICENSE`](../../third_party/rfc7541/LICENSE)；该许可只覆盖两张表，同文件其余代码仍是 Apache-2.0。每连接每方向一个编解码器与动态表，压缩块、解码头列表、动态表与头字段数各有独立上限。
4. **流控只保留不等待的部分。** `tryReserveSend` 立即返回许可或 `None`；等待资格的登记、排序及临时发放与信用在同一 monitor 上原子仲裁。父包连接层负责实际等待、`IOOptions` 和通知解绑；协议切片不创建任务、调用时钟或等待信用。`beginSend` 在信用不足时返回 false 并保持预留；连接／流窗口仍约束 DATA（含填充），取消只返还一次，零增量与 31 位溢出仍分连接级／流级归错。

### 本地初始流窗口与接收信用

`Http2Limits.initialWindowSize` 调整每条流的接收窗口，不改变连接初始的 65,535 字节。增窗从接收首帧时即可使用；缩窗在对端确认本地 SETTINGS 后生效，确认前已发送的 DATA 仍按旧窗口接收。确认时既有流保留先前收取和归还的差额，新流直接使用新值。缩窗后余额可以为负，此时允许零长度 END_STREAM，不允许继续发送有负载的 DATA。对端发来的非 ACK SETTINGS 只调整本端发送方向。

消费后的流信用从一开始就按通告窗口的一半（至少一字节）合并，避免小窗口耗尽后双方互等。仅流超窗时，按完整 DATA 负载（含填充）结算连接信用，向违规流发送 `RST_STREAM(FLOW_CONTROL_ERROR)`，其他流可继续。连接也超窗时以连接错误为先，发送 `GOAWAY(FLOW_CONTROL_ERROR)`。参见 [RFC 9113 §6.9](https://www.rfc-editor.org/rfc/rfc9113#section-6.9)。

收到 `WINDOW_UPDATE` 后，发送窗口溢出按流或连接分别发送 `RST_STREAM` 或 `GOAWAY`，错误码为 `FLOW_CONTROL_ERROR`；增量为零则按相同范围报告 `PROTOCOL_ERROR`。非零流的 `PRIORITY` 在帧大小上限内但长度不是 5 时，读完该帧后仅重置对应流（`FRAME_SIZE_ERROR`）。写者排空期间仍回复对端 PING 和 SETTINGS，直到写者在队列为空时关闭；不重新开放普通写入。SETTINGS ACK 独占一个 9 字节保留槽。PING ACK 优先用普通控制额度，额度不足时仅有一个 17 字节应答槽，不供主动探测使用。同类保留槽未退役时，读者在连接锁外等待；中止会唤醒等待。

## 3. 逐文件映射

来源均为 Wirestack `d496a242fec98cc3271f8f71b5a79a3aba60feea`。生产文件首部注明源路径、Apache-2.0 与本次修改点；测试文件同样注明，并保留 `@Expect` 与既有断言。

| 上游源 | 目标 | 主要改动 |
| --- | --- | --- |
| `src/internal/http2/frame_model.cj` | `src/core/src/http/h2/frame_model.cj` | 包名；`Http2Limits` 去掉写队列／push 组，仅保留本切片消费者用到的上限 |
| `src/internal/http2/frame_codec.cj` | `src/core/src/http/h2/frame_codec.cj` | 包名；删除 `writeHttp2Frame`；`Http2StreamBufferOwners` → `Http2ReceiveAdmission`／`Http2DataClaim` |
| `src/internal/http2/settings.cj` | `src/core/src/http/h2/settings.cj` | 包名；三时点注释显式化 |
| `src/internal/http2/hpack_core.cj` | `src/core/src/http/h2/hpack_core.cj` | 包名；`HpackException` 合并入此文件；静态表改为两张常量表（值不变） |
| `src/internal/http2/hpack_huffman.cj` | `src/core/src/http/h2/hpack_huffman.cj` | 包名；常量名与排版；算法不变 |
| `src/internal/http2/hpack_dynamic_table.cj` | `src/core/src/http/h2/hpack_dynamic_table.cj` | 包名 |
| `src/internal/http2/hpack_block.cj` | `src/core/src/http/h2/hpack_block.cj` | 包名 |
| `src/internal/http2/header_block.cj` | `src/core/src/http/h2/header_block.cj` | 包名 |
| `src/internal/http2/flow_control.cj` | `src/core/src/http/h2/flow_control.cj` | 包名；删除等待队列、`OperationContext`、宿主预算与阻塞预约；`Mutex`+`condition` → `Monitor` |
| `src/internal/http2/connection_state.cj`（及 `health_close.cj` 的 PING 编解码） | `src/core/src/http/h2/connection_state.cj` | 包名；合并 PING 编解码与 GOAWAY 重试证据类型；无 transport |
| `src/internal/http2/stream_lifecycle.cj`（及 `reader_loop.cj` 的终止广播类型） | `src/core/src/http/h2/stream_lifecycle.cj` | 包名；`Http2ReaderTerminationRegistry` → `Http2StreamTerminationRegistry`（去掉 reader 依赖） |
| `src/internal/http2/stream_reset.cj` | `src/core/src/http/h2/stream_reset.cj` | 包名；返回待发帧而非入队 |
| `src/internal/http2/goaway.cj` | `src/core/src/http/h2/goaway.cj` | 包名；返回待发帧；监听回调传 `Http2GoAwayRetryEvidence` |

### 断言映射（首轮 90 个用例，后续增量另计）

| 目标测试文件 | 上游测试 | 用例数 | 处理 |
| --- | --- | ---: | --- |
| `frame_model_test.cj` | `frame_model_test.cj` | 6 | 全保留；写队列上限断言改为主张本切片存在的上限 |
| `frame_codec_test.cj` | `frame_codec_test.cj` | 10 | 7 个原样；partial-write 用例改为字节精确＋可重解析；预算用例改到 `Http2ReceiveAdmission`，另加 claim 单次转移与部分帧释放 |
| `hpack_core_test.cj` | 同名 | 6 | 全保留（RFC 整数向量、截断／溢出、字符串所有权、静态表边界与逐项记账） |
| `hpack_huffman_test.cj` | 同名 | 5 | 全保留（RFC 向量、全 256 字节往返、EOS／填充、双向限额） |
| `hpack_dynamic_table_test.cj` | 同名 | 7 | 全保留（索引 62 语义、精确逐出、超大条目清表、容量收缩、敏感字段不入表） |
| `hpack_block_test.cj` | 同名 | 6 | 全保留（跨块共享动态表、RFC 编码字节、三种索引模式、表大小更新位置、上限失败） |
| `header_block_test.cj` | 同名 | 6 | 全保留（同流续帧顺序、无起始／错流／交错、填充与优先级开销剔除、PUSH_PROMISE、压缩块上限） |
| `settings_test.cj` | 同名 | 10 | 全保留 |
| `connection_state_test.cj` | 同名 | 8 | 全保留 |
| `stream_lifecycle_test.cj` | 同名 | 9 | 8 个原样；终止广播用例改名为 `connectionTerminationClosesAndUnregistersEveryActiveStream`，断言不变 |
| `stream_reset_test.cj` | 同名 | 5 | 上游 6 个中保留编解码、本地重置、对端重置、64 路并发竞态 4 个；ticket 状态改判返回的 RST／信用帧；服务端 body 唤醒与清理队列槽用例依赖被删的调度器／预算，随连接工作包重放；另加原因长度上限 |
| `flow_control_test.cj` | 同名 | 13 | 原 15 个中删除阻塞预约、取消截止与最少服务等待者 3 个（其机制已不在切片内）；保留 12 个信用、作用域、溢出与清理断言，另加 1 个预留上限用例 |
| `goaway_test.cj` | 同名 | 6 | 边界退休、收窄唤醒、本地 drain、竞态；无 GOAWAY 不 drain，伪造接收结果须拒绝且仍能开流 |
| `conformance_test.cj` | 同名 | 3 | 首帧和交错帧拒绝、延续边界、RST 与 GOAWAY 竞争后只终结一次并注销两种登记 |
| `deterministic_fuzz_test.cj` | 同名 | 4 | 固定默认种子及变异、限额；额外验证字段数超限不能覆盖后续压缩错误 |
| `termination_registry_test.cj` | `reader_loop_test.cj` | 1 | 终止监听器的容量、注销、并发胜序及迟到登记；不替代传输层生命周期 |

实际读循环、请求／响应映射、Push、服务端取消、健康关闭、写调度和观测依赖连接工作包。`http2_head_mapping_test.cj` 在连接上验证尾部必须结束流、不能含伪字段或成帧字段，以及超限字段写入的 HPACK 动态索引仍能被兄弟流引用。解码器只保留限额内的字段，超出后仍检查余下压缩表示和字节预算，不发布截断字段列表。

## 4. RFC 表许可

两张表是 IETF Code Components，依当前 IETF Trust Legal Provisions §4.c 以 Revised BSD 授权，§4.e 要求随附许可正文，§4.d 请求署名。

- 许可正文、署名与逐项校验记录：[`third_party/rfc7541/LICENSE`](../../third_party/rfc7541/LICENSE)
- 第三方声明条目：[`THIRD_PARTY_NOTICES.md`](../../THIRD_PARTY_NOTICES.md) 的 “RFC 7541 tables”
- 覆盖范围：仅 `HpackStaticNames`／`HpackStaticValues`／`HpackHuffmanCodes`／`HpackHuffmanLengths` 四张表；同文件其余代码为 Apache-2.0
- 落表前的校验结果：Appendix B 257 行（0–255 加 EOS）、Appendix A 61 行，与 RFC 文本逐项比对零差异

## 5. 可复跑证据入口

```bash
mkdir -p -m 700 "$HOME/.cache/agent-tmp"
out=$(mktemp -d "$HOME/.cache/agent-tmp/oros-h2.XXXXXXXX")
rmdir "$out"                      # 脚本要求目标尚不存在
bash tests/supplemental/h2-slice-replay.sh "$out"
```

脚本在 `$out` 内建一个只含 `src/core/src/http/h2` 加一行父包 stub 的 CJPM 工程，运行该包测试，再重新抓取 RFC 7541 文本并逐项比对两张表。任一步失败即非零退出。步骤 1–2 离线，步骤 3 需要网络。

指定 SDK（本切片已用此版本验证）：`$HOME/.codex/scripts/codex_cangjie_env --sdk-root "$HOME/cangjie_sdk/main/linux_x64/vanilla/20261126" -- bash -c '…'`，Cangjie `1.3.0-alpha.20261126001016`。

首轮结果：`TOTAL 90, PASSED 90`，RFC 表零差异。此结果只证明该轮切片的线格式、HPACK、SETTINGS、非阻塞流控与流／连接状态机断言成立。

## 6. 连接子包设计（设计评审放行；实现与验收另判）

非作者实施评审放行 §6.7 的写者先行切片及其后基于相同契约的 h2c 连接；四项原未决决策见 §6.8。放行只准进入实现。`internal package oros.http.h2` 保持纯协议状态；连接装配在 `src/core/src/http/http2*.cj`，不新建运行时、网络宿主或 Transport SPI。

### 6.1 包依赖图

```
oros.http.h2                      (internal, 无 I/O)
  ├─ frame_model  frame_codec  settings  header_block
  ├─ hpack_core  hpack_huffman  hpack_dynamic_table  hpack_block
  ├─ flow_control (非阻塞信用记账)   stream_lifecycle  connection_state
  └─ ← 仅暴露：帧、HPACK、SETTINGS 快照、信用操作、状态机

oros.http  (父包，连接层)  → import internal oros.http.h2
  ├─ http2_write_scheduler.cj   写侧：有界多生产者、单写照者、控制优先级、票据
  ├─ http2_reader.cj            读侧：单读者、增量解析、派发、终止广播
  ├─ http2_admission.cj         DATA 接收准入实现（Http2ReceiveAdmission）
  ├─ http2_exchange.cj          请求/响应映射、RST/GOAWAY 生命周期
  └─ http2_client.cj / http2_server.cj   薄装配：HttpDuplex / TcpConnection 进出
```

连接层留在 `oros.http` 内、不另建 `oros.http.h2.connection` 子包。这一点已用当前 SDK 实测确认，不是推断：建 `probe.http` → `internal package probe.http.h2` → `internal package probe.http.h2.connection` 三层后，祖父包导入孙包得到
`error: package 'probe.http.h2.connection' is 'internal' which cannot be imported by same module package 'probe.http'`。
理由：`internal package` 只对**直接父包**可见，`oros.http.h2.connection` 的直接父包是 `h2`，父包反而无法导入；而把连接层放进 `h2` 会让它导入 `oros.io`，破掉"协议零 I/O"。这也与既有 HTTP/1.1 连接装配同在 `oros.http`、以及 `wirestack-interfaces` §1 "帧和连接状态默认与所属包同包组织"一致。

硬约束（与 §1 一致，新增三条）：

1. `oros.http.h2` 保持零 I/O、零等待；阻塞只允许出现在父包的 `http2_*.cj`。
2. 连接层不导入 `oros.net`、`std.net`、`oros.tls`，只接 `DirectReader`／`DirectWriter`／`DirectResource`（`oros.io` 公开能力）。不新增 transport SPI：直接使用这三个既有公开能力。
3. 父包的 `http2_*.cj` 负责连接装配、调度与路由，帧解析和协议状态机留在 `oros.http.h2`。

### 6.2 写调度／接纳／退役 state machine

写调度器（`writer`）四态：`Open → Closing → Closed`，任一态可经 `Abort → Failed`。

| 迁移 | 触发 | 约束 |
| --- | --- | --- |
| `Open → Closing` | 调用方 `close()` | 停止新票据接纳；已在队列的项继续写 |
| `Closing → Closed` | 队列空且当前写完成 | 只有此时允许 `finishTransport` |
| `* → Failed` | abort、传输写错误、控制批次丢失连续性 | 清空队列、失败所有票据、终止传输一次 |

接纳（`admission`）与写调度的分离：

- 队列按**项数**与**字节**双上限（`maxPendingWrites`／`maxPendingWriteBytes`）预留成功后，序列化才允许分配；预留失败返回"满"而不是隐式排队。
- 控制帧优先于 DATA，但连续控制突发有上限（≥8 后必须让位一条 DATA），DATA 队列按流轮转，防止单流饿死；控制批次（HEADERS + CONTINUATION）一旦接纳即不可撤回，必须整批连续上线。
- DATA 票据必须绑定一个已预留的发送许可；写者在第一个字节前才消费信用（`beginSend`），因此缩窗只会暂停而不会提前扣账。

退役（`retirement`）分四个可区分事件，任何实现都不得合并：

1. 帧已交给传输（`Written`）；
2. 传输确认（`finishTransport` 返回，传输只关一次）；
3. 票据观测者已唤醒（`whenTerminal` 回调在锁外执行）；
4. 流槽／连接额度的实际归还。

取消只允许在"仍在队列"阶段成功；已开始写的票据不能被撤回，只报告失败或完成。传输写失败时，队列与在写票据同时失败，且后续 `wait` 不再等待。

### 6.3 读循环与连接状态

- 单连接**唯一**读者：`claimReader` 只成功一次；第二次调用直接抛错而不是起第二个线程。
- 读侧按字节增量喂解析器，一条 `read` 可以跨任意帧边界；客户端 PREFACE 与首个 SETTINGS 可以由同一次读提供。
- 每帧交给唯一的处理器；处理器的异常转换为连接级终止，已注册的流全部收到一次终止；不得为每条流起独立读者。
- EOF、读错误、非法进度（`count <= 0` 或 `count > destination.size`）都终止连接并唤醒全部终止监听者一次。

### 6.4 `h2c` 明文互操作（无 TLS、无 ALPN）

- 客户端在 `DirectWriter` 上先写 `PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n` 与初始 SETTINGS，然后才允许写首帧。
- 服务端先消费 24 字节 preface（可分段）、校验，再接收首帧；首帧必须是**非 ACK** 的 SETTINGS，否则连接级 `PROTOCOL_ERROR`。
- 不做 h2c `Upgrade`、不做 prior-knowledge 协商外的任何降级；没有 h2c 前置条件时父包不得把连接当 HTTP/2。
- ALPN、TLS、连接池、push 交付**不在**本子包范围。

### 6.5 Linux 独立对端断言设计

三条独立对端，全部只读本仓 `src/core/` + `src/platforms/linux/` 构建产物，不依赖 Wirestack：

1. **Python `h2`（4.4.1，本机已具备）驱动 Oros 服务端**：建立 TCP，发送 preface + SETTINGS，开两条流（不同 `:path`），断言两次响应、HPACK 动态表跨流复用被正确解码、`WINDOW_UPDATE` 只在消费后返回、一条流 `RST_STREAM` 不影响另一条。
2. **Oros 客户端驱动 Python `h2` 服务端**：断言请求头合法（伪首部顺序、`:authority`）、DATA 帧长不超过对端 `SETTINGS_MAX_FRAME_SIZE`、连接窗口与流窗口同时约束（故意把对端窗口调到很小，验证暂停而不是超发）。
3. **Oros 客户端 ↔ Oros 服务端（`examples/h2_loopback`）**：同机回环，两流交错 + 一条流本地取消 + GOAWAY 收尾；断言 `RST_STREAM` 与 `GOAWAY` 的实际字节、流号奇偶与单调、连接只被关闭一次。

服务端方向用真实 `LinuxNetworkEngine` + `LinuxStreamEngine`；脚本需要 `python3` 与 `h2` 包，缺失时明确跳过而不是伪造通过。断言只看可观察字节、流号、帧序和计数，不看内部字段。

### 6.6 原阻塞／取消／推送断言的处理

上一子包为保持"纯协议、无等待"删掉了 3 个流控等待用例与 2 个重置调度用例。它们**不被删除**，而是按归属重新落位：

| 原断言 | 新归属 | 断言对象 |
| --- | --- | --- |
| `settingsShrinkPausesReservedDataAndCancellationReleasesIt` | 连接层 许可等待 | 缩窗后阻塞、取消后 `Cancelled` 且许可只归还一次 |
| `streamWindowUpdateWakesAReservedPermitAfterSettingsShrink` | 同上 | 阻塞中的许可被 `WINDOW_UPDATE` 唤醒并发送 |
| `leastRecentlyServedStreamsReceiveCreditBeforeThePreviousOwner` | 同上 | 100 个等待者的公平顺序 |
| `resetWakesBlockedServerBodyWithoutClosingConnection` | 连接层 交换层 | 对端 RST 唤醒被阻塞的请求体，连接仍可用 |
| `cleanupResetUsesReservedQueueSlotAndRetriesDeferredCredit` | 连接层 写调度 | 清理票据用保留槽，信用延后重试 |
| push：`client_push_ownership_test`（4）与 `server_push_lifecycle_test`（7） | 后续 push 子包 | 原样重放，不并入连接子包 |

连接子包验收时这些用例必须真实通过；只改注释或降低断言不算关闭。

### 6.7 可单列的纯写调度子切片

若评审希望更早放行，`writer` 可以独立成第一个提交：它只依赖 `DirectWriter` 与 `Http2Frame`，不依赖读循环、映射或 push。验收为该文件的 17 个上游用例（`controlPrecedesDataAndPartialWritesDrainGracefully` … `aggregateManagedBytesIncludeControlReserveAndSlowWriters`）加一条"仅用 `DirectWriter` 的脚本化传输"夹具。此切片单独成立时不宣告任何连接能力。

### 6.8 非作者设计评审裁决

1. 调用方明确给出拥有连接的任务作用域；受管读写任务分别阻塞，作用域退出须等实际退役。读循环不得依赖某个逻辑流的调用方持续调用 read。
2. 每连接一个专用 writer，由队列通知推动，不靠用户 flush；失败终止只关闭一次。在外部可观察到票据终值前归还对应槽及额度。
3. 状态机／线格式的 `Http2Limits` 保持纯协议含义；队列条数、字节、控制保留量与 push 限额独立为 `Http2ConnectionLimits`。
4. DATA 准入账本属 HTTP 连接层；协议流控信用、逻辑流资源、待写载荷与底层 TCP 宿主的额度分别记账，不反向依赖 `oros.net`。先以 17 个调度用例验证写者，再验 §6.5 的双向真实对端。

## 7. 真实未解决项

- **已接入 h2c 客户端：** `src/core/src/http/http2_{connection,reader,exchange,write_scheduler}.cj`。独立 `tests/consumer/interop/h2_interop.py` 使用 hyper-h2，不改其 SETTINGS。一个真实 TCP 上发送三个 GET；服务器反序发头、交错发带 padding 的二进制 DATA、中间复位一个流；消费方逐字节比较另两流，服务器观察 SETTINGS ACK 与正常 GOAWAY。`Http2Connection.awaitReady` 在应用 peer settings 并将 ACK 入队后唤醒。
- **第四流与终结竞争：** [同源输入](../../evidence/wirestack/wirestack-d011-h2-retirement/inputs.sha256)和[独立对端](../../evidence/wirestack/wirestack-d011-h2-retirement/h2.txt)。对端收到第 7 流前扣住 1／5 的 `END_STREAM`；3 的 RST 已由客户端观察，1／5 的 reader 与 7 的请求共同使用同一 TCP。逐字节比对三个成功响应，最终客户端 GOAWAY `last_stream_id=0`。[`oros.http` 205 项](../../evidence/wirestack/wirestack-d011-h2-retirement/unit-cases.txt)含重复 graceful 的取消／到期、原错误重抛与 abort 拒绝后重试。调度器不再以「已认领」作为「真实 close 已返回」，不把逻辑流失败当成 TCP 销毁证据。
- **规范修正：** [RFC 9113 §6.5.2](https://www.rfc-editor.org/rfc/rfc9113#section-6.5.2) 允许服务端发送 `SETTINGS_ENABLE_PUSH=0`，禁止发送 `1`。上游 `serverEnablePushSettingIsRejectedInBothDirections` 拒绝两者，导致真实服务端在打开第一个流前被拒。目标 `serverMayDisablePushButCannotEnableItInEitherDirection` 保留双向拒绝 `1` 的断言，并验证 `0` 正常生效；默认服务端仍不发送这一项。
- **显式 h2 TLS 客户端：** `oros.http.secure.Http2TlsConnector` 只接受 `["h2"]`，验证来源身份及协商结果后才移交尚未发前言的连接；不存在降级到 HTTP/1.1 或 h2c 的分支。[独立 TLS 1.2／1.3 对端](../../evidence/wirestack/wirestack-d011-h2-tls/https.txt)在同一连接复位 1、完成 3，校验二进制响应、SETTINGS ACK 与 GOAWAY。未共享 ALPN、缺 ALPN、错根、错名均拒绝；与[源码和链接清单](../../evidence/wirestack/wirestack-d011-h2-tls/inputs.sha256)对应。
- **双向 H2：** `Http2Connection.acceptRequest` 只交付已经验证头部的流；`sendResponseHead` 在本连接检查逻辑流所有者、接纳与最终头终态。控制帧批次被调度器接纳后 HPACK 才提交编码表变更。[独立 hyper-h2 客户端](../../evidence/wirestack/wirestack-d011-h2-server/h2.txt)向 Oros 服务端发 1／3，观察 103、最终 200、二进制正文、RST；同一连接随后完成 5，GOAWAY 最后已处理流为 5。服务端另可用 `acceptHttp2Tls` 接管已接受的 `HttpDuplex`：[TLS 1.2 与 1.3 双向认证记录](../../evidence/wirestack/wirestack-d011-mutual-tls/https.txt)。
- **接纳与发送不是同一事实。** 本地 HEADERS 发布前若 HPACK 或队列拒绝，撤回逻辑视图、注册和 flow 额度，已领取的流 ID 不再使用。[真实单额度连接](../../evidence/wirestack/wirestack-d011-stream-progress/h2.txt)只看到第 3 流。空 DATA 的 `END_STREAM` 则需要写票据确认；在只写出第一个帧字节的窗口，流不能报告已结束，调用方停止等待不使其再次发帧。
- **DATA 进度只计本帧载荷。** 尚未被写者领取时，停止可撤回排队的 DATA。领取后等真实写入完结；不能因停止等待就报零。底层短写失败时保留原因和 native status，从已核验前缀扣除 9 字节帧头。取消与部分写失败同现时，传输失败为主因、停止为附因；完整写出后观察到取消则报告完整载荷，不声称对端已收到。[写入定向证据](../../evidence/wirestack/wirestack-d011-data-progress/unit-cases.txt)。
- **关闭和未读正文。** 双方 END 归还逻辑流槽；未读字节单独持有连接窗口，不因拿到后继流而丢失或提前退款。提前关闭走连接的 RST、排队撤回和窗口归还路径。依 [RFC 9113 §5.1 的 `closed` 分支](https://www.rfc-editor.org/rfc/rfc9113.html#section-5.1)，本端发送 RST 时在途的 DATA 要计入连接窗口，HEADERS 仍更新 HPACK；可对所有 closed 流这样做。它不同于 idle／reserved(remote) 收到 DATA。每个发起方向的最高已发布 ID 受连接锁保护；[§5.1.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-5.1.1)规定更低的已跳过 ID 隐式关闭，未发布更大 ID 之前不能据此提前忽略。已关闭流不需要无界墓碑集。[独立对端与精确字节](../../evidence/wirestack/wirestack-d011-ended-body/h2.txt)。
- **零发送窗口：** 逻辑流 writer 等 `WINDOW_UPDATE` 时沿用该调用的绝对预算和取消通知，不占物理写者。已排队但因缩窗不能提交、且尚未发出任何字节的票据由原生产者重新预留；短写只报告实际前缀。[真实对端](../../evidence/wirestack/wirestack-d011-send-window/h2.txt)先收到兄弟 DATA 与 PING ACK，再授信并精确收到 `2+1`。原先按最近授信次序的[三流回归](../../evidence/wirestack/wirestack-d011-send-window/unit-cases.txt)并非长期公平证据。
- **缩窗、迟到唤醒与公平。** [NT 独立复审](../../evidence/wirestack/wirestack-d011-h2-flow-cutoff-nt/review.txt)确认父包恢复单一等待归属；暂授不会先行记入公平顺序。期限已生效但其通知仍被挡住时，WINDOW_UPDATE 或流退役均不掩盖 `TimedOut(0)`。同轮以只退款一次的原许可、一个真实 WINDOW_UPDATE 恢复恰好一字节、以及一次连接授信向 100 条兄弟流发放两字节核对旧行为；这不等于长运行或跨连接额度取证。
- **未签收：** 连接池、push 交付、持续百流竞争、连接和逻辑流的完整退役与长期资源趋势。
- **DATA 准入只有接口。** `Http2ReceiveAdmission` 的宿主实现（归属账本、按流归属、与连接资源限额对齐）由父包装配时提供；切片只证明契约与解析侧调用顺序。
- **`Http2Limits` 是有意收窄的子集。** 写队列与 push 相关上限随对应能力一起进入，避免本切片引入无消费者的策略值。
- **`std.sync.Monitor` 在当前 SDK 上标记为 deprecated。** 切片沿用 Oros 既有代码（`src/core/src/io`、`src/core/src/concurrent`、`src/core/src/http`）的同一种写法以保持仓库一致，产生的 warning 与既有代码相同；迁移到 `Condition` 是全库范围的决定，不在本切片内单独改。
- **未迁移测试文件的断言没有改为“已通过”。** 上表列出的连接、映射、push、调度、health close 用例仍需在连接工作包逐项重放，不能以本切片的 90 个用例替代。
- **`docs/oros/wirestack-matrix.md` 的 `5 · H2FRAME / HPACK` 行仍按未完成记账。** 本页只登记实现与断言，不修改矩阵判定或发布范围。
