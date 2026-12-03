# IOCore：托管 I/O 正式源码审查

基线 `9e62e2ab5e67e83ae3db9335ee2a92402130d763`。范围为 `core/src/io/` 除 `engine.cj`、`engine_test.cj`、`contracts.cj` 的 27 个文件，下表均按基线全文检查，无所属文件未读范围。仅对跨边界义务取用其它文件的相关片段，不宣称复核整个依赖、CI、发布制品或其它平台。没有执行测试、编译、基准、负编译或 Daily；以下为源码证据。补丁是共享 local 草稿，不代表实现或测试通过。

## 确证问题（高置信）

1. **P1｜缓冲写关闭误把排空错误当作终结封存，之后不能 abort 自有下层。** `async_buffered_writer.cj:400–418,447–454,657–664,689–707` → `composition.cj:253–262,300–303,329–349` → `composite_resource.cj:271–275,287–319`。`drainOnly` 成功提交本层 `xy` 后，下层 `flush` 抛 `Other(0)`；`flushLower` 调 `call.failure` 将**整个 close** `sealed=true`。外层进入拥有的下层 close；若下层 close 依契约等待其在途动作，外层 `abort()` 的 `escalate` 因 sealed 不传播下层 abort，资源可能一直等待；同时原传 `flushLower(call,0)` 丢掉已下交 2 字节（顶层 0 正确，排空原因中的层进度应是 2）。最小反例：`AsyncBufferedWriter(AsyncWriter & AsyncFlusher & AsyncResource, capacity:4, leaveOpen:false)`，先写 `xy`，随后 lower.flush 失败且 lower.close 的真正释放由事件控制；观察 lower.close 已开始后从同一作用域发 `writer.abort()`，不能只等 close 原错误。验收：下层 abort 收到恰一次，两个句柄均不早于受控释放；close 仍为 Other(0)，首原因保留本层 2 和原 lower flush 身份；abort 不复用旧排空异常。修复：公共 flush/seek 继续在各自入口封存；终结 flush 仅构造本层错误，由 `finishTerminal.failedDrain` 记首错并禁止后续排空，不封存整次终结。补丁 分区记录 `IOCore-terminal.patch`。
2. **P1｜托管组合 close 在承诺清理前读取外部时钟，例外跳过释放。** `composite_resource.cj:217–238,249–262` → `contracts.cj:119–124` (`clock.now()` 既查域又读时刻)，实际 `CompositeCall.attach` 又在 `composition.cj:167–189` 读；注册后时钟出错还提前 `retire()`，而 `core/src/concurrent/scope.cj:147–167,226–229` 用同一张票确保 continuation 可安全注册/退役。合法消费者可实现 `Clock` 和 `AsyncWriter & AsyncResource`，提供同域 deadline，然后在 wrapper 构造与排入 `x` 后令 now 抛出原始 `IllegalStateException`。`Async/DirectBufferedReader/Writer` 与 Async/Direct UTF 包装层均经该入口；首 close 同步抛出，wrapper 未 Closed、下层未释放；关闭中 join 与已 Closed 重复 close 也会无条件再次读 now。违反异步 §8.3/8.5；原生宿主专章的域快照、安装失败顺序也提供对照。验收：外域 deadline 同步拒绝零读取零释放；正确域 now 重入空写应见 Closed，now 抛出的原对象在自有下层结束后才可见，禁排空、释放一次，重复 close 不再读时钟。修复：在资源建立时捕获稳定域（链式时钟递归覆盖全成员）；时刻查询/回调安装置于终结栓锁及登记之后；终结安装失败保留票直到真正释放，普通数据路径仍及时退票。补丁 分区记录 `IOCore-terminal.patch`。构造从原无时间采样改为读取一次可注入 clock 来捕获域；`Clock` 无独立域属性，公开 API 不扩展。系统 real pipe 是另外的状态机，不将该已证缺陷自动外推。
3. **P2｜缓冲写半关闭覆盖已经锁存的外层取消。** 基线 `async_buffered_writer.cj:296–323,582–607`。先在下层启动 `shutdownWrite` 并锁存其独立成功，暂留真正退役未发生；对外层 Async Operation `requestCancel()`；下层随后才让 `.await()` 返回成功。外层执行 `endWrite()` 后紧接无条件 `call.seal()`，返回成功而不是已胜出的 `Cancelled(0)`，写方向虽正确终止。与 seek 的子调用专用胜负委托不同（异步 §5.2/§8.2），本层半关闭须裁决自身停止、下层副作用不回滚。验收：受控子退役前未完成，退役后 Cancelled(0)，外层 `isClosed=false` 且写 `Closed(0)`/pending=0。修复：结束方向后用 `CompositeCall.commit` 仲裁而非 `seal`；补丁 分区记录 `IOCore-half-close.patch`。
4. **P2｜同步文本裸 CR 将下行数据提前消费/报错，错误进度与 Faulted 不可靠。** `utf8.cj:54–117,131–158,164–209`。`Utf8Reader(BytesReader(ByteView([0x61,0x0d,0xff])))` 的第一次 `readLine(maxBytes:8)` 当前解码第三字节并当次 InvalidData；应先 `Some("a")`、底层 position=2，下一次 `readRune` 才 `InvalidData(1)`。即使第三字节合法，原实现也把底层 cursor 越过非 LF，再在包装器暂存，违反同步 §8.4 的只 peek。输入 `a` 后接无效字节时 `readLine` 只报最后一枚 rune 的 1 而不是本次消费的 2；下层 `readByte()` 失败沿 `take()` 直接逃出，不进 Faulted；后续格式错误的 Faulted 本身也不携带首错（§4.5、§8.8）。验收：断言精确 cursor/累计消费、首个 Faulted 原因引用；可加按首次读取报 I/O 错并计数的自定义 BufferedRead（只触底一次）。修复：只 peek CR 后第一字节且有 LF 才 consume；统一以本次调用持有进度和首 IOException；四字节 scratch 避免原来每 rune 创建 ByteBuffer + snapshot。见 分区记录 `IOCore-sync-utf8.patch`。
5. **P2｜同步 UTF 文本输入能力与 String 表示边界缺口。** `utf8.cj:26–35,131–132,164–165,194–220`。规范 §8.1/§8.10 的 `Utf8Reader(BufferedReader(LimitedReader(...)))` 无法编译：`BufferedReader` 只实现 `BufferedRead`，构造却要求额外 marker `ByteSource`；`readToEnd(maxBytes:Int64(UInt32.Max)+1)` 也不在源前拒绝，短输入即成功，而同一基线异步 `requireTextLimit` 已按 String 限额拒绝（§8.11）。验收：裸 Reader 经该组合可读；过大 maxBytes 同步 IllegalArgumentException，底层未读且下一次合法读取仍可成功。修复：文本构造依赖 `BufferedRead`；复用已用 String 限额 helper。补丁 分区记录 `IOCore-sync-utf8.patch`；构造签名改宽，存量源码正常调用方式不变，目标 SDK/ABI 未实测。没有 Cangjie LSP server。
6. **P2｜同步 Utf8Writer 的公开调用边界与关闭清理不符。** `utf8_writer.cj:39–63,73–76,102–114`。两次真实写：`writeLine("é")` 正文接受 2 字节，sink 仅对 LF 抛 Other(0)，实际返回 Other(0), 应 Other(2)。下层显式 flush 抛 Other(5) 时顶层错误错误地计 5、且 writer 仍接收新文本；应顶层 0、原下层进度在 cause、写层 Faulted。自有 sink 的 flush 抛程序错误时 close 甚至未置 Closed 和未调用 child.close；宽泛 `catch Exception` 后继续清理不能改写首原对象（同步 §4.5/§8.9）。验收：模拟以上 3 条，读出准确进度、Faulted、同一程序错误引用、自有 close 一次且重复 close 成功。修复：正文/LF 累计，层化显式 flush，仿 BufferedWriter 以原对象保留异常、于必要释放之后观察。补丁同上。
7. **P2｜同步全段工具公开形状和上界/所有权截断。** `tools.cj:50–78,86–128`。§7.4、§7.5 的默认 `copy(from,to)` 与 `remaining(from)` 缺失（`copy(buffer:...,from:...,to:...)` 已有）。正常 `BytesReader`/`MemoryStream` 组合即遇到接口缺口；readToEnd 在每个成功结尾 `out.toArray()` 再复制返回结果，不符合 §7.3，增加峰值与分配失败路径。极大正常流的 copy 没在累计量接近 Int64.Max 前缩读也不在达到上界后停止，可能在多读后才失去正确计数；readToEnd 到 Max 仍走 `remaining+1`（§7.6，上界源码反例不要求多 EiB 实测）。验收：默认 copy 在已接受 abc 的源/目标分段失效保存 `pending=de,read=5,written=3`；remaining 不改动游标，越尾游标也不回退；边界算术对 Max−1 仅发一字节，请求空间 Max 时零 I/O，现有 async helper 内部边界测试覆盖同一共享算术；readToEnd 直接转移 storage。修复 分区记录 `IOCore-sync-tools.patch`，保留既有具名 API。

