# Oros 需求追踪矩阵

[十四篇提案](docs/oros/design.md#4-官方边界与交付闭包)给出规范；[实施计划](IMPLEMENTATION_PLAN.md)分配责任，[验收标准](ACCEPTANCE.md)定义判定。此页是全库能力族的索引；工作包开工时把适用要求拆成原子义务，未拆项不能判通过。当前运行及原始日志索引见 [PROGRESS.md](PROGRESS.md)。

## 依赖与实施顺序

当前工程有三个生产模块；纯 `oros` 承载 `oros.bytes`、`oros.time`、`oros.path`、`oros.text` 与 `oros.concurrent`，`oros.io` 也已并入其中，`oros_linux` 仍是原型模块名。箭头为 `cjpm.toml` 的实际直接依赖。

```mermaid
flowchart LR
    Fault[consumer：故障注入] --> Linux[oros_linux]
    Fault --> IO[oros.io]
    Fault --> Core[oros：纯基础]
    Linux --> IO
    Linux --> Core
    IO --> Core
    Core --> Std[std.core / std.time]
```

目标生产图的直接边以 [P1 基础依赖图](docs/oros/design.md#2-基础依赖图)和[全库包表](docs/oros/packages.md#1-生产包职责与阶段)为准；[选配、宏和测试边](docs/oros/packages.md#2-非核心依赖与可选集成)不属于默认闭包。下图仅画跨阶段的交付前置，不把资格前置误写成生产依赖：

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
| `ARCH-PUBLIC`：[平台 §2–3](docs/oros/platform.md#2-源码事实与库层决策) | 仅公开标准 API；不改官方工具链，不借用兄弟包 `internal`；全部包 | 各生产清单和 imports；现有独立 `consumer` 及 `budget-negative` 只约束已执行的接入路径 | 原型部分实证；正式闭包待审 |
| `ARCH-OPTIONAL`：[包边界 §2](docs/oros/packages.md#2-非核心依赖与可选集成)／Native §11 | 纯库、HTTP 核心和主包分别不强绑 native、TLS、宏或 testing；`P0-01`、`P0-02`、`P0-03`、`P1-11`、`P3-01` | 独立纯库／正常 provider 构建和最终制品；正式模式、combined、HTTP/TLS 以后各自取证 | 原型正常构建资格由 `P0-01` 单列 |
| `ARCH-EXACT`：[平台 §4](docs/oros/platform.md#4-精确-io-的适配判定)／同步接口 §4 | 分资源提供精确失败量，不用通用 std OutputStream 假定进度；`P1-03`、`P1-10`、`P2-03` | Linux 叶子 `ol_io_once`、`returnRecord`；失败前缀、M4、M28、M31；stream 不复用许可 | Linux 叶子已运行切片；非通用资格 |
| `REL-SCOPE`：[总体 §4](docs/oros/design.md#4-官方边界与交付闭包)／[平台 §1](docs/oros/platform.md#1-固定源码与证据层级) | 保持规范闭包并按 SDK、ABI、平台、依赖、许可和版本独立验收；`P0-03` 与各阶段出口 | 十四页同源；可复现制品及外部消费矩阵 | 规范目录齐全；无发布资格 |

## P0-01 原型构建工程化义务

以下判定适用于实验模块名、静态库和指定 Daily 配置，不批准正式布局或运行契约。

| ID／来源 | 实现 | 独立断言与证据 | 结果 |
| --- | --- | --- | --- |
| `PKG-PLAIN`：包边界 §2.2／Native §11.4 的纯库闭包 | `examples/pure_io/cjpm.toml`、`main` | `E-P0-001`：未生成 native archive 即构建；`pure-build.log`、`pure.symbols` 与 `pure.dynamic` 无 provider；`pure.log` 确认区间数据和一次关闭 | 通过该配置 |
| `PKG-BYTES-LARGE`：§2.7 的复制成本与正确性 | `examples/bytes/src/large_overlap.cj` | `E-P0-003`：默认小用例在无 native 链接下运行；`large` 用例在 `cjHeapSize=8gb` 预算内通过，见 `bytes-large.log` | 该配置通过；旧实现的反例见 `PROGRESS.md` |
| `PKG-SELECT`：包边界 §2.2 的显式 provider | `examples/linux_file/cjpm.toml` 的 `[ffi.c]` | `E-P0-001`：空目录 `missing-native.log` 精确拒绝；`linux-build.log` 传入自建 archive 的目录，`linux.symbols` 有 `ol_engine_take` 而无夹具 interposition | 通过该配置 |
| `PKG-ARCHIVE`：Native §11 的自有 C 构建闭包 | `linux/build_native.sh`，原注入 `validate.sh` 不挪用该归档 | `E-P0-001`：`archive.members` 只有 `ol_native.o`；`archive.undefined` 引用真实 `pread`／`pwrite`／`close`；无测试外部替换符号；`native-build.log` 记录编译 | 通过；原型仍有内建探针控制 |
| `PKG-CONSUME`：Provider §12 的独立公开接入（构建切片） | `examples/linux_file/src/main.cj`，不启用 probe | `E-P0-001`：Async 定位短写、Direct 定位短读、目的后缀、共享游标、文件 close 和引擎 shutdown；`linux.log` 与 `AabAAAA` 文件断言 | 通过该示例；不代表 Provider 全部条款 |
| `PKG-PROVENANCE`：[验收 §2](ACCEPTANCE.md#2-交付资格五道门槛) | `validate_packaging.sh` 的独立源码快照、Daily／架构拦截及制品摘要 | `E-P0-001`：`source-check.log`、`sdk.txt`、`platform.txt`、`artifacts.sha256` | 通过该配置；未发布制品 |

## P1-01a 字节视图义务

实现统一在 [`byte_view.cj`](core/src/bytes/byte_view.cj)，外部断言在 [`examples/bytes`](examples/bytes/src/main.cj)。`E-P0-002` 记录纯链接和公开断言；`E-P1-005` 验证迁移没有破坏 provider 路径。零拷贝与复制的成本结论来自源路径审阅，不用输出正确推导分配次数。

| ID／Foundation §2 | 实现 | 断言／证据 |
| --- | --- | --- |
| `BV-ARRAY` §2.2、2.4 | `init(Array)` 保存描述符、`size` 为字节数 | `aliasesAndSnapshots`：非零起点嵌套视图跟随原数组修改；空区间长度为零 |
| `BV-UTF8` §2.3 | `init(String)` 仅取公开 `rawData` 描述符 | `utf8`：子字符串的六个 UTF-8 字节、非字符边界切片；修改快照不影响字符串 |
| `BV-BOUNDS` §2.5–2.6 | 索引范围检查、`slice` 先用减法检查 | `rangeBoundaries`：精确尾端空切片、负值、上界与 `Int64.Max`；`aliasesAndSnapshots` 检查相对索引 |
| `BV-COPY` §2.7 | `copyTo` 在标准复制之前检查目的描述符 | `overlappingCopies`：独立描述符双向重叠与前后缀；`rangeBoundaries`：不越目的边界，空操作也校验偏移 |
| `BV-COPY-LARGE` §2.7 的 memmove 结果保证 | 固定源码的 `Array.copyTo` 对动态长度按 `INT32_MAX & ~7` 上升分块；`copyTo` 以同一上限切分，并对同存储的前向重叠逆序 | `bytes large`：一发跨越分块边界的 2 GiB 前向重叠；旧实现稳定失败，`E-P0-003` 通过 |
| `BV-SNAPSHOT` §2.8 | `toArray` 对已验证范围取描述符并直接 `clone` | `aliasesAndSnapshots`／`utf8`：原数组、视图、多个结果互不混淆；空结果合法 |
| `BV-PURE`：包边界 §2.2、Foundation §1 | `core/cjpm.toml` 无外部依赖；旧声明删除 | `bytes-build.log`、`bytes.symbols`、`bytes.dynamic`；迁移后 M27 写入区间及原矩阵 |

## P1 能力族

“缺失”描述源码，“未验证”描述证据；有原型不等于符合正式 API。M、PR、NE 和同步／异步轨迹作为原子义务的反查入口，不代替义务清单。

| ID／规范来源 | 工作包 | 实现与现有断言 | 尚未闭合 |
| --- | --- | --- | --- |
| `BYTES-VIEW`：[Foundation §2](docs/oros/foundations.md#2-byteview) | `P1-01a` | `oros.bytes.ByteView` 的实现、测试和证据见上表 | 只覆盖视图，不代表 `BYTES-STORAGE` 或 `P1-01` 已完成 |
| `BYTES-STORAGE`：[包边界 §1、§3.1](docs/oros/packages.md#31-存储文本与流) | `P1-01` | `core/src/bytes/byte_buffer.cj:ByteBuffer`（增长、压缩、前缀复用、`view`／`consume`／`clear`／`toArray`），`compare`、`indexOf`、`startsWith`、`endsWith` | 无关闭、游标或 reader／writer 状态；`E-P0-004` 覆盖公开行为。`ByteQueue`／`MemoryStream` 仍归 `oros.io` 待建 |

| `TIME-DOMAIN`：[Foundation §5](docs/oros/foundations.md#5-monotonicinstant)／Provider §3.6 | `P1-01`、`P1-05` | `core/src/time/clock.cj:ClockDomain/MonotonicInstant/Clock/WakeToken/SystemClock`；`IOOptions.deadline` 已改型；`examples/time` 断言跨域拒绝、Duration 与同域解码；`timer-quiet`、M31 保持 | 跨域 deadline 在 `start`／`terminal` 变更前拒绝；其他 SDK 的时钟源未验证 |
| `PATH-LEXICAL`：[包边界 §1](docs/oros/packages.md#1-生产包职责与阶段) | `P1-01` | `core/src/path/path.cj:Path`：保留拼写、`join`、`parent`、`fileName`、`isAbsolute`、`normalize`、按拼写等值与哈希；含 NUL 拒绝 | `examples/path` 覆盖 22 行词法矩阵与 11 行 join；Linux 剖面（`/` 唯一分隔符）；不做文件系统或符号链接解析。见 [D-010](DECISIONS.md) |

| `TEXT-PURE`：[包边界 §3.1](docs/oros/packages.md#31-存储文本与流) | `P1-02` | `core/src/text/text.cj`：`runeCount`、`isAscii`、`sliceRunes`（按码点）、`byteOffsetOfRune`、`escapeAscii`／`unescapeAscii`、`isTrimmed` | `examples/text` 覆盖码点切片边界、非法范围、UTF-8 透传与非法转义拒绝；格式化与解析分别留给 `oros.text.fmt`／`oros.text.parse` |
| `CONC-STOP`：[Foundation §3–4](docs/oros/foundations.md#3-cancellationtoken) | `P1-02` | `core/src/concurrent/scope.cj`；`examples/concurrent` 断言已取消时订阅前交付、注销抑制未执行回调、重复取消只一次 | 分配失败路径未实测；并发交错仅有外部单线程断言与 Daily 场景 |
| `CONC-SCOPE`：[Foundation §6](docs/oros/foundations.md#6-最小任务作用域) | `P1-02`、`P1-05` | `spawnScoped`、`TaskScope`、`RetirementRegistration`；`examples/concurrent` 断言退出等待退役、重复退役无副作用；`scope-exit`、`observer-isolation`、M10、M34 | 登记失败与 identity 复用未在外部夹具单独断言 |
| `CONC-PIPELINE`：[包边界 §1](docs/oros/packages.md#1-生产包职责与阶段) | `P1-02` | `core/src/concurrent/channel.cj:Channel`（硬容量、`trySend`、close 后先排空再 End）、`scope.cj:Limiter/Permit`（阻塞与 `tryAcquire`、锁内幂等归还） | 通用完成设施（Promise 类）未实现；阻塞等待中的 send／acquire 无内建停止通道，由调用方作用域组织 |
| `SYNC-CAP`：[同步接口 §3–4](docs/oros-io/interfaces.md#3-基础能力接口) | `P1-03` | `core/src/io/contracts.cj`：`Reader`／`Writer`／`ByteWriter`／`Flusher`／`Seekable`／`Sized`／`Resizable`／`ReaderAt`／`WriterAt`／`BufferedRead`，`SeekFrom.Begin` 对齐规范，`IOErrorKind` 补齐 12 类与 `CopyException` | `examples/sync` 断言精确进度（含 `readToEnd` 的探测字节计数）、异常分类、截断后游标不动、越尾空视图与写端点溢出拒绝；标准 `Resource` 关闭顺序由既有 `BufferedWriter` 路径覆盖 |
| `SYNC-MEM`：[同步接口 §5](docs/oros-io/interfaces.md#5-内存介质) | `P1-03` | `core/src/io/{memory_stream,bytes_reader,byte_queue}.cj`：独占 `MemoryStream`、共享视图 `BytesReader`、环形 `ByteQueue` | `E-P1-026` 覆盖零容量、首次增长、`takeBytes()` 后容量归零、`consume(0)` 无操作和 `clear()` 保留容量；`E-P1-027` 覆盖 O(1) exact-fit 转移：`MemoryStream` 的 `used == bytes.size`、`ByteQueue` 的 `head == 0 && count == storage.size` 时直接转移 backing array，其他布局整理复制；转移后可继续使用且容量归零。 |
| `SYNC-WRAP`：[同步接口 §6](docs/oros-io/interfaces.md#6-缓冲与组合) | `P1-03` | `core/src/io/{buffered_reader,buffered_writer,reader_combinators}.cj`：通用 `BufferedReader<R>`／`BufferedWriter<W>`、`ChainReader<R>`／`LimitedReader<R>`；缓冲读取关闭前释放缓存，写缓冲保留部分进度／pending 后缀并检查定位边界，组合读取按 EOF 与限额推进且不接管下层所有权 | `consumer/src/sync_buffered_reader.cj`、`sync_buffered_writer.cj`、`sync_reader_combinators.cj` 的定向场景覆盖游标、seek/length、关闭失败、精确部分错误与重试、嵌套 flush 进度、EOF／异常推进、限额边界和输入引用快照 |
| `SYNC-TOOLS`：[同步接口 §7–8](docs/oros-io/interfaces.md#7-整段工具函数) | `P1-03` | `core/src/io/tools.cj`：`readExact`／`writeAll`／`readToEnd`／`copy`，失败时携带已完成前缀与 `CopyException.pending` | `Utf8Reader`／`Utf8Writer` 见 `core/src/io/utf8*.cj`：严格解码、三种行结束符、按 rune 计数限额、`Faulted`、迭代器；`examples/sync` 的 `copy` 回归以 2 字节缓冲复制 5 字节，并经每次只接收 1 字节的目标 writer 验证内容与 5 次写入 |
| `ASYNC-LEAF`：[异步接口 §2–5](docs/oros-io/async/interfaces.md#2-取消选项与操作结果) | `P1-04`、`P1-05`、`P1-10` | `Operation`、`ProviderEngine`、`AsyncFile/DirectFile`；`p2-*`、`three-observers`、M8、M10、M11、M31、M34 | 完整能力接口、独立 Direct 路径性能、一般跨层停止与来源组合；不以文件原型替代内存和通用资格 |
| `ASYNC-COMPOSE`：[异步接口 §4、§6–8](docs/oros-io/async/interfaces.md#4-整段工具) | `P1-04` | `core/src/io/{bytes_reader,memory_stream,byte_queue,utf8,utf8_writer}.cj` 是同步载体／文本实现，`pipe.cj` 提供 Async／Direct pipe；缺契约 §6.1–6.2 的 Async／Direct 内存载体、buffer／chain／limited／UTF-8 包装与迭代器，以及 pipe 文本和 `leaveOpen` 关闭／中止传播 | `E-P1-011`／`E-P1-012` 覆盖同步介质／文本，`E-P1-014` 覆盖 `pipeAsync`／`pipeDirect` 状态机；实现包装器前还需解决 §5.1 的期限检查：generic `AsyncReader` 未暴露 deadline 所属 `Clock`，但缓存命中仍须在访问缓存前检查 deadline |
| `TEST-SUPPORT`：[包边界 §3.3](docs/oros/packages.md#33-官方复用与测试) | `P1-03` | `core/src/testing/{scripted,manual_clock}.cj`：`ScriptedReader`（短读、精确失败前缀、数据优先的错误顺序）、`ScriptedWriter`（逐调用上限与失败点）、`ManualClock`（假时钟同时驱动 now 与到期） | 晚完成与退役注入仍由消费包的原生探针覆盖；生产包均不依赖本包 |
| `NIO-HOST`：[Provider §12–13](docs/oros/provider.md#12-合规检查表) | `P1-05`、`P1-07`–`P1-10` | `ProviderEngine`、`ProviderBinding/Host`、`Admission`、`LinuxBinding`；公开消费、三个负编译诊断、M12–M36 对应断言 | 原子合规核对；跨包时钟、能力声明／记录完整性、测试控制可见性；已核对缺口见 [PROGRESS.md](PROGRESS.md) |
| `NIO-NOTIFY`：[Native §4–9、NE01–15](docs/oros/native-io.md#10-规范轨迹) | `P1-06`、`P1-10` | `ol_native.c` POSIX worker、loopback 与各队列；M5–M7、M19、M24；M6 数据通道、重复 deferred 判据及断连收拢分别见 `E-P2-019`／`E-P2-020` | `nm-m6-notify` 用 `nmSettle` 保留 `deferred>=2` 门控并记录 `deferred=2`；断连用 probe 条件栅栏证明停接纳、绑定退役与 `joined=1`。M6 场景不替代其余 Native I/O 资格 |
| `NIO-FILE`：[Native §12](docs/oros/native-io.md#12-最小验证方案) | `P1-07`–`P1-10` | `LinuxEngine.openExisting` 和叶子文件读、写、定位、查询、关闭；`matrix.py` 指向 M1–M36 断言 | Posix Linux 原型；I1–I7 和完整接入逐项对照；未批准 libuv、其他 SDK、平台或 stream |
| `FS-SURFACE`：[包边界 §1](docs/oros/packages.md#1-生产包职责与阶段) | `P1-11` | 设计见 [fs.md](docs/oros/fs.md)：`oros.fs` 只提供 `oros.io` 能力的文件系统实现，目录／真路径／`FileInfo`／临时资源直接用 `std.fs`；实现见 `core/src/fs/fs.cj` 与 `linux/src/fs_backend.cj` | 六项义务均有证据：`FS-PURE`／`FS-ABSENT`／`FS-OPEN` 拒绝半边见 `E-P1-022`（`examples/fs`），`FS-OPEN` 成功半边／`FS-PROGRESS`／`FS-SHARE`／`FS-CLOSE` 见 `E-P1-023`（`consumer/src/fs_matrix.cj`）；唯一已获资格后端只支持 `ReadWrite` 打开已存在文件；watch/mmap/锁明确不在范围 |

## P2–P4 范围与工作包分配

本表列出 P2–P4 的范围与工作包分配，不替代逐义务验收。已有实现和证据按各行标注；未实现与未验证项不能因相邻包通过而继承结论。

| ID | 负责工作包 | 需分别设计和验收的交付范围 |
| --- | --- | --- |
| `TOOLS-VALUE` | `P2-01` | binary、text.fmt、text.parse、collection、iter、algorithm、env；外部消费与评审修复见 `E-P2-001`／`E-P2-035`；collection 仅在出现明确收益需求时建设 |
| `TOOLS-DATA` | `P2-02` | encoding、serialization、json、cli；外部消费与评审修复见 `E-P2-002`／`E-P2-035`；serialization.deriving、cli.deriving 单列可选构建 |
| `TOOLS-STREAM` | `P2-03` | TCP／OS pipe 底层资格，含写失败量、读退役、半关闭和退出；不是公开 net 发布。**宿主面**（`E-P2-003`）、native 读写（`E-P2-004`）、托管适配器（`E-P2-005`）、R1 完成时序（`E-P2-006`）、R2 混合装配（`E-P2-007`）、真实 TCP（`E-P2-008`）、OS pipe（`E-P2-009`）、通知硬故障收尾（`E-P2-010`）、RST 读分类（`E-P2-011`）、native 退出事件序列（`E-P2-013`）、后到原因交付（`E-P2-014`）均有证据；`E-P2-018` 门控 TCP 子视图与 post-send `Cancelled(k)`，`E-P2-021` 门控预取消／Busy `SR-HALF-STOP`，`E-P2-022` 门控无请求读关注／syscall 差为零及两代精确长度，`E-P2-023` 门控 Linux TCP／OS pipe 已消费前缀取消与 ack 前后目标区哨兵，`E-P2-024` 门控旧 key／同 key 异指针／同 native 指针重放期间后代读不变，`E-P2-025` 门控时钟登记失败后同原错误身份、fd 单次释放及重复关闭安全，`E-P2-026` 门控终结结果储备拒绝在 attach 前发生及终结使用已准备结果，`E-P2-027` 门控 timer 注册抛出 `Exception`／`Error` 时原身份与 provider `forbidsDrain=true`，`E-P2-028` 实现每绑定终结序号余量（近耗尽边界未注入），`E-P2-029` 门控 draining scope 的 `TaskScope.registerRetirement` 拒绝、Close 禁 drain 与单次退役，并验证预启动 worker 回滚和无快照 shutdown，`E-P2-030` 门控 test-only 非空零写分类与真实 TCP `EAGAIN → RST` 后 `Other`／零进度，`E-P2-031` 门控未来储备准备拒绝下、共享 `ProviderEngine` 上注入 File／Stream binding 的 host-level terminal shutdown（`prepared=5`、`prepare-delta=0`、每个 adapter 单次 shutdown）；`E-P2-032` 门控真实 `LinuxCombined` File／socketpair Stream 在 `ProbeStorage` 拒绝未来储备下关闭（准备检查 `5→6→6`、两视图关闭、combined stopped）；`E-P2-034` 修复 enqueue 日志晚于 native submit 的竞态，并门控 32 个逐代 I1–I4 trace 事件及复制字节／迭代数。`SR-COPY` 仍因 `ProviderEngine.authorityRetired` 内资源归还／公开提交边界未独立固定而保持 partial；`SR-CLOSE-RESERVE` 仍缺近耗尽序号与 TaskScope 登记 `Error` 注入；P2-03 未签收，见 [`provider-resource-kinds.md`](docs/oros/provider-resource-kinds.md)。 |
| `TOOLS-PROCESS` | `P2-04` | process，区分 exit、EOF、限额、取消、释放和回收 |
| `TOOLS-TERM` | `P2-05` | term 可选；工具链端到端独立消费与失败验收 |
| `APP-NET` | `P3-01` | net（DNS、TCP、UDP）、url、http；纯 HTTP 与可选 TLS 链接分验。**`url` 的解析与渲染已实现**（`E-P3-003`，`core/src/url/url.cj`，`examples/url`）；相对解析、规范化、`net` 与 `http` 未做 |
| `APP-CONFIG` | `P3-02` | csv、toml、config、log；纯库实现与来源顺序复核见 `E-P3-002`／`E-P3-004`；文件／异步 sink、config.deriving 单列可选未实现 |
| `APP-EXIT` | `P3-03` | 外部应用，显式配置合并、网络过程和失败 |
| `EXT-PLATFORM` | `P4-01` | os、crypto、tls、compress、archive、regex；确认 provider、ABI、许可、无降级 |
| `EXT-VALUES` | `P4-01` | random、uuid、semver、hash、numeric、glob；不得把普通随机用作安全生成 |
| `EXT-RESOURCES` | `P4-01` | cache、pool、db、metrics；驱动和导出器按独立制品验收 |

`P4-01` 先为已选条目登记子工作包和使用场景；未选择者不是已交付。完整项目交付以约定范围内所有工作包独立通过为准。
