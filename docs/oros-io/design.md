# oros.io 设计与架构

> 设计提案，尚未实现。`oros.io` 包在当前仓库中不存在，本文及同目录其余三页描述的接口、行为与性能承诺均为待评审的设计规范，不是已交付的 API，也不代表当前 SDK 可编译或已获得其中的运行结果。

全库边界见 [Oros 总览](../oros/design.md)。本页 `ByteView` 来自 [oros.bytes](../oros/foundations.md#2-byteview)；
CancellationToken 与 CancellationSource 来自 `oros.concurrent`，规范分别见[令牌](../oros/foundations.md#3-cancellationtoken)与[取消源](../oros/foundations.md#4-cancellationsource)。
MonotonicInstant 来自 [oros.time](../oros/foundations.md#5-monotonicinstant)，不在 I/O 包内重复定义。

## 1. 范围

本提案定义一套完整的同步 I/O 接口，并说明当前 `std.io` 的能力在新设计中的去向。允许新增、合并与删除能力，不以源兼容、二进制兼容或行为兼容为约束。

范围内：

- 字节读写能力、缓冲、内存流与队列、整段传输工具、严格 UTF-8 文本层。
- 与 `fs`、`net`、`console`、`process` 的能力边界，只给集成契约，不设计新的操作系统实现。
- 所有权、关闭、逻辑位置、异常进度与性能契约。

范围外：

- `oros.io` 的任何实现、测试与 SDK 构建。
- 对 `std.io`、`fs`、`net`、runtime 的修改。
- 异步 I/O、Future、取消令牌、事件循环、零拷贝 `sendfile`、scatter/gather、内存映射。

读者是 I/O 库的设计者、实现者与接口评审者。预期读者已掌握仓颉的接口、泛型约束、`Resource` 与 `@local`/`@local!`/`@local?` 等模式标记；本提案不为这些概念做导览，也不使用 local 模式设计任何契约，现有 local-mode 重载不逐个迁移进新接口。

## 2. 适用模型

本页只面向**同步阻塞** I/O；同包的独立 Async／Direct 规范见[异步设计](async/design.md)。

- 一次 `read`/`write` 调用在返回前完成它可以完成的工作：要么等到至少一个字节可用（或到达末尾），要么等到底层报告错误。没有“稍后再来”的第三种结果。
- 因此 `WouldBlock` 类状态不被接口表达，这不是缺陷：非阻塞语义需要另一套返回形状与调度约定，混进同一接口会让同步调用方无法判断“应该重试”还是“数据结束”。需要非阻塞能力的调用方在平台层组合，不通过本包。
- `Interrupted`、`TimedOut` 作为**错误分类**保留：系统中断与超时仍是可观察的失败，调用方可以据 `IOException.kind` 决定是否重试，但接口不替调用方自动重试。
- 同步网络超时由具体后端策略决定，oros.io 只负责把它归类为 `TimedOut` 并保留已完成进度。整段工具不承诺跨多次调用的总截止时间；本页不为尚未设计的 `oros.net` 属性补签名。

单游标模型成立：一个对象如果同时具备 `Reader`、`Writer` 与 `Seekable`，则 `position` 是**共享的逻辑读写位置**，普通读写从它开始并推进它。需要一个方向独立游标的调用方使用具备独立位置的适配器或平台对象，而不是假设同一文件对象可以交错双向使用。

读取不改变总长度；`seek` 本身不扩展数据，但缓冲输出上的 `seek` 可以先提交已经接受的写入，因而已接受的写入在定位前就已成为数据。

## 3. 分层与能力架构

```mermaid
flowchart TB
    accTitle: 同步 I/O 能力分层
    accDescr: 应用经文本工具或内存类型使用独立字节能力，平台与缓冲类型实现能力，ByteView 来自 oros.bytes。
    App["应用代码"]
    subgraph L1["文本与整段工具"]
        Text["Utf8Reader / Utf8Writer"]
        Util["readExact / writeAll / readToEnd / copy / remaining"]
    end
    Cap["字节能力: Reader / Writer / ByteWriter / Seekable / Sized / ReaderAt / WriterAt"]
    subgraph L3["缓冲、内存与组合"]
        Mem["BytesReader / MemoryStream / ByteQueue"]
        Adp["BufferedReader / BufferedWriter / ChainReader / LimitedReader"]
    end
    subgraph L4["平台接入"]
        Plat["fs / net / console / process"]
    end
    XCut["横切契约: oros.bytes.ByteView<br/>oros.io.IOException / std.core.Resource"]
    App --> Text
    App --> Util
    App --> Mem
    Text --> Cap
    Util --> Cap
    Mem -.->|"实现"| Cap
    Adp -.->|"实现"| Cap
    Plat -.->|"实现"| Cap
    Adp -->|"委托"| Cap
    Cap -.- XCut
```

实线表示“使用”（调用者依赖能力），带箭头的虚线表示“实现”（类型提供能力），无向虚线关联横切契约。
下层不引用上层的文本或工具类型；此图描述 I/O 能力分层，不代替全库包依赖。`oros.fs`／`oros.net` 的生产依赖由[包规划](../oros/packages.md)确定。

分层职责：

| 层 | 职责 | 不属于该层 |
|---|---|---|
| 文本与整段工具 | 把字节流按严格 UTF-8 解码为字符；把“必须完整”的语义包装成单次调用 | 不持有自己的字节缓冲；整段工具始终不拥有下层生命周期，文本包装器默认借用（`leaveOpen=true`），仅当 `leaveOpen=false` 时按所有权承担关闭责任 |
| 字节能力 | 单次调用语义：短传输、进度、位置、长度 | 不规定缓冲策略，不规定来源 |
| 缓冲、内存与组合 | 摊销系统调用；提供内存介质；组合多个 Reader；限制读取量 | 不解决并发，不提供事务，不跨层隐藏错误 |
| 平台接入 | 文件、套接字、控制台、子进程的字节通道 | 不新增定位或长度能力给本质上不支持的介质 |

`ByteView`、`IOException` 与 `Resource` 是横切契约：任何层都可以使用，但它们不构成一条“层”。

能力独立而非一个全能基类。除 `BufferedRead` 继承 `Reader`、`ByteWriter` 继承 `Writer`、`Resizable` 继承 `Sized` 外，其余能力互不继承：

| 能力 | 契约作用 | 是否隐含资源生命周期 |
|---|---|---|
| `Reader` | 单次读取，短传输，0 表示本次观察到的末尾 | 否 |
| `Writer` | 单次写入，短传输，返回已接受前缀 | 否 |
| `ByteWriter` | 单字节写入，不分配单元素数组 | 否 |
| `Flusher` | 把已接受的数据交给下层 | 否 |
| `Seekable` | 逻辑位置与定位 | 否 |
| `Sized` | 总长度查询 | 否 |
| `Resizable` | 改变长度 | 否 |
| `ReaderAt` / `WriterAt` | 不移动共享位置的定位读写 | 否 |
| `BufferedRead` | 暴露连续可读区并显式消费 | 否 |
| `Resource` | `close()` 与 `isClosed()` | 是 |

不新增 `IOStream` 之类的空标记接口：双向流就是 `Reader & Writer`，需要关闭再加 `Resource`，需要定位再加 `Seekable`。能力由类型参数上的约束与条件扩展表达，不用运行期布尔开关假装一个对象具备它并不具备的能力。

## 4. 能力关系与两种内存模型

```mermaid
classDiagram
    direction LR
    class Reader {
        <<interface>>
        +read(Array~Byte~) Int64
    }
    class Writer {
        <<interface>>
        +write(ByteView) Int64
    }
    class ByteWriter {
        <<interface>>
        +writeByte(Byte) Unit
    }
    class BufferedRead {
        <<interface>>
        +peek() ByteView
        +consume(count Int64) Unit
        +readByte() Option~Byte~
    }
    class Seekable {
        <<interface>>
        +position Int64
        +seek(from SeekFrom) Int64
    }
    class Sized {
        <<interface>>
        +length Int64
    }
    class MemoryStream
    class ByteQueue
    Reader <|.. BufferedRead
    Writer <|.. ByteWriter
    BufferedRead <|.. MemoryStream
    BufferedRead <|.. ByteQueue
    Seekable <|.. MemoryStream
    Sized <|.. MemoryStream
    ByteWriter <|.. MemoryStream
```

图中刻意体现两件事：

- `ByteQueue` 只具备 `BufferedRead`、`Writer` 与 `ByteWriter`，**没有** `Seekable`/`Sized`。队列的语义是“尚未消费的字节序列”，不是可按偏移随机访问的存储。
- 图中出现的两个内存类型都不实现 `Resource`。它们不持有操作系统资源，读完不自动关闭，也不要求关闭。关闭语义只在真正持有外部资源或拥有独立生命周期的包装器上出现。

`BytesReader` 未画入图中：它与 `MemoryStream` 一样实现 `BufferedRead & Seekable & Sized`，并额外提供 `ReaderAt`，区别只在存储是共享只读视图而不是独占可写存储（见 [interfaces.md](interfaces.md) 5.1、5.2.2）。三种内存类型的完整能力见该页第 9 节的能力矩阵。

`BytesReader` 与 `MemoryStream` 都能直接交给 `Utf8Reader`，因为二者本身提供 `BufferedRead`；只有裸 `Reader` 需要显式套一层 `BufferedReader`。

## 5. 所有权与生命周期

oros.io 把“借用”与“拥有”分开，并且**默认借用**。

| 关系 | 默认 | 依据 |
|---|---|---|
| 包装器 → 底层对象 | 不拥有（`leaveOpen = true`） | 包装器通常是调用链中的临时适配器，底层往往在包装器之外还有用途 |
| 内存类型 → 输入数组 | `BytesReader` 共享只读视图；`MemoryStream.fromBytes` 立即复制 | 只读视图有独立游标且不修改数据；可写的 `MemoryStream` 若共享输入，外部改写会破坏“独占存储”的状态机 |
| `ByteView` → 底层数组 | 不拥有，但使其存活 | 值类型只持有引用与区间元数据，不复制字节 |
| 内存类型的 `takeBytes` | 转移 | 返回数组接管有效内容，原对象恢复为空状态 |

关闭的所有权规则：

- 包装器拥有自己的关闭状态，默认不关闭底层。`leaveOpen = false` 时才在底层是 `Resource` 的情况下关闭它。这是刻意区别于 .NET `StreamWriter` 默认 `leaveOpen = false` 的选择（见 [rationale.md](rationale.md) 第 5.4 节）。
- 关闭是幂等的：第二次 `close()` 无操作。关闭后 `read`、`write`、`peek`、`consume`、`seek`、`position`、`length`、`flush` 一律报 `Closed`；`isClosed()` 仍可查询。
- 输出侧 `close()` 先尝试 `flush`。即使 `flush` 失败，只要拥有底层就继续尝试关闭底层，最后包装器进入 Closed 并释放自己的缓存。失败原因按 `flush`、`close` 的发生顺序保留；混有程序错误或分配失败时按 [interfaces.md](interfaces.md) 4.5 的混序规则处理——同时只报告程序错误，`IOException` 细节在该次调用上不可得。一个失败不掩盖另一个的**处置**，但不保证两类信息能同时取出。
- 关闭时不保留可重试的待提交数据。需要重试提交的调用方必须**先显式 `flush`**，处理失败后再 `close()`。接口不提供“关闭后仍可恢复的 pending”这种半开状态，也不依赖 finalizer 隐式提交。
- 输入侧 `close()` 丢弃本层预读区。`leaveOpen` 只保留底层资源，不承诺把物理游标退回逻辑位置，也不承诺把已经预读的字节送回非 seekable 的源。需要继续消费时应继续使用同一个包装器，而不是绕开它。
- 关闭失败后包装器仍然进入 Closed。可以让调用方知道失败，但不能让对象卡在“既没关掉也不能用”的无人负责状态。

借用不等于可以绕开。包装器为当前逻辑流维护预读或 pending 状态，这些状态只有在“包装器是该底层的唯一访问路径”时才有意义：绕过它直接对底层读写或定位，会让逻辑位置与待提交数据同时失真（输入侧甚至能算出负的逻辑位置）。因此本提案规定包装器负责当前逻辑流期间不得通过别名操作同一底层，`leaveOpen` 只规定关闭责任，不放开交错访问（见 [interfaces.md](interfaces.md) 6.5）。这条规则不引入锁：它约束的是单线程下的别名访问，因为串行执行同样会破坏状态一致性。

包装器的可选动作通过**运行期接口判定**完成：关闭时判断底层是否为 `Resource`，显式 `flush` 时判断底层是否为 `Flusher`。这是资源清理与传播，不是用布尔开关假装定位能力；公开的 `Seekable`/`Sized` 仍由静态条件扩展提供，编译期即可判定。

## 6. 缓冲位置语义

缓冲引入两类位置，不能混为一谈：

- **物理位置**：底层对象游标所在处，决定下一次真正读/写落在哪里。
- **逻辑位置**：调用方视角的位置。输入侧等于物理位置减未消费预读量；输出侧等于物理位置加待提交字节数。

```mermaid
sequenceDiagram
    participant App as 应用
    participant BR as BufferedReader
    participant F as 底层 Reader
    App->>BR: peek()
    BR->>F: read(内部缓冲)
    F-->>BR: 8
    BR-->>App: 视图 8 字节
    Note over BR,F: 预读 8 字节, 未消费 8, 逻辑 position = 0
    App->>BR: read(destination[3])
    BR-->>App: 3
    Note over BR,F: 剩余未消费 5, 物理位置 8, 逻辑 position = 3
    App->>BR: position 查询
    BR-->>App: 3
    Note over BR,F: 查询不清缓存, 不调用底层 seek
    App->>BR: seek(Current(1))
    BR-->>App: 4
    Note over BR: 目标 4 落在缓存区间内, 只移动游标
    App->>BR: read(destination[1])
    BR-->>App: 1
    Note over App: 得到原输入索引 4 的字节
```

要点：

- 查询 `position`/`length` 不移动游标、不消费数据、不丢弃缓冲、不 `flush`。它们可以查询底层元数据并可能报错，但“查询”与“推进”是两件事。
- 相对定位以**逻辑位置**为基准。目标落在现有缓存区间内时可以只改游标；落在区间外则必须让底层定位成功后才失效缓存。
- 输出侧 `position` 包含尚未提交的字节。因此写入后不 `flush` 也能得到正确的逻辑位置。
- 越尾定位不虚增长度：`length` 是已有数据长度，不是游标位置。只有真正接受了一个字节之后，逻辑长度才随之增长。

输入侧还有一个必须明确的取舍：预读会读取调用方尚未请求的字节。因此

- “限制读取量”必须作用在预读缓冲的**内侧**。组合顺序是 `Utf8Reader(BufferedReader(LimitedReader(raw, N)))`：限额贴着原始来源，预读在其外层，否则预读会跨过 N。
- 若原始来源本身已经预读，新增限额只能限制从这个包装器逻辑消费的量，无法追回已发生的预读。这是预读的固有代价，文档不得声称限额能“阻止”已经发生的读取。

输出侧的生命周期：

```mermaid
stateDiagram-v2
    [*] --> Open
    Open --> Open: 接受数据或 flush 失败
    Open --> Closing: close
    Closing --> Closed: 收尾结束
    Closed --> Closed: close 幂等
    Closed --> [*]
    note right of Open : flush 失败仍留在 Open
    note right of Closing : 失败也进入 Closed 并聚合原因
```

单独的 `flush` 失败留在 Open：对象仍可用，已接受的数据仍待提交，调用方可以显式重试。只有 `close` 才把对象推进到终态，并且**无论中途失败与否都推进**，失败只体现为原因聚合。文本包装器的 `Faulted` 是另一回事（见 [interfaces.md](interfaces.md) 第 8.8 节），不是缓冲器的失败状态，两者不混淆。

## 7. 性能契约

以下条目说明成立条件，不宣称已测量的绝对数字。

- **单次传输不产生结果对象**。`read`/`write` 返回 `Int64`。成功路径不分配结果结构，失败路径才分配异常。`ByteView` 的构造与 `slice` 只复制元数据（引用加区间），不复制字节。GC 语言的不同实现可能仍有残余分配，本提案不承诺所有实现都零分配。
- **读写不为凑满而等待**。普通 `read` 有可用前缀就返回，不为填满调用方数组继续等待下一批数据。需要“一定读满”的语义由 `readExact` 显式提供，不由 `read` 隐式提供。
- **大块绕过重复缓冲，小块摊销系统调用**。`source.size >= capacity` 的写入在提交旧 pending 后直接写底层；缓存为空且目的数组不小于缓冲容量时直接让底层写入目的数组。这样大块传输只多一次拷贝，小块传输的系统调用次数被摊销。
- **几何增长，消费前缀可复用**。`ByteQueue` 与 `MemoryStream` 扩容按几何策略进行，不是每次追加都重分配。队列在 `read`/`consume` 后复用头部空间，不做“读一字节就把剩余数据整体前移”的搬移。
- **`MemoryStream` 保留历史数据不是泄漏**。随机访问语义要求未覆盖区域仍然可读，因此有效数据不会被自动回收。`setLength(0)` **只清空逻辑内容**：按契约它既不承诺返还容量，也不改变 `position`，因此不是“释放后备存储”的保证；要真正交出存储并归还容量，用 `takeBytes`。反之，`ByteQueue` 只保留未消费内容。
- **快照复制恰好一次**。`toArray` 是一次复制；`takeBytes` 优先转交已有存储而不是先复制再交给复制构造器。在未设计异步、unsafe 指针与借用检查的前提下，不虚构“永久有效且零成本”的借用承诺，公开视图的有效期由文档规定由调用方遵守。
- **`copy` 只有一个可复用工作区**。默认分配一次 8192 字节；需要复用调用方存储时使用带 `buffer!` 的重载，不引入第二块内部缓冲。
- **不承诺未测量的加速**。没有验证过的 `sendfile`、scatter/gather、吞吐百分比、系统调用减少倍数一律不作为结论，也不为此添加空泛的优化接口。
- **不默认加锁**。缓冲器、`ByteView` 与内存类型都受调用方的同步规则约束。`readAt`/`writeAt` 消除的是**共享游标**上的竞争，不自动解决重叠写、扩容或并发修改底层存储的问题。拥有 `ReaderAt`/`WriterAt` 也不自动意味着实例线程安全。

## 8. 明确的设计选择

1. **能力分离，拒绝全能基类**。不保留 `IOStream` 空标记接口，用 `Reader & Writer` 表达双向。不要求所有流可定位、可查长度、可关闭。
2. **短成功加显式完整传输**。`read`/`write` 允许短传输并如实返回计数；`readExact`/`writeAll`/`copy` 负责循环。失败时错误携带**精确进度**，这是本提案相对其他语言契约的刻意增强，代价是失败路径要分配异常且调用方必须捕获才能恢复。
3. **`ByteView` 是只读值类型**。用类型表达“只读”，而不是用一个可写 `Array<Byte>` 约定“请勿修改”。它不暴露底层可写数组，副本只能通过 `toArray` 取得。
4. **缓冲器拥有自己的存储**。不提供传入外部缓冲的构造器，不提供 `reset` 更换底层。要换底层就重新组合包装器，避免预读数据与资源归属在 `reset` 后说不清。
5. **内存介质按语义拆分，而不是给 `ByteBuffer` 改名**。共享只读视图、可写可扩随机访问、FIFO 队列是三种不同模型，混在一个类型里会让 `seek`、`length`、`capacity` 的语义互相污染。
6. **文本层严格 UTF-8 且只有一层**。`Utf8Reader` 只包装 `BufferedRead`，不偷偷再建一层缓冲；非法与截断编码一律报错，不做替换字符静默降级。
7. **整段读取必须显式限额**。`readToEnd` 没有无参形式。这移除了“无上限默认读取”这一形状，但**不构成可分配容量保证，也不是进程级内存预算**：`maxBytes` 是调用方给的输出上限，不代表该大小的分配一定成功。
8. **删除无契约基础的能力**。多目标输出、`readStringUnchecked`、数字与 `ToString` 的成组写重载、基于谓词的 `readUntil`、文本层的字节定位都不保留，理由见 [rationale.md](rationale.md) 第 8 节。
9. **`flush` 不等于持久化**。`Flusher.flush` 的契约是“把已接受的数据交给下一层”，不是“保证落盘”。持久化属于文件系统的显式操作，本提案不声明也不实现。
10. **不设计异步、取消令牌与模式重载**。异步需要另一套返回形状与生命周期，塞进同一接口会让同步调用方付出抽象成本。

## 9. 文档地图

| 文档 | 内容 |
|---|---|
| [interfaces.md](interfaces.md) | 同步 I/O 类型、构造器、成员、工具及公共错误的唯一规范签名来源；共享类型另见[基础契约](../oros/foundations.md) |
| [rationale.md](rationale.md) | Go、Rust、Java、.NET、Python 官方契约对照，采纳与不采纳的理由，以及当前 `std.io` 能力的去向表 |
| [behavior.md](behavior.md) | 按契约逐步推演的调用轨迹、错误进度、生命周期与边界场景 |
| [async/design.md](async/design.md) | 独立的双模型异步提案：显式 Async 与轻量任务 Direct 的接口、架构和行为；不改变本页同步契约 |

其余文档只在需要说明设计意图时给出签名**摘录**，不维护第二份完整签名。