## 逐文件已读覆盖和关键不变量

下列路径均相对于 `core/src/io`。每项行号为初始 HEAD。

| 文件与范围 | 核查不变量、现有断言/缺口 |
|---|---|
| `async_buffered_reader.cj:1–462` | 容量一次，有数据优先；预读取普通 n/E 延迟一次；超时/取消保留前缀而本层 0；大缓冲直读不覆盖子已提交成功；seek 成功清 cache，失败保留；近层 close 只收自有输入。`consumer/src/async_buffers.cj` 有按缓存和 prefill stop 的断言，统一终结入口缺第 2 项。 |
| `async_buffered_writer.cj:1–787` | 旧 pending 只删除已接受前缀；小写 O(n)、大块直通；flush 归当前层/seek 归零；pending/物理位置减法判界；终结所有权、半关闭与资源 Closed 分离；消费断言正常半关闭、seek flush 错、外层 no-drain、正常 nested close，未覆盖 I/O 排空错后 owned close 再升级、下层已提交半关闭时外层取消。第 1–3 项。 |
| `async_reader_combinators.cj:1–222` | 引用数组克隆；Chain 首正常 EOF 推进、失败不跳；内层 clock footprint 传递每一参与者；Limited 共享数组描述符切前缀、成功/失败均扣精确量、零限额非空仍受停止检查；不接管下层关闭。动态域扫描用于普通数据，终结 snapshot 见第 2 项。 |
| `async_tools.cj:1–364` | exact/all 短操作只传后缀；两端 deadline 域先验证；readToEnd/copy 预留表示空间；copy 读完写尽才再读，失败 pending 独立于外部工作区，默认工作区持有到结果释放；remaining 不 seek。`composition_test.cj` 断言 Max 上界；异步工具独占是调用者协议（§4.7），未误报无跨调用租约。 |
| `async_utf8.cj:1–584` | 四字节 scratch 严格 continuation，CR 仅窥第一字节，peek/consume 分开且在层内占读槽；限制在源前校验；迭代正常首次 None sticky；所有权，双模型共享解码。`consumer/src/async_text.cj` 有严格解码、原 Faulted cause、限额、管道 EOF/CRLF；异步终结受第 2 项。 |
| `async_utf8_writer.cj:1–435` | 字符串共享编码、Rune 复用四字节；正文和 LF 同一调用累计；零进度取消/Busy 与 Faulted 区别；下层 flush 进度不归本层；所有权和半关闭。相关边缘见待核，不与同步路径混淆。 |
| `buffered_reader.cj:1–204` | cache n/E，EOF/空数组，直接读、大/小路，缓存内游标，关闭先丢本层、借用下层不倒退；`consumer/src/sync_buffered_reader.cj` 为发布断言索引。需要被同步 UTF 构造实际接纳，第 5 项。 |
| `buffered_writer.cj:1–268` | pending 保存及分层进度、Seekable 空间、程序错误优先的 close、flush/close 继续清理；`consumer/src/sync_buffered_writer.cj` 为相关断言索引。同步大写遇违规下层 0 的口径见待核。 |
| `byte_queue.cj:1–139` | head/count 与环片段，reserve/追加查总量，几何增长，take 只在 head=0 且占满时转移，否则 FIFO 快照；peek 连续，consume 不跨尾。 |
| `byte_queue_io.cj:1–161` | 两个外观共享单槽实现，数据操作与容量/size 原子查询分离，空操作既不拿槽也不触碰数据；`immediate_io_test.cj` 有 Busy/空请求/再接纳断言。 |
| `bytes_reader.cj:1–84` | O(1) 分享 ByteView；readAt 不改 cursor；seek 减法判界、超末尾空；读复制用 ByteView.copyTo 的共享区重叠语义；`examples/sync` 有 seek/EOF。 |
| `completion_storage.cj:1–14` | 生产 prepare 无故意拒绝；qualification hook 为编译期 false。引擎如何消化 prepare 失败由父分区，未拿生产 no-op 假装覆盖注入。 |
| `composite_resource.cj:1–366` | 普通单槽，首次 terminal 所有权，重复 close/abort 不改变正式策略；禁止排空与必要释放分离；程序错误优先/首因去重；第 1–2 项，复杂异常边缘见待核。 |
| `composition.cj:1–450` | `CompositeCall` 管本层通知与跨层 stop/authority offer；组内通知等待取消；丢借用在 Operation 完成前归还；child close/abort 冲突分视图；第 1–2 项。 |
| `composition_test.cj:1–263` | 真实 provider 宿主契约替身固定在 claim 前验证跨 stop sink 通知的四变体；终结共享错误同一对象只计一次；已有上界 helper 与拥有者 join 超时证据，不覆盖第 1–2 项。 |
| `immediate_io.cj:1–67` | 立即 CAS，不派任务；checkClock 与 pre-stop；操作完成后 no saved borrow；range 和空工作顺序。 |
| `immediate_io_test.cj:1–49` | 固定持槽；Async Busy 立即、Direct Busy、拒绝不改目的数组、容量与大小查询/空量不争槽，再次接纳 FIFO 字节。 |
| `memory_readers.cj:1–94` | Async/Direct 同 BytesReader 和单槽，At/seek/consume 静态参数守卫；立即内存无挂起时允许无 scope。 |
| `memory_stream.cj:1–215` | 独有字节、扩容保留内容、越尾补零、缩短不动 cursor、readAt/writeAt 不移动共享游标，视图与写路径 copyTo 自别名；`examples/sync` 断言洞、截断、容量、take 与 clone。 |
| `memory_stream_io.cj:1–203` | 管理、read/write 与 At 同槽；容量快照不争；空 read/write 不接纳；构造快照、borrow 派到同一同步实现。 |
| `pipe.cj:1–131` | 两套公有工厂固定 SystemClock，端点能力按方向，Direct 对相同 Operation 结算；不把内存 pipe 当 OS pipe。 |
| `pipe_state.cj:1–1261` | 单门环索引/容量；每方向单普通槽；进展与发布在同一门；暂空等待、有序结束排尽再 EOF、异常弃数据/BrokenPipe；peek 不让生产者覆盖未消费区；停止源在门外注销、作用域登记；§7 和 §8 的反常钟读/分配喉部见待核。 |
| `pipe_test.cj:1–198` | 注入钟固定窗口：Async/Direct pending read 超时后 sentinel 不动且重入可用；真实 ring backpressure 后队列 cdef、正常半关闭，close 停在途借用写且不丢已承诺数据。 |
| `reader_combinators.cj:1–85` | Chain 只在正常 EOF 前进，引用数组克隆；Limited 共享 bounded target 对成功或错误前缀扣余量；不绑定资源终结。 |
| `tools.cj:1–128` | 短读/短写循环与失败前缀，源部分失败不自动转发；第 7 项，上界、默认入口及 O(n) 末尾重复复制。 |
| `utf8.cj:1–257` | 同步语义与异步对照；严格 rune、BOM 保留、序列限额/迭代；裸 CR、Faulted、累计进度、下层能力与前置边界第 4–5 项。 |
| `utf8_writer.cj:1–116` | 固定四字节 scratch，原字符串 view，无 pending；正文/LF、flush 层进度及异常关闭第 6 项。 |

## 跨包证据链与九维结论

- 同步消费者 → `Utf8Reader`/`BufferedReader`/`LimitedReader` → `oros.bytes.ByteView`、`ByteBuffer`，层缓存为状态所有者；外部 oracle 是 cursor、末端保留数据、Faulted 引用与 String 上限。`examples/sync/src/main.cj` 原断言只测合法 CR 后 `b`，不能区分真正未消费与已消费后暂存，也只看格式 Faulted kind 不看原原因。
- Async/Direct 包装器或 tools → `CompositeResource/CompositeCall` → `oros.concurrent.TaskScope.registerIORetirement/continueIO` 与 `oros.time.Clock.now/scheduleWake` → 子 Operation/ProviderEngine → 原权威 stop offer、publish 与 retirement → 外部 Operation `await/isCompleted`。数据路径持续等待 child；第 1–3 项发生于外层 terminal 仲裁，不是 leaf authority/文件 wake 分类。手写 provider 夹具足以证明 `_offer` 时序，但不代替 Linux/OS pipe 的同源码外部验收。
- 纯存储消费者 → `Async/DirectByteQueue`、MemoryStream、BytesReader → `ImmediateSlot` → 同步状态/ByteView；借用仅到内联结算。内存 pipe 消费者 → 固定 clock pair → `PipeState`/Coordinator → ring/会话 → 双模型的 EOF/BrokenPipe/Busy/Timeout；与 Linux native stream 分开，不把内存测试当 FFI、native 或 shared mixed ledger 证据。
- 功能/公开 API：有第 4–7 项；架构仍为纯 managed I/O 单向依赖 bytes/concurrent/time，未见额外反向包依赖；并发/生命周期见第 1–3 项；异常/取消见第 1–4、6 项；FFI 在本归属无直接 native 调用，委托权威仅跨包对照；溢出和复杂度见第 5、7 项及同步文本每 rune 分配；测试上述断言未执行；发布只索引 `TRACEABILITY.md:90–96` 和 actual 本地示例断言，不能沿用历史签收或授予另一 SDK/资源种类资格。

## 尚未证实、不能计作通过

- Pipe 测试可注入任意时钟，公开工厂仅 SystemClock（异步 §7.1）。`pipe_state.cj:397–410,471–495,657–688,842–954` 会在拿普通槽前装信号（close 在终结意图前）、锁下读取时刻；若私有注入钟/分配或 wake 清理抛 Java 式异常，可能原始请求终结或 registration 泄漏（例如 `term.state=1` 后 `admissionStop` 抛，未加入等待者）。未证明公开固定 SystemClock 的通常参数能触发；建议专门核实 terminal setup 抛 Error、第一原因锁存与纯管道必要清理，不把测试私有 fake 路径当公开缺陷。`driveInline:998–1024` 需确认 `TaskScope` 是否存在正常调用使登记拒绝并同时剩对端 pending（代码会等待两方向，且 terminal 已完成时可能重循环）。
- 进一步核验 `CompositeCall.detachSignals:193–197` 的外部 `WakeToken.cancelWake()` 抛时 `CompositeResource.finishTerminal` 是否需要单独处理：现路径会跳 `closed/term.finish`。`WakeToken` 没声明 throws/只定义注销职责，是否允许钟在完成阶段给出 exception 须按最终公开契约定性；不与已确认 now failure 混为一谈。
- Async UTF writer 真实下层半关闭成功后 `dirty` 不清，close 可能多发一次 flush（`async_utf8_writer.cj:208–216,353–361,380–435`）；如果下层严格按 Finished flush no-op 则结果可能不可区分，需与自定义层的状态义务/stop 次序复核。§8.2 Finished 重复 shutdown/flush 的优先级与 pipe §7.3 的 options 检查同时存在，不附带未经决议的行为修复。
- 同步 `BufferedWriter.writeDirect` 在下层违反非空写进展返回 0 时直接传播 0，drain/async 同类情况则明确 WriteZero；§3.2 已禁止底层返回 0，仅列为包装器防御边界而非正常 API 确证。同步 `BufferedReader` 对 close 直接透传下层异常对象；对照 §4.5 是否必须二次包装合法的单一 close（下层规范本已 zero）后再判。未声称套件/编译能通过。
