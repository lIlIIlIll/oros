# oros.io 接口规范

> 设计规范（冻结输入）。本页是 `oros.io` 同步接口及 I/O 公共错误的**唯一规范签名来源**。共享类型由[基础契约](../oros/foundations.md)定义；其余文档不维护这些类型的第二份完整签名。这些签名已随限定平台交付实现；可编译入口以源码和 [API 手册](../oros/api.md) 为准。

## 1. 阅读约定

- 本页自有声明属于 `package oros.io`，消费方使用 `import oros.io.*`。ByteView 来自 `oros.bytes`，按需导入 `oros.bytes.ByteView`；现有包一律以 `std.io` 指代。
- CancellationToken／CancellationSource 来自 `oros.concurrent`，规范分别见[令牌](../oros/foundations.md#3-cancellationtoken)与[取消源](../oros/foundations.md#4-cancellationsource)；MonotonicInstant 来自 [oros.time](../oros/foundations.md#5-monotonicinstant)。
- 声明块是接口摘录：只给签名与约束，不给函数体，不给占位实现。
- 类型沿用仓颉既有的 `Byte`、`Array<Byte>`、`Int64`、`Option`、`String`、`Rune`、`Iterator`、`Exception`、`Resource`。除 `Resource` 外不复用 `std.io` 的类型。
- 所有计数、偏移、长度单位都是**字节**。`position` 与 `length` 非负，上限为 `Int64.Max`。
- 契约中的“本次调用”指当前这一次公开方法调用；“工具调用”指 `readExact`/`writeAll`/`copy` 等由库自身循环的调用。
- 术语：
    - **短传输**：返回的计数大于 0 但小于请求量，且不带未报告的错误。
    - **已接受**：该对象已接管这些字节的责任（可能只是复制进自己的缓冲）。不等于持久化，不等于远端确认。
    - **待报告错误**：缓冲层已经观察到、但为了先交付已有数据而推迟到下一次读取时才抛出的错误。

每条条目依次给出签名、功能、必要的行为说明、注意块（仅当确有注意内容）、参数、返回、异常与副作用、成本、规范示例。行为示例的完整推演在 [behavior.md](behavior.md)，此处只给最小可验证片段。

继承成员的完整契约写在声明它的接口条目里，实现类型只列差异并链接回接口条目。

## 2. 共享字节模型

本页的 `ByteView` 来自 `oros.bytes`，完整声明、两个构造器、共享别名、范围检查、重叠复制及独立快照契约仅见[共享 ByteView 规范](../oros/foundations.md#2-byteview)。
本页只规定 I/O 对该视图的借用期与失效动作，不重声明类型，也不保留旧包别名。

## 3. 基础能力接口

```cangjie
public interface Reader {
    func read(destination: Array<Byte>): Int64
}

public interface Writer {
    func write(source: ByteView): Int64
}

public interface ByteWriter <: Writer {
    func writeByte(value: Byte): Unit
}

public interface Flusher {
    func flush(): Unit
}

public enum SeekFrom {
    | Begin(Int64)
    | Current(Int64)
    | End(Int64)
}

public interface Seekable {
    prop position: Int64
    func seek(from: SeekFrom): Int64
}

public interface Sized {
    prop length: Int64
}

public interface Resizable <: Sized {
    func setLength(length: Int64): Unit
}

public interface ReaderAt {
    func readAt(offset: Int64, destination: Array<Byte>): Int64
}

public interface WriterAt {
    func writeAt(offset: Int64, source: ByteView): Int64
}

public interface BufferedRead <: Reader {
    func peek(): ByteView
    func consume(count: Int64): Unit
    func readByte(): Option<Byte>
}
```

不新增 `IOStream` 之类的空标记接口。双向流写 `Reader & Writer`。不要求所有 `Reader` 可定位、可查长度或可关闭：`Seekable`、`Sized`、`Resizable`、`Resource` 都是独立可选能力。

### 3.1 `Reader.read(destination: Array<Byte>): Int64`

**功能** 从来源读取一段字节到目的数组的前缀。

**行为**

- 空请求（`destination.size == 0`）在检查本对象关闭状态**之后**返回 0，不调用底层、不移动位置。这个 0 **不**证明到达末尾。
- 非空请求返回 `1` 到 `destination.size` 之间的有效前缀长度（记为 `n`），或返回 0 表示“到达这次读取所观察到的末尾”。
- 网络、管道等尚无数据的来源**必须等待**直到有数据或到达末尾；不用 0 表示 `WouldBlock`。文件到达当前文件尾、内存容器到达当前内容尾时返回 0。之后的追加不改变这次观察的含义。
- 允许短读：返回 3 时表示这 3 个字节有效，不表示后续没有数据。
- 成功的短计数意味着**本次调用没有未报告的错误**。已经观察到的 I/O 错误不能只用一个短成功返回就丢弃：默认在本次调用抛出并记录已完成前缀。本提案唯一明确规定的延迟报告是 `BufferedReader` 的预读错误，见 6.1。
- 实现不留存 `destination`；返回后调用方即可复用该数组。
- 内存型来源（`BytesReader`、共享同一底层数组的 `MemoryStream` 视图）的目的区**允许与来源区间重叠**，语义等同 `ByteView.copyTo` 的 `memmove` 保证：结果等价于先保存源区间内容再写入目的区间，即等于读取开始时的源前缀。平台来源不承诺这一点，见第 3.10 节对定位读的并发前提。

**参数** `destination`：目的数组，允许长度为 0。

**返回** 写入 `destination` 前缀的字节数，范围 `0` 到 `destination.size`。

**异常与副作用** 关闭状态下即使空请求也抛 `IOException(Closed)`。I/O 失败抛 `IOException`，`transferred` 等于本次已写入 `destination` 前缀的字节数，该前缀有效。参数数组本身不被修改到声明范围之外。

**成本** 常规路径 O(返回长度)，且就绪即返回，不为凑满 `destination` 而等待。单次调用的成本上界由具体实现的预读策略决定，不在接口层规定。

**规范示例**

```cangjie
let buffer = Array<Byte>(8, repeat: 0)
let count = reader.read(buffer)   // count 可以是 3, 8, 或 0
```

**注意**

> 调用方在调用期间不得并发修改 `destination` 的同一区间。

### 3.2 `Writer.write(source: ByteView): Int64`

**功能** 把一段字节提交给目标，返回被接受的前缀长度。

**行为**

- 空请求（`source.size == 0`）在检查关闭状态之后返回 0，不调用底层。
- 非空请求返回 `1` 到 `source.size` 之间的被接受前缀长度（记为 `n`）。**接受**可以是复制进自身缓冲，不等于持久化或远端确认。
- 返回 0 违反进展契约。库内工具（如 `writeAll`）遇到 0 时以 `WriteZero` 报告，不忙等重试。
- 成功的短计数同样意味着本次没有未报告的错误；已观察到的错误在本次抛出并记录已接受前缀。
- 实现不修改、不留存传入的 `ByteView`。缓冲型实现必须在返回前把已接受部分复制到自己的存储。

**参数** `source`：待写入的只读视图。

**返回** 已接受的前缀长度，范围 `0` 到 `source.size`。

**异常与副作用** 关闭状态抛 `IOException(Closed)`。I/O 失败抛 `IOException`，`transferred` 等于本次已接受的字节数，那部分前缀**不会**被后续调用重复提交。

**成本** 常规路径 O(接受长度)。缓冲型实现不因此在每次写时调用下层 `flush`，但**可能**先提交自身待写缓冲（见 6.2 的进度归属与 path 成本）。

**注意**

> 调用方在调用期间不得并发修改 `source` 覆盖的存储；返回后也不得假设实现仍引用它。
>
> 能力去向不等于任意 std 实现可直接适配。标准 OutputStream／File／TCP 写的泛型包装器不能观察精确失败累计量，不列为合规 Writer；不能把未知进度填成 0 或请求长度。资格审查见[平台页](../oros/platform.md#3-四类接入资格)及[拒绝轨迹](../oros/platform.md#4-精确-io-的适配判定)。

### 3.3 `ByteWriter.writeByte(value: Byte): Unit`

**功能** 写入单个字节，不要求调用方构造单元素数组。

**行为** 成功即表示该字节已被接受。失败时不返回计数，进度由异常的 `transferred` 表达：本调用只涉及 1 个字节，因此 `transferred` 只能是 0 或 1。遵守 `Writer` 的“接受不等于持久化”契约。

**参数** `value`：待写入字节。

**返回** 无。

**异常与副作用** 关闭抛 `IOException(Closed)`；I/O 失败抛 `IOException`。

**成本** **无需补零、扩容或提交旧 pending** 的常规路径为 O(1)，且不分配单元素数组。其余成本按具体类型另计：`MemoryStream` 若当前 `position` 越过了 `length`，写入前必须把间隙清零，即使容量足够也承担 O(间隙) 成本（`setLength` 缩短后再越尾写入同样如此，旧数据不得被重新暴露）；`ByteQueue` 扩容需搬移未消费数据；`BufferedWriter` 可能先提交自身 pending。几何增长的摊销 O(1) 只对**连续追加**成立，不能推及一般的 `writeByte`。

**注意**

> 这是**可选**能力，不是 `Writer` 的默认方法。不把“每次创建数组再调用 `write`”的低效路径塞进所有 `Writer` 的默认体，也不强迫不支持单字节优化的实现提供它。

### 3.4 `Flusher.flush(): Unit`

**功能** 把本对象已接受但尚未交给下层的数据交给下层。

**行为** 只做“向下游推进”这件事。对缓冲型目标，这会清空自身 pending；对本身是最终目标的实现，可以是无操作。不关闭对象，不改变逻辑位置，不丢弃缓冲。

**返回** 无。

**异常与副作用** 关闭抛 `IOException(Closed)`。失败时抛 `IOException`，`transferred` 只统计**本次从本层交给下层**的字节数；下层自身的刷新进度属于另一层边界，保留在 `causes` 中，不与本层相加。失败后本对象仍可用，未提交后缀保留。

**成本** 最坏 O(pending 长度)。

**注意**

> `flush` **不**承诺持久化。落盘是文件系统的显式操作，不属于 `Flusher`。详见 [rationale.md](rationale.md) 第 5.4 节。

### 3.5 `enum SeekFrom`

```cangjie
public enum SeekFrom {
    | Begin(Int64)
    | Current(Int64)
    | End(Int64)
}
```

**功能** 描述一次定位的参照点与相对偏移。

| 构造 | 含义 |
|---|---|
| `Begin(offset)` | 目标位置 = `offset`，相对数据起点 |
| `Current(offset)` | 目标位置 = 当前逻辑 `position` + `offset` |
| `End(offset)` | 目标位置 = 逻辑 `length` + `offset`，相对当前末尾 |

**行为** `offset` 允许为负。最终位置必须落在 `0 .. Int64.Max`，检查失败时位置不变。本枚举不携带“是否允许扩展”的语义：`seek` 永远不扩展数据。

**注意**

> 与 `std.io.SeekPosition` 的差别不只是改名：`Current(0)` 不再被用来“查询位置”。查询是 `position` 属性，不再有副作用。

### 3.6 `Seekable.position: Int64`

**功能** 当前**逻辑**位置。

**行为** 只查询，不移动游标、不消费数据、不丢弃缓冲、不 `flush`。对缓冲包装器，它已经扣除未消费预读量、包含未提交写入量（见 6.1.3、6.2）。

**返回** 非负 `Int64`，可以大于 `length`。

**异常与副作用** 关闭抛 `IOException(Closed)`。可以查询底层元数据并由此报错，但不产生数据副作用。

**成本** 应接近 O(1)；实现应避免为查询而做真实的定位往返。

**注意**

> 本查询不是跨线程或外部并发修改下的一致快照。

### 3.7 `Seekable.seek(from: SeekFrom): Int64`

**功能** 移动逻辑位置。

**行为**

- 目标按 3.5 计算，允许为负偏移，但结果必须落在 `0 .. Int64.Max`；越界抛异常且位置不变。
- 成功不改变逻辑 `length`，即 `seek` 不扩展数据。只有随后真正写入才可能扩展。
- 对缓冲型对象，提交已接受写入或失效预读缓存的顺序由具体类型规定（见 6.1.3、6.2.4）。

**参数** `from`：参照点与偏移。

**返回** 移动后的新逻辑位置。

**异常与副作用** 关闭抛 `IOException(Closed)`；目标为负抛 `IllegalArgumentException`，超过 `Int64.Max` 抛 `IllegalArgumentException`（实现须用减法形式判定，避免相加溢出）；底层定位失败抛 `IOException`，位置保持调用前的值。任何失败都不改变位置。

**成本** 缓冲对象最坏 O(pending)；内存对象 O(1)，不分配。

**注意**

> `seek` 与 `read`/`write` 共用同一个 `position`。拥有 `Seekable` 不意味着实例线程安全。

### 3.8 `Sized.length: Int64`

**功能** 当前数据总长度。

**行为** 纯查询：不移动游标、不消费数据、不 `flush`、不丢弃缓冲。对缓冲输出型对象，`length` 是**逻辑**长度，包含已接受但未提交的字节。

**返回** 非负 `Int64`。

**异常与副作用** 关闭抛 `IOException(Closed)`；查询底层元数据失败时抛 `IOException`。

**成本** 应接近 O(1)。

### 3.9 `Resizable.setLength(length: Int64): Unit`

**功能** 改变数据总长度。

**行为**

- 扩大时新增区域内容为 0，不得暴露此前的旧数据。
- 缩小时不改变 `position`；即使 `position > length` 也保持不变，后续读取返回 0。不承诺返还容量。
- 缩小后再扩大，新暴露区域仍为 0。

**参数** `length`：目标长度，必须 `>= 0`。

**返回** 无。

**异常与副作用** `length < 0` 抛 `IllegalArgumentException`；关闭抛 `IOException(Closed)`；分配失败抛实现定义的错误，不伪装为 `IOException`。

**成本** 扩大最坏 O(新长度) 清零，可能另计扩容分配；缩小 O(1) 逻辑操作，**不**承诺返还容量，因此不能用作“释放后备存储”的手段。

### 3.10 `ReaderAt.readAt(offset: Int64, destination: Array<Byte>): Int64`

**功能** 从指定绝对偏移读取，不改变共享 `position`。

**行为** 传输规则与 `Reader.read` 相同：空请求返回 0、允许短成功、0 表示在 `offset` 处已到末尾。`offset >= length` 返回 0。**允许短成功**，不要求“读满或报错”——这与 Go `io.ReaderAt` 的契约不同，理由见 [rationale.md](rationale.md) 第 3.1 节。

**参数** `offset`：绝对偏移，非负；`destination`：目的数组。

**返回** 写入前缀的字节数。

**异常与副作用** `offset < 0` 抛 `IllegalArgumentException`；关闭抛 `IOException(Closed)`；I/O 失败抛 `IOException`，`transferred` 为已写入前缀。

**成本** O(返回长度)；不移动游标，不需要保存/恢复位置。

**注意**

> 拥有 `ReaderAt` 不承诺线程安全。并发调用之间的顺序与一致性仍需调用方保证。“先 `seek` 再 `read`”**不是**可以在不加同步的情况下通用的替代实现。

> 定位读写解决的是**共享游标**冲突，不自动解决包装器缓存与待提交数据的一致性。第 6.5 节的“不得绕过包装器”约束依然适用：绕过仍持缓存或 pending 的包装器直接 `readAt`／`writeAt` 同一底层，读侧会返回过期预读内容，写侧会在后续 `flush` 时覆盖定位写入。允许这种交错的前提是调用方已完成必要同步与状态处理，或该包装器已不再持有相关状态。第一版不定义跨层定位 I/O 与包装器缓存互操作协议。

### 3.11 `WriterAt.writeAt(offset: Int64, source: ByteView): Int64`

**功能** 从指定绝对偏移写入，不改变共享 `position`。

**行为** 传输规则与 `Writer.write` 相同：空请求返回 0，短成功表示已接受前缀。允许写超出当前 `length` 并补零间隙，但不得通过临时修改共享游标来实现。

**参数** `offset`：绝对偏移，非负；`source`：待写入视图。

**返回** 已接受的前缀长度。

**异常与副作用** `offset < 0` 抛 `IllegalArgumentException`；关闭抛 `IOException(Closed)`；I/O 失败抛 `IOException`，`transferred` 为已接受前缀。

**成本** 已有区间内且容量足够时 O(n)；越尾写入需包含间隙补零成本 O(g + n)；发生扩容时另计分配与复制。

### 3.12 `BufferedRead.peek(): ByteView`

**功能** 取当前**连续可读区**的只读视图，不消费。

**行为**

- 返回从逻辑位置开始、到当前已缓冲数据末尾（或内存对象当前 `length`）的连续区间。不复制字节。
- 可读区为空且来源尚未结束时，会尝试补充数据（对阻塞来源表现为等待）；来源已结束则返回**空视图**。
- 本方法不推进逻辑位置，不把底层预读量冒充调用方消费量。
- 返回视图的有效期见 3.14。

**返回** 只读视图，可能为空。

**异常与副作用** 关闭抛 `IOException(Closed)`。本次填充失败时的行为不由本节单独规定，统一按 3.16 的状态机：取得有效前缀就返回该前缀的视图并保留待报错误，一个字节都没取得才当次抛出。

**成本** O(1) 元数据构造，不复制字节。

**注意**

> `peek` 的用途是让 UTF-8 跨块扫描与协议解析不必逐字节拷贝。它不是“取得数据副本”的入口；需要副本用 `toArray()`。

### 3.13 `BufferedRead.consume(count: Int64): Unit`

**功能** 推进逻辑消费位置，不做底层读取。

**行为**

- 合法范围：`0 <= count <=` 当前已暴露且未消费的连续区间大小。重复调用按尚未消费的余量检查。
- 只推进逻辑位置，不触发填充，不改变底层物理位置，不报告也不清除待报告错误（见 3.16）。
- 典型用法：先 `peek` 扫描整段，再一次性 `consume(扫描长度)`，避免逐字节消费。

**参数** `count`：本次消费的字节数。

**返回** 无。

**异常与副作用** `count < 0` 或超过当前已暴露未消费余量抛 `IllegalArgumentException`；关闭抛 `IOException(Closed)`。成功消费使之前的 `peek` 视图失效（见 3.14）。

**成本** O(1)。

### 3.14 `peek` 视图的有效期

这是本提案最需要被明确遵守的约定，集中写在这里，其他条目只做链接。

| 操作 | 是否使已取得的 `peek` 视图失效 |
|---|---|
| `read` | 是 |
| `consume` | 是 |
| `seek` | 是 |
| `close` | 是 |
| 可能补充缓冲的下一次 `peek` | 是 |
| 具体类型改变存储或区间的操作（`write`、`reserve`、`clear`、`takeBytes`、`ensureCapacity`、`setLength`） | 是 |
| 查询 `position`/`length`/`size`/`capacity`/`bufferedBytes` | 否 |
| 空 `read`/空 `write`/`consume(0)`/`reserve(0)` | 否 |
| `toArray` | 否——它只读取当前内容生成独立快照，不改变视图所描述的区间 |

**行为** 失效意味着：该视图不再代表当前可读内容，调用方不得继续按它读取或消费。失效后视图对象本身仍可安全访问（不产生悬垂引用，GC 保证存储存活），但其内容**没有快照保证**，可能与当前状态不一致。

- `consume` 后**不得**沿用旧视图的剩余尾部；要继续扫描必须重新 `peek`。
- 需要把内容留到失效之后，必须 `toArray()` 复制。

**注意**

> 这是“临时共享视图”契约，与 Go `bufio.Reader.Peek` 的取向相同，
> 见 [Go Peek 对照 §2.4](rationale.md#24-bufioreaderpeek-的临时视图)。
> 仓颉没有借用检查，因此本契约靠文档与调用方纪律维持，而不是编译器静态拒绝；
> 代价是错误用法不会编译失败。

### 3.15 `BufferedRead.readByte(): Option<Byte>`

**功能** 高效读取单个字节。

**行为** 由 `peek`/`consume` 实现：有数据时消费一个字节并返回 `Some`，到达末尾返回 `None`。不分配单元素数组，不返回“0 表示 EOF”的歧义值。

**返回** `Option<Byte>`。

**异常与副作用** 关闭抛 `IOException(Closed)`；底层失败抛 `IOException`。

**成本** O(1)，不分配。

### 3.16 缓冲读取的待报告错误状态机

`BufferedReader` 会在填充缓存时提前触发底层读取。如果底层“先给出若干字节、再抛错”，包装器面对两个都不能放弃的东西：已经取得的字节，和已经观察到的错误。本节把全部入口的行为固定成唯一答案，3.12、3.15 与 6.1 都引用本节，不得各自规定。

**状态** 只有两个变量：缓存中未消费的有效字节数 `n`，以及是否存在待报告错误 `E`。

| 状态 | `peek()` | 非空 `read()` | `readByte()` |
|---|---|---|---|
| `n > 0`，无 `E` | 返回连续视图 | 交付已有前缀 | 消费 1 字节 |
| `n > 0`，有 `E` | 返回连续视图，**保留** `E` | 交付已有前缀，**保留** `E` | 消费 1 字节，**保留** `E` |
| `n == 0`，有 `E` | 抛 `E`，顶层 `transferred = 0`，清除 `E` | 同左 | 同左 |
| 本次填充取得 `k > 0` 后失败 | 保存这 `k` 字节与错误，返回有效视图 | 保存并交付有效前缀 | 保存并消费 1 字节 |
| 本次填充失败且 `k == 0` | **当次抛出**，顶层 `transferred = 0` | 同左 | 同左 |

**规则**

- 数据优先：只要还有已取得的有效字节，就先交付，不因为同时观察到了错误而丢弃数据。
- 报错只发生一次：`E` 在抛出后被清除，后续调用回到“无 `E`”状态，不会重复报告同一个错误。
- 空请求不参与：空 `read` 返回 0 且**不报告、不清除** `E`；`consume` 只推进消费位置，不报告也不清除 `E`；空请求同样不触发填充。
- 失败就报在当次：`k == 0` 时没有可交付的数据，延迟没有意义，因此当次抛出，不设置 `E`。
- `seek`：成功清除 `E`，失败保留 `E`。
- 直读路径（缓存为空、**不存在待报告错误 `E`**、且 `destination.size >= capacity`）不进入本状态机，直接传播目的数组的有效前缀与本次 `transferred`。**存在 `E` 时绝不走直读**：否则同一个已观察到的错误会因为目的数组大小不同而可见或不可见。
- `transferred` 恒为 0 的两种情形不同：`n == 0` 且有 `E` 时是“以前取得的字节早已交付过”，`k == 0` 当次抛出是“这次一个字节都没拿到”。两者都不得用非零值冒充进度。

**入口优先级（唯一顺序）** 每次非空 `read`、`peek`、`readByte` 都按下列顺序判定，不得重排：

1. 检查关闭状态，已关闭则报 `Closed`。
2. 空请求直接返回，不报告也不清除 `E`。
3. 缓存有数据则交付缓存；交付后若 `E` 仍在，保留到下次再报。
4. 缓存耗尽且存在 `E`：报 `E`，`transferred = 0`，清除 `E`，**本次不访问底层**。
5. 此后才选择直读（目的数组不小于容量）或填充。

第 4 步先于第 5 步，是本状态机能自洽的关键：错误是否可见不能取决于调用方给的缓冲区大小。

**为什么不能各入口自行决定**：若 `peek` 在取得部分数据后当次抛错、而 `read` 延迟报告，`Utf8Reader` 的行为就取决于它先调用哪一个——同一份输入会产生两种解码结果和两种 `Faulted` 时机。这类不一致无法靠调用方规避。

## 4. 错误模型

```cangjie
public enum IOErrorKind {
    | Closed
    | UnexpectedEof
    | WriteZero
    | InvalidData
    | LimitExceeded
    | Interrupted
    | TimedOut
    | Cancelled
    | Busy
    | BrokenPipe
    | Faulted
    | Other
}

public open class IOException <: Exception
public init(kind: IOErrorKind, message: String,
    transferred!: Int64 = 0, causes!: Array<Exception> = [])
public prop kind: IOErrorKind
public prop transferred: Int64
public prop causes: Array<Exception>

public class CopyException <: IOException
public prop readBytes: Int64
public prop writtenBytes: Int64
public prop pending: ByteView
```

### 4.1 `enum IOErrorKind`

| 构造 | 含义 | 典型来源 |
|---|---|---|
| `Closed` | 操作对象已关闭；在并发接口中也可表示所请求方向已关闭 | 任何已关闭对象上的读写、定位、刷新；`isClosed=false` 不证明每个方向可用 |
| `UnexpectedEof` | 需要更多数据时来源已结束 | `readExact` 在填满目的数组之前遇到 0 |
| `WriteZero` | 目标持续不接受任何字节 | `writeAll` 观察到返回 0 |
| `InvalidData` | 数据格式非法 | 严格 UTF-8 解码失败或 EOF 处截断、协议载荷不符 |
| `LimitExceeded` | 超过调用方给定上限 | `readToEnd`、文本行/段落上限 |
| `Interrupted` | 被系统中断 | 底层 `EINTR` 类失败 |
| `TimedOut` | 超过下层时间限制或本次异步操作的绝对截止时刻 | 网络层读写超时；[异步接口](async/interfaces.md) 的 `IOOptions.deadline`，最终返回仍须等待原请求退役 |
| `Cancelled` | 本次操作因停止请求而取消，最终退役后报告精确进度 | [异步接口](async/interfaces.md) 的令牌、操作句柄或所属任务取消，不借用 `Interrupted` |
| `Busy` | 操作槽冲突或有界后端暂不能接纳 | 本次调用自身入口拒绝时零进度、无 I/O 副作用；包装器与工具执行中传播下层 Busy 仍按各自进度规则累计，不自动重试 |
| `BrokenPipe` | 对端异常终止或放弃对应方向，使所请求方向无法继续 | [异步接口](async/interfaces.md) 的对端终态，不等同本端已关闭；正常写结束后的读尽仍是 EOF |
| `Faulted` | 对象因先前的失败进入不可继续状态 | 文本包装器解码失败后 |
| `Other` | 未分类的 I/O 失败，或聚合异常无法归纳 | 底层错误未映射到上述类别 |

### 4.2 `IOException.init`

**功能** 构造带分类与精确进度的 I/O 异常。

**行为**

- `transferred` 表示**当前公开调用**已完成的字节数，非负。`Reader` 的目的数组前缀有效，`Writer` 的相应输入前缀已被接受。它**不是**总会话累计计数，也不是可回滚承诺。
- `causes` 保存底层原因。构造时**复制**原因数组；读取 `causes` 返回快照，不暴露内部可变列表。关闭场景可以同时保存 `flush` 与 `close` 两个错误，避免一项覆盖另一项。
- **构造器始终保留显式传入的 `kind`**，不根据 `causes` 反推。`causes` 的职责是保留原因，不覆盖当前操作的错误含义。分类如何选择由产生异常的具体操作规定，见 4.6。

**参数** `kind`：错误分类；`message`：人类可读描述；`transferred`：本次已完成字节数，默认 0；`causes`：底层原因，默认空数组。

**返回** 无。

**异常与副作用** `transferred < 0` 抛 `IllegalArgumentException`。

**成本** 失败路径才发生，允许分配。成功路径不构造本类。

**注意**

> 因 `std.core.Exception.causedBy` 在当前代码树带平台条件（`stdlib/libs/std/core/exception.cj:107-115` 的 `@When[env != "ohos"]`），本设计使用自己的 `causes` 表面，不依赖它在所有平台可用。异常类型也不继承 `std.io.IOException`：`oros.io` 与 `std.io` 是两套契约。

### 4.3 `IOException.kind` / `IOException.transferred` / `IOException.causes`

**功能** 只读访问分类、本次调用进度与原因快照。

**行为** `causes` 每次访问返回独立快照数组，调用方修改它不影响异常对象。

**成本** `kind`、`transferred` O(1)；`causes` O(原因数) 复制。

**规范示例**

```cangjie
try {
    readExact(from, destination)
} catch (e: IOException) {
    // e.kind == UnexpectedEof, e.transferred == 已填好的字节数
}
```

### 4.4 `CopyException`

**功能** 复制工具的失败结果，在通用进度之上额外保存“已读出但未被接受”的字节。

**行为**

- **仅由复制工具生成**，没有公开构造器。
- `transferred == writtenBytes`，即目标已接受量。
- `pending` 保存已经从源读出、但尚未被目标接受的**连续后缀**：`readBytes - writtenBytes` 个字节，内容就是紧接着已写前缀之后的那一段。
- 使用内部工作数组时，异常直接持有该数组且 `copy` 不再复用它；使用调用方传入的工作数组时，异常路径把未写后缀复制**一次**到独立存储，调用方随后复用工作数组不会改变 `pending`。
- `kind` 继承触发它的源或目标异常 `kind`。

**返回** `readBytes` ≥ `writtenBytes` ≥ 0；`pending.size == readBytes - writtenBytes`。

**成本** 失败路径；使用调用方数组时最多复制一个工作区大小的后缀。

**注意**

> 不声称所有异常都应保留输入数据。这是 `copy` 专用的保留策略，上限为一个工作区大小。调用方若要恢复，先处理 `pending`，再继续从源读取；不要重新从源读取那一段，否则会重复。

### 4.5 参数错误与分类边界

| 情形 | 异常 |
|---|---|
| 参数为负（长度、偏移、容量、上限） | `IllegalArgumentException` |
| 视图/数组区间越界 | `IndexOutOfBoundsException` |
| 对象已关闭 | `IOException(Closed)` |
| 实际 I/O 失败 | `IOException` 及细分 `kind` |
| 格式非法 | `IOException(InvalidData)` |
| 超出调用方上限 | `IOException(LimitExceeded)` |
| 内存分配失败 | 实现定义的分配错误，**不**伪装为 `IOException` |
| 程序错误（错误参数组合以外） | 不包装成 `IOException` |

工具函数在异常中报告自己的调用边界进度：此前成功返回值之和，加上失败那一次的 `transferred`，恰好计入一次；不递归累加 `causes` 内的进度。

`readExact` 自行发现提前 EOF 时用 `UnexpectedEof`，`writeAll` 自行发现零进展时用 `WriteZero`，解码器与限额检查自行发现的错误用对应 `kind`。同为 `IOException` 类失败时，关闭聚合异常按 `flush`、`close` 的发生顺序排列原因；混入程序错误或分配失败时按下一段的规则处理。

**关闭只聚合预期的资源释放失败。** 可进入 `causes` 的是 `IOException`，以及实现按资源释放契约报告的可预期失败；程序错误（例如下层实现自身的 `IndexOutOfBoundsException`）与分配失败**不**被包装成 `IOException`：必要清理仍须执行完毕，随后按宿主异常规则向上传播原始异常，既不改写为 `Other`，也不静默吞掉。`Error` 类失败不放入 `Array<Exception>`，按宿主规则单独传播。

**两类失败混合时的顺序规则。** `close` 的失败可能来自不同阶段（排空 `flush`、释放本层、按所有权关闭下层），因此必须同时说明“顺序”和“谁赢”，否则调用方无法判断 `close` 到底报告了什么：

| 情形 | 调用方观察到什么 |
| --- | --- |
| 只有 `IOException` 类失败 | 抛一个 `IOException`；顶层 `kind` 取**首个**原因，`transferred=0`，`causes` 按发生顺序保留全部 `IOException`（含停止原因） |
| 只有程序错误／分配失败 | 必要清理执行完后，抛**首个**此类原始异常；它不进入 `causes`，也不携带 `kind`／`transferred` |
| `IOException` 先发生，程序错误后发生（例如 `flush` 失败、随后所拥有下层的 `close` 抛编程错误） | **程序错误优先**：清理完成后抛该原始异常。已发生的 `IOException` 不再作为顶层结果，也不作为 `causes` 附在它上面 |
| 程序错误先发生，`IOException` 后发生 | 程序错误优先，同上；后到的 `IOException` 不改变结论 |
| 多个程序错误 | 抛**首个**程序错误；后续程序错误不再覆盖，也不聚合（不同异常类型无法安全放进同一 `causes`） |

选择“程序错误优先”的理由是：编程错误属于调用方必须修复的缺陷，把它降级成一个可重试的 `IOException` 会让调用方按错误路径重试而非修正；同理，把程序错误塞进 `IOException.causes` 会让“关闭是否失败于 I/O”变得不可判定。代价是**同一混序下 `IOException` 的细节会丢失**：调用方需要修复程序错误后重新观察，不能从一次 `close` 同时取得两类信息。这一取舍只在失败同时跨类时生效，单一类别的诊断信息不受影响。

无论走哪一行，包装器都**仍然进入 Closed**，缓存与 pending 都已释放；失败只决定抛出什么，不改变终结状态。

### 4.6 分类选择的责任归属

构造器保留显式 `kind`（见 4.2），因此“顶层分类取什么”必须由**产生该异常的操作**逐项规定，不能由通用规则反推。
下表的适用范围为**本页同步操作**；
[异步操作](async/interfaces.md) 使用独立的取消、并发与终结分类规则，同步方法行为不变。

| 产生异常的操作 | 顶层 `kind` | `transferred` | `causes` |
|---|---|---|---|
| 本例自行检测到的违规（参数、区间、限额、零进展、提前 EOF） | 对应类别（`IllegalArgumentException`/`IndexOutOfBoundsException`/`LimitExceeded`/`WriteZero`/`UnexpectedEof`） | 本调用已完成量 | 无 |
| 透明传播底层失败（`read`/`write`/`seek`/`flush` 直接转发） | **沿用底层 `kind`** | 本调用已完成量 | 底层异常 |
| `copy` 的源或目标失败 | 沿用触发失败的 `kind` | `writtenBytes` | 触发异常的异常 |
| `close` 聚合 `flush` 与 `close` | 只有 `IOException` 类失败时取**首个**原因的 `kind`；混有程序错误／分配失败时**程序错误优先**，按 4.5 抛原始异常、不改写为 `Other` | 0 | 仅在同为 `IOException` 类失败时保留，按序排列 |
| 文本包装器在格式/限额/底层失败后**再次**读取 | 固定 `Faulted` | 0 | 首次失败异常 |
| 已关闭对象上的数据操作（`read`/`write`/`peek`/`consume`/`seek`/`position`/`length`/`flush`） | `Closed` | 0 | 无 |

`close()`、`isClosed()` 与 `bufferedBytes` 不在上表的“任何操作”之内：`close()` 幂等（第二次无操作、不抛异常），`isClosed()` 恒可查询，`bufferedBytes` 在关闭后返回 0 而不抛。把这三个也纳入 `Closed` 会与 6.6 的关闭语义直接冲突。

两条推论，用于消除常见歧义：

- **`Faulted` 不会被 `causes` 覆盖**。首次失败是 `TimedOut` 时，后续读取报的是 `Faulted`（说明“这次没有发生 I/O”），`TimedOut` 只作为原因存在。若照搬“取首个原因的 `kind`”，调用方就无法区分“这次真的又超时了”和“对象早已故障”。
- **只有 `close` 聚合和透明传播会沿用原因分类**。其余情形下，`causes` 是背景信息，不是分类来源。

## 5. 内存介质

三个内存类型都是公开 `class`，持有可变的游标或队列状态；`ByteView` 才是可复制的值类型。它们都不实现 `Resource`（无操作系统资源，读完不自动关闭），都不默认线程安全。

| 类型与能力 | 语义 |
|---|---|
| `BytesReader <: BufferedRead & ReaderAt & Seekable & Sized` | 只读，共享外部视图，独立游标 |
| `MemoryStream <: BufferedRead & ByteWriter & ReaderAt & WriterAt & Seekable & Resizable & Flusher` | 可读可写可扩，独占存储，随机访问 |
| `ByteQueue <: BufferedRead & ByteWriter` | 单线程消费式 FIFO，不可定位，不查总长度 |

### 5.1 `BytesReader`

```cangjie
public class BytesReader <: BufferedRead & ReaderAt & Seekable & Sized
public init(source: ByteView)
```

**功能** 在一个只读字节区间上提供带游标的读取。

**行为**

- 共享传入视图的底层存储，不复制、不冻结别名。
- 初始 `position = 0`，`length` 等于视图区间长度。
- `position` 可以越过 `length`；此后 `read` 返回 0，`peek` 返回空视图，`consume` 只接受 0。
- `length` 恒为视图长度，不受 `position` 影响，也不因读取而改变。
- 继承成员契约见 3.1、3.6、3.7、3.8、3.10、3.12、3.13、3.15。

**参数** `source`：只读视图，允许为空视图。

**返回** 无。

**异常与副作用** 构造不抛异常。构造后若外部修改了底层数组，通过本对象读到的是修改后的内容。

**成本** 构造 O(1)；读取 O(返回长度)，无缓冲层。

**注意**

> `BytesReader` 与 `MemoryStream` 的 `peek` 直接给出“当前位置到 `length`”的连续视图，因此可以直接交给 `Utf8Reader`，不需要再套 `BufferedReader`，也不会产生第二份预读副本。

**规范示例**

```cangjie
let data = Array<Byte>(3, repeat: 0x61)
let reader = BytesReader(ByteView(data))
data[0] = 0x62
// 读出的第一个字节是 0x62:视图与原数组有别名关系
```

### 5.2 `MemoryStream`

```cangjie
public class MemoryStream <: BufferedRead & ByteWriter & ReaderAt & WriterAt & Seekable & Resizable & Flusher
public init(capacity!: Int64 = 0)
public static func fromBytes(source: ByteView): MemoryStream
public prop capacity: Int64
public func ensureCapacity(minimum: Int64): Unit
public func toArray(): Array<Byte>
public func takeBytes(): Array<Byte>
public func clone(): MemoryStream
```

**功能** 独占自己的可扩容存储，提供随机读写的内存流。

**状态** `position`、`length`、`capacity`，不变式为 `0 <= length <= capacity`，`position` 可以大于 `length`。

**继承成员的差异**

- `read`/`readAt`：返回目的容量与当前可用内容（`length - position` 或 `length - offset`）的较小值；`position >= length` 或 `offset >= length` 时返回 0。永不阻塞。
- `write`/`writeAt`：成功时**接受整个输入**，不人为制造短写。写入覆盖当前位置内容并推进 `position`，必要时延长 `length`。`writeAt` 可扩展并补零间隙但不改变 `position`。空写即使位于 `length` 之外也不扩展数据。越尾写入的成本包含间隙补零，不是只与接受长度成正比（见 3.11 成本）。
- `seek`：O(1)，不分配；越过 `length` 允许，不补零。负目标抛 `IllegalArgumentException`，与 3.7 的接口级规定一致。
- `setLength`：扩大补零，缩小不动 `position`，重新扩大不暴露旧数据。
- `peek`/`consume`/`readByte`：行为同 `BufferedRead`，与 `position` 共用同一游标。
- `flush`：数据已写入内存，无待提交内容；不改变位置或内容。

#### 5.2.1 `init(capacity!: Int64 = 0)`

**功能** 创建空流，预分配容量。

**行为** `position = 0`、`length = 0`；`capacity` 只是初始分配量，不改变 `length`。

**参数** `capacity`：初始容量，必须 `>= 0`。

**返回** 无。

**异常与副作用** `capacity < 0` 抛 `IllegalArgumentException`。

**成本** O(capacity) 分配与清零；`capacity = 0` 不分配。

#### 5.2.2 `static func fromBytes(source: ByteView): MemoryStream`

**功能** 用一段字节创建流。

**行为** **复制一次**，`position = 0`，`length = capacity = source.size`。与来源视图**没有别名关系**：之后修改原数组不影响本流，写入本流也不影响原数组。不复制闲置容量，因为不存在闲置容量。

**参数** `source`：来源视图。

**返回** 新流。

**异常与副作用** 仅可能分配失败。

**成本** O(source.size) 一次复制。

**注意**

> 与 `BytesReader` 的对比是本设计刻意的：只读用共享视图（零复制），可写用独占副本（一次复制）。若允许可写流共享输入，外部改写会破坏“独占存储”的状态机，`setLength`、补零与 `takeBytes` 的语义都会失效。

#### 5.2.3 `prop capacity: Int64`

**功能** 当前已分配容量。

**行为** 查询，不影响 `length`/`position`；`capacity >= length` 恒成立。不承诺容量等于 `length`。

**成本** O(1)。

#### 5.2.4 `ensureCapacity(minimum: Int64): Unit`

**功能** 保证容量至少为 `minimum`，用于预知规模时避免多次增长。

**行为** 绝对下限，与 `position` 无关。`minimum` 为 0 或不大于当前 `capacity` 时**无任何动作**，不改变 `length`、`position`、`capacity` 语义。需要更大容量时按几何策略增长。

**参数** `minimum`：目标最小容量。

**返回** 无。

**异常与副作用** `minimum < 0` 抛 `IllegalArgumentException`。

**成本** 未增长时 O(1)；增长时 O(新容量) 分配并复制有效数据一次。

#### 5.2.5 `toArray(): Array<Byte>`

**功能** 取得全部有效内容的独立快照。

**行为** 复制 `length` 个字节，**不是**从 `position` 开始的后缀；复制一次，返回值与流无别名关系。不改变 `position`/`length`。

**返回** 长度为 `length` 的新数组。

**成本** O(length)。

#### 5.2.6 `takeBytes(): Array<Byte>`

**功能** 转移全部有效内容并清空流。

**行为** 返回长度为 `length` 的数组，同时把流恢复为空状态：`length = 0`、`position = 0`、`capacity = 0`。之后对原流的写入不改变返回值。连续存储时 O(1) 转交（返回数组可能保留更大的底层分配），必要时只做一次整理复制。本操作使旧 `peek` 视图失效，且**不承诺**旧视图与返回数组之间没有别名。

**返回** 内容数组。

**异常与副作用** 仅可能分配失败。

**成本** 通常 O(1)；需要整理时 O(length)。

**注意**

> 不得实现为“先复制成新数组，再交给另一个复制构造器”；那会多一次整段复制，违背本方法的存在理由。

#### 5.2.7 `clone(): MemoryStream`

**功能** 复制一份独立流。

**行为** 复制有效数据**一次**，保留 `position`；`capacity` 只保证足够容纳 `length`，不复制闲置容量。副本与原流无别名。

**返回** 新流。

**成本** O(length)。

#### 5.2.8 规范示例

```cangjie
let stream = MemoryStream.fromBytes(ByteView("abc"))
stream.seek(SeekFrom.Begin(1))
stream.write(ByteView("X"))
// length == 3, position == 2, 内容为 "aXc"
stream.seek(SeekFrom.Begin(5))     // 不扩展,length 仍为 3
// stream.read(...) 返回 0
stream.write(ByteView("Y"))        // 补零间隙后写入
// 内容为 a X c 0 0 Y, position == length == 6
```

### 5.3 `ByteQueue`

```cangjie
public class ByteQueue <: BufferedRead & ByteWriter
public init(capacity!: Int64 = 0)
public prop size: Int64
public prop capacity: Int64
public func reserve(additional: Int64): Unit
public func clear(): Unit
public func toArray(): Array<Byte>
public func takeBytes(): Array<Byte>
```

**功能** 单线程消费式 FIFO 字节队列：写入追加在尾部，读取从头部消费。

**行为** 采用环形数组：写入追加在尾部，`read`/`consume` 推进 head 并复用空间，不在“读一字节再写一字节”时搬移剩余数据。`peek` 只返回从 head 开始的**连续**可读区间；区间跨数组末尾时，消费第一段后再 `peek` 第二段。

不实现 `Seekable`、`Sized`、`Resizable`：队列没有可按偏移随机访问的位置，`length` 这类“总长度”概念会与“尚未读出的字节数”混淆。因此不提供 `length`，只提供 `size`。

**继承成员的差异**

- `read`：非空请求返回 `min(destination.size, size)`；空队列返回 0，`peek` 返回空视图。之后再次写入可以开始**新一次**读取，不是“稍后再来”状态。
- `write`/`writeByte`：总空闲容量不足时按几何策略自动增长，**成功接受全部输入**；不返回 0。
- `consume`/`readByte`：推进 head，行为同 `BufferedRead`。

#### 5.3.1 `init(capacity!: Int64 = 0)`

**功能** 创建空队列，预分配容量。

**参数** `capacity`：初始容量，`>= 0`。

**异常与副作用** `capacity < 0` 抛 `IllegalArgumentException`。

**成本** O(capacity) 分配。

#### 5.3.2 `prop size: Int64`

**功能** 尚未读出的字节数。

**行为** 查询，不改变任何状态。`0 <= size <= capacity`。

**成本** O(1)。

**注意**

> `size` 不是 `length`。队列不实现 `Sized`，避免调用方把“还能读多少”误解为“总容量”或“已写入总量”。

#### 5.3.3 `prop capacity: Int64`

**功能** 当前已分配容量。

**成本** O(1)。

#### 5.3.4 `reserve(additional: Int64): Unit`

**功能** 提前安排容量增长。

**行为** `additional` **相对于未消费量**：保证在不搬移更多数据的前提下，还能容纳 `additional` 个字节。`reserve(0)` 无条件不扩容。增长时把未消费的一段或两段数据各复制一次到新数组并重置 head。

**参数** `additional`：相对于 `size` 的额外容量，必须 `>= 0`。

**返回** 无。

**异常与副作用** `additional < 0` 抛 `IllegalArgumentException`。

**成本** 未增长 O(1)；增长 O(size + additional)。

**注意**

> `reserve` 只是增长策略的显式触发点，不是调用 `write` 的必要前置。`write` 在容量不足时自行增长。

#### 5.3.5 `clear(): Unit`

**功能** 清空逻辑内容，保留容量。

**行为** `size` 变为 0，head 复位，`capacity` 保留。不承诺安全擦除（旧字节可能仍在存储中）。使旧 `peek` 视图失效。

**成本** O(1)。

#### 5.3.6 `toArray(): Array<Byte>`

**功能** 未消费内容的一次顺序快照。

**行为** 复制 `size` 个字节，顺序即读取顺序（跨尾部时先尾后头）。不改变队列状态。

**成本** O(size)。

#### 5.3.7 `takeBytes(): Array<Byte>`

**功能** 转移未消费内容并清空队列。

**行为** 返回长度为 `size` 的数组，同时 `size = 0`、`capacity = 0`、head 复位；之后对原队列的写入不改变返回值。内容跨尾部时只整理复制**一次**到结果数组。使旧 `peek` 视图失效，不承诺旧视图与返回数组无别名。

**成本** 连续时 O(1) 转交，跨尾部时 O(size)。

#### 5.3.8 规范示例

```cangjie
let queue = ByteQueue()
queue.write(ByteView("ab"))
let one = queue.readByte()          // Some(0x61)
queue.write(ByteView("cd"))
// 未消费内容为 "bcd",size == 3
```

### 5.4 `ByteQueue` 不是管道

**行为** 队列空时 `read` 返回 0，`peek` 返回空视图。它没有“等待生产者”的状态，也没有 `endInput`。给 `Utf8Reader` 喂入只含半个 UTF-8 rune 的队列内容时，尾部那半个 rune 就是**截断输入**，按 `InvalidData` 报告，而不是等到以后 feed 补齐。

**注意**

> 连续生产者应提供一个等待数据、并能表达真实 EOF 的阻塞 `Reader`，而不是分批喂同一个队列再期望解码器跨批暂停。增量 feed 式解码器不在本次设计范围内。

## 6. 缓冲与组合

```cangjie
public class BufferedReader<R> <: BufferedRead & Resource where R <: Reader
public init(input: R, capacity!: Int64 = 8192, leaveOpen!: Bool = true)
public prop bufferedBytes: Int64

public class BufferedWriter<W> <: ByteWriter & Flusher & Resource where W <: Writer
public init(output: W, capacity!: Int64 = 8192, leaveOpen!: Bool = true)
public prop bufferedBytes: Int64

public class ChainReader<R> <: Reader where R <: Reader
public init(inputs: Array<R>)

public class LimitedReader<R> <: Reader where R <: Reader
public init(input: R, limit: Int64)
public prop remainingLimit: Int64
```

条件扩展（编译期判定，不用运行期 `canSeek` 开关）：

```cangjie
extend<R> BufferedReader<R> <: Seekable where R <: Seekable
extend<R> BufferedReader<R> <: Sized where R <: Sized
extend<W> BufferedWriter<W> <: Seekable where W <: Seekable
extend<W> BufferedWriter<W> <: Sized where W <: Seekable & Sized
```

关闭与 `flush` 的下层传播**不**用条件扩展，而是运行期接口判定：关闭时判断底层是否为 `Resource`，显式 `flush` 时判断底层是否为 `Flusher`。这是资源清理与传播，不是用一个布尔值假装对象具备它并不具备的定位能力——定位与长度仍由上面的静态条件扩展提供。

### 6.1 `BufferedReader`

**功能** 为任意 `Reader` 增加预读缓冲，并暴露连续可读区。

**行为**

- **快速路径**：缓存中已有数据时，尽快返回已有有效前缀，不为填满调用方数组而继续等待下一批。
- **直读路径**：缓存为空、无待报告错误、且 `destination.size >= capacity` 时，直接让底层读入调用方数组，不经过缓存。存在待报告错误时先按 3.16 报告，不走直读。
- **填充路径**：其余情况只补充**一批**缓存，再从中交付。
- **预读错误延迟报告**：底层“先给出部分字节、随后抛错”时，先缓存有效前缀并记住待报告错误；缓存耗尽后的下一次非空 `read`、`peek` 或 `readByte` 才报该错误，`transferred = 0`，随后清除待报告状态。`peek` 不把底层预读量冒充调用方消费量。大块直读绕过缓存时直接传播目的数组的有效前缀和本次 `transferred`。完整状态机见 3.16，所有入口共用一套规则。
- `peek`/`consume`/`readByte` 与 `position` 共用同一逻辑位置；`consume` 与 `read` 等价于“跳过 / 复制”同一段缓存。

#### 6.1.1 `init(input: R, capacity!: Int64 = 8192, leaveOpen!: Bool = true)`

**功能** 包装一个来源。

**参数** `input`：底层来源；`capacity`：预读缓冲字节数；`leaveOpen`：关闭本对象时是否保留底层。

**异常与副作用** `capacity <= 0` 抛 `IllegalArgumentException`。构造不读取底层。

**成本** O(capacity) 一次分配。

**注意**

> 8192 是**设计初始默认值**，不是经 benchmark 证明的最优值。需要不同值时必须显式传入。

#### 6.1.2 `prop bufferedBytes: Int64`

**功能** 已预读但尚未被调用方消费的字节数。

**行为** 查询，不影响缓存与位置。关闭后为 0。

**成本** O(1)。

**注意**

> 这是诊断量，不是 `length`。它不表示底层还剩多少数据。

#### 6.1.3 位置与长度

**行为**

- `position` 等于**底层位置减未消费预读量**。
- 相对定位（`Current`）以这个逻辑位置为基准。目标落在现有缓存区间内时可以只改游标，不需要底层定位；否则底层定位成功后失效缓存。
- `length`/`position` 查询**保留**缓存，不丢弃预读。
- 成功 `seek` 清除待报告的读取错误；失败 `seek` 保留它。
- EOF 不是永久禁止再次读取的状态：可增长的来源在末尾之后仍可能返回数据。

**注意**

> 缓存的存在使 `position` 必须扣减预读量。若照搬“`position` 就是底层游标”的实现，逻辑位置会比调用方实际消费的位置更大。

### 6.2 `BufferedWriter`

**功能** 为任意 `Writer` 增加写出缓冲。

**行为**

- 记录已接受但尚未提交的字节（pending）。
- `position` 等于底层 `position` 加 pending 字节数。
- pending 为空时 `length` 就是底层 `length`；pending 非空时为 `max(底层 length, 底层 position + pending 字节数)`。因此越尾 `seek` 不虚增长度。
- **直写路径**：`source.size >= capacity` 时，先提交旧 pending，再绕过本层缓存直接写底层，并如实返回短写计数。
- **缓冲路径**：普通写入为腾出空间只转交**自身** pending，不因此调用下层 `flush`。
- **失败恢复**：部分失败只移除已被底层接受的前缀，未提交后缀保留；显式重试 `flush` 不重复已提交前缀。对象仍可用，后续接受的数据排在旧 pending 之后。
- **进度归属**：为本次 `write` 提交“以前的 pending”时若失败，本次 `write` 的 `transferred` 必须是 **0**；旧缓冲的提交进度放在 `causes` 中，不能冒充新输入的接受量。

#### 6.2.1 `init(output: W, capacity!: Int64 = 8192, leaveOpen!: Bool = true)`

**功能** 包装一个目标。

**参数** `output`：底层目标；`capacity`：缓冲字节数；`leaveOpen`：关闭本对象时是否保留底层。

**异常与副作用** `capacity <= 0` 抛 `IllegalArgumentException`。构造不写入底层。

**成本** O(capacity) 一次分配。

#### 6.2.2 `prop bufferedBytes: Int64`

**功能** pending 字节数，即已接受但尚未提交的量。

**行为** 查询不触发 `flush`。关闭后为 0。

**成本** O(1)。

#### 6.2.3 `BufferedWriter.flush()`

**功能** 在循环中清空 pending，再向下层传播。

**行为** 先把 pending 逐段写完（处理短写），pending 清空后，若底层是 `Flusher` 则调用其 `flush`。下层不是 `Flusher` 时没有该动作。

**异常与副作用** `transferred` 只统计**本次从本层 pending 交给下层**的字节数；下层 `flush` 的进度是另一层边界，只保留在 `causes`。失败后对象仍可用。

#### 6.2.4 `BufferedWriter.seek(from)`

**功能** 定位前先提交已接受的写入。

**行为**

- 先 `flush` 自身 pending。**flush 失败则不调用底层 `seek`**。
- `Begin`：使用绝对目标。
- `Current`：在 flush **之前**取本包装器的逻辑 `position`，检查相加结果，再转换成绝对 `Begin`。
- `End`：在**成功 flush 之后**调用底层 `End`，以当时的文件终点为基准。因此不要求只有 `Seekable` 的底层额外具备 `Sized`。
- 没有外部并发修改时，这个终点等于调用前的逻辑 `length`；查询本身不 `flush`。

**异常与副作用** 底层 `seek` 最终失败时，逻辑 `position` 保持在 flush 之后的实际状态，且**先前 flush 的外部效果不回滚**。

**注意**

> 这是“缓冲输出上的 seek 可以先提交已接受的写入”的直接后果：`seek` 之前接受的字节已经成为数据，即使最终的定位请求失败。

#### 6.2.5 `BufferedWriter.length`

**功能** 逻辑总长度，包含 pending。

**行为** 仅当 `W <: Seekable & Sized` 时通过条件扩展提供。规则见 6.2 第三条。

**注意**

> 只 `Seekable` 而不 `Sized` 的底层不暴露 `length`，因为我们无法在不依赖 `End(0)` 往返的情况下给出这个量。用 `position` 与 pending 反推是不可靠的。

#### 6.2.6 规范示例

```cangjie
// 底层 position == length == 10
writer.write(ByteView("xyz"))     // 接受 3 字节
// 逻辑 position == 13,逻辑 length == 13,物理 length 仍为 10
writer.seek(SeekFrom.Begin(0))    // 先提交待写字节,再定位
```

### 6.3 `ChainReader`

**功能** 按顺序读完之后再读下一个来源。

```cangjie
public class ChainReader<R> <: Reader where R <: Reader
public init(inputs: Array<R>)
```

**行为**

- **复制输入引用数组**，不复制流内容，不关闭成员。
- 允许空数组：直接返回 EOF（0）。
- 每个成员首次返回 EOF（0）后**永久推进**到下一成员，不再回访，也不等待它后来追加数据。
- 同质来源保留泛型 `ChainReader<ConcreteReader>`；异质来源显式构造 `Array<Reader>` 并使用 `ChainReader<Reader>`，不假设泛型数组自动协变。
- 只提供 `Reader`，不伪造跨来源的定位或总长度。

**参数** `inputs`：来源数组，允许为空。

**返回** 无。

**异常与副作用** 构造不抛异常。读取时成员的失败原样传播，不做重试或跳过。

**成本** 每次读取至少有 O(1) 分派，无内部缓冲。一次调用可能连续跳过 k 个已 EOF 的成员，因此包含 k 次来源检查与委派。

### 6.4 `LimitedReader`

**功能** 限制最多能读取的字节数。

```cangjie
public class LimitedReader<R> <: Reader where R <: Reader
public init(input: R, limit: Int64)
public prop remainingLimit: Int64
```

**行为**

- 不读取超过 `limit` 个字节；达到上限后返回 0（表现为 EOF），但**不**怀疑来源真的结束。
- `limit = 0` 时立即 EOF。
- 借用来源、不关闭它、不暴露 `seek` 或总长度。
- `remainingLimit` 是**剩余允许读取量**，不是已知可读数据量。

**参数** `input`：来源；`limit`：允许通过的最大字节数，`>= 0`。

**异常与副作用** `limit < 0` 抛 `IllegalArgumentException`。

**成本** O(1) 计数。

**注意**

> 与 `BufferedReader` 的组合顺序是强制的：限额必须在预读缓冲的**内侧**，即 `BufferedReader(LimitedReader(raw, N))`。若把 `LimitedReader` 套在缓冲器外侧，缓冲器已经预读的字节会越过 N 才被计数。

### 6.5 不得绕过包装器操作底层

包装器为“当前逻辑流”维护着状态：输入侧的未消费预读，输出侧的待提交 pending。这些状态只有在**包装器的读写是访问该底层的唯一途径**时才有效。

**约束** 包装器负责当前逻辑流期间，调用方不得通过底层对象自己的引用或任何别名，对同一底层执行 `read`、`write`、`seek`、`setLength`、`close`，也不得让另一个包装器去访问它。

**为什么不能只靠公式兜底**：输入侧 `position` 定义为“底层位置减未消费预读量”。这条公式假定底层位置只由本包装器推进。

```text
raw 内容为 abcdefgh
br = BufferedReader(raw, capacity: 8)
br.read(destination[1])        → 交付 a
  此时 raw.position = 8, 未消费预读 = 7, br.position = 1
调用方绕过包装器: raw.seek(Begin(0))
  再按公式: br.position = 0 - 7 = -7     ← 无意义的负数
```

输出侧同理：绕过包装器定位后继续写入，会把旧 pending 提交到**新的**位置，而调用方以为自己在原位置写。

**`leaveOpen` 不涉及这件事**：它只规定关闭责任的归属，不表示“底层可以随意交错使用”。`leaveOpen: true` 下包装器仍然拥有该逻辑流的状态。

**不引入锁**：本约束是使用规则，不是并发保证。包装器实例本来就不默认线程安全；这条规则约束的是**单线程下的别名访问**，因为即使串行执行也会破坏状态一致性。

**替代做法**：需要换底层就重新组合包装器（本提案不提供 `reset`，见 [rationale.md](rationale.md) 第 8 节）；需要同时访问同一文件的两个区域，用 `readAt`/`writeAt`，或各自打开独立句柄。

### 6.6 关闭语义

适用于 `BufferedReader` 与 `BufferedWriter`。

**行为**

- 包装器拥有**自己**的关闭状态；`leaveOpen = true` 时借用底层，`false` 时在底层是 `Resource` 的情况下关闭它。底层不是 `Resource` 时只结束包装器自己的生命周期。
- `close()` 幂等，第二次无操作。
- 关闭后 `read`、`write`、`peek`、`consume`、`seek`、`position`、`length`、`flush` 一律报 `Closed`；`isClosed()` 可查询；`bufferedBytes` 归零。
- **输出侧**：先尝试 `flush`。即使失败，只要拥有底层就继续尝试关闭底层，最后进入 Closed 并释放本层缓存，聚合两个原因（`flush` 在前）。不保留可重试 pending。
- **输入侧**：丢弃本层预读区。即使底层 `close` 失败，包装器最终也进入 Closed 并释放自身缓存。`leaveOpen` 只保留底层资源，**不承诺**把物理游标退回逻辑位置，也不承诺把预读字节送回非 seekable 的源。
- 同一有共享游标的底层不能同时被两个独立输入/输出缓冲器交错访问；实例无内部并发保证。双工 socket 两个方向的独立收发**不是**“必须有两个文件游标”的证据。

**注意**

> 需要重试数据提交的调用方必须**先显式 `flush`**，处理失败后再 `close()`。关闭不是“最后再来一次 flush”的机会，它只做尽力而为的收尾并如实报告。

## 7. 整段工具函数

```cangjie
public func readExact<R>(from: R, destination: Array<Byte>): Unit where R <: Reader
public func writeAll<W>(to: W, source: ByteView): Unit where W <: Writer
public func readToEnd<R>(from: R, maxBytes!: Int64): Array<Byte> where R <: Reader
public func copy<R, W>(from: R, to: W): Int64 where R <: Reader, W <: Writer
public func copy<R, W>(from: R, to: W, buffer!: Array<Byte>): Int64 where R <: Reader, W <: Writer
public func remaining<R>(from: R): Int64 where R <: Reader & Seekable & Sized
```

全部工具**不依赖默认的 `seek` 或 `length`**：除 `remaining` 外，约束里没有 `Seekable`/`Sized`。

### 7.1 `readExact`

**功能** 循环读取直到填满目的数组。

**行为** 反复 `read`，累加直到 `destination` 填满。每次只提交尚未填充的目的后缀，短读被循环吸收。提前遇到 0 时抛 `UnexpectedEof`，`transferred` 等于已填好的字节数。不等待未来追加。

**参数** `from`：来源；`destination`：目的数组。

**返回** 无。

**异常与副作用** 底层错误聚合本次工具调用的累计进度后抛出；不无条件重试 `Interrupted`/`TimedOut`/`Other`，也不把失败当 EOF。提前 EOF 用 `UnexpectedEof`。

**成本** 非空请求至少调用底层一次，次数取决于短读粒度；空请求调用底层零次。

**注意**

> 全局 `readExact` 的空目标（`destination.size == 0`）**无条件成功且不调用底层**，也不检测底层是否已关闭。这是明确的无工作约定，与“直接调用包装器 `read` 时空请求先检查生命周期”不同。

### 7.2 `writeAll`

**功能** 循环写入直到全部提交。

**行为** 反复 `write`，遇到短写继续；返回 0 时抛 `WriteZero`。不忙等。

**参数** `to`：目标；`source`：待写入视图。

**返回** 无。

**异常与副作用** 底层错误聚合累计进度；零进展用 `WriteZero`，`transferred` 为此前已接受量。不无条件重试。

**成本** 非空请求至少调用底层一次，次数取决于短写粒度；空请求调用底层零次。

**注意**

> 空源（`source.size == 0`）无条件成功且不调用底层，与 7.1 的空目标规则对称。

### 7.3 `readToEnd`

**功能** 读到末尾，返回全部剩余字节，带强制上限。

**行为**

- **必须显式传 `maxBytes`**，没有无参形式。
- 不需要 `Seekable`：逐块累积，最后取走存储，避免结尾再做一次整段复制。
- 为区分“刚好达到限制并 EOF”与“超限”，达到限制时最多额外读**一个字节**：读到 EOF 则成功；有额外字节则抛 `LimitExceeded`，`transferred` 包含这一字节。
- 超限**不返回**部分数组或探测字节；需要保留部分数据的调用方自行用 `read`/`copy` 管理目标。
- `maxBytes = 0` 仍需 EOF 探测：非空输入抛 `LimitExceeded(transferred = 1)`，该字节已被消费，不由工具撤销。

**参数** `from`：来源；`maxBytes`：允许返回的最大字节数，`>= 0`。

**返回** 长度为 `0 .. maxBytes` 的字节数组。

**异常与副作用** `maxBytes < 0` 抛 `IllegalArgumentException`；超限抛 `IOException(LimitExceeded)`；底层错误聚合进度后抛出。

**成本** O(返回长度) 空间，读写各一次；结束时无额外整段复制。

**注意**

> `maxBytes = 0` 的 `LimitExceeded(transferred = 1)`**不是**零 I/O：已经消费了来源的一个字节。工具不做撤销，来源也没有通用的回退能力。

### 7.4 `copy`

**功能** 把来源读到末尾，同时写入目标，返回写入字节总数。

**行为**

- 循环 `read` + `writeAll`，累计目标接受量。
- **既不 `flush` 也不 `close`** 任何一方。
- 默认分配**一次** 8192 字节工作数组；带 `buffer!` 的重载复用调用方非空数组。
- 成功返回写入目标的总字节数。
- 失败抛 `CopyException`（`readBytes`、`writtenBytes`、`pending` 见 4.4）：源或目标失败都如此。源 `read` 报错且附有部分数据时，**不自动**写这些数据，而是交由 `pending` 保留；调用方恢复时先处理 `pending`，再继续读源。
- 计数使用受检算术，不因溢出产生负进度。

**参数** `from`：来源；`to`：目标；`buffer!`：可复用工作区，必须非空。

**返回** 目标接受的总字节数。

**异常与副作用** `buffer!` 为空数组抛 `IllegalArgumentException`；失败抛 `CopyException`。

**成本** O(总字节数) 传输，额外一次工作区分配（默认重载）或零分配（复用重载）。

**注意**

> 使用调用方数组的失败路径会把未写后缀复制一次到独立存储，因此调用方随后复用工作区不会改变 `pending`。使用内部数组时异常直接持有该数组，不再复制。

### 7.5 `remaining`

**功能** 从当前位置到末尾还剩多少字节。

**行为** 返回 `max(0, length - position)`，是两个逻辑查询的派生量。

**参数** `from`：同时具备 `Reader`、`Seekable`、`Sized` 的对象。

**返回** 非负 `Int64`。

**异常与副作用** 只读查询，不移动位置、不消费数据、不 `flush`；查询失败按各查询自己的规则报错。

**成本** O(1)（两次查询）。

**注意**

> 不保证并发快照，也**不**通过 `seek(End(0))` 再回退的方式计算——那会破坏未提交缓冲与预读，并且在只读来源上产生不必要的定位。

### 7.6 计数范围与停止政策

所有计数与偏移是 `Int64`，因此存在表示上界。**受检算术只排除回绕，不回答“上界处怎么停”**，本节给出唯一答案。

**规则**

1. **先缩请求，再执行 I/O**。累计量接近 `Int64.Max` 时，必须在发起读写**之前**把请求量缩小到剩余表示空间以内，不得先读再检测溢出。理由：溢出发生时来源已经前进，异常的 `transferred` 无法表示精确值。
2. **达到上界后不得为探测 EOF 多读一个字节**。`readToEnd` 的“多探测 1 字节”策略在剩余空间为 0 时不适用。
3. **耗尽分类**：范围耗尽报 `IOException(LimitExceeded)`，`transferred` 为本调用已完成量。它与“调用方给定上限”共用同一个 `kind`，因为两者对调用方的含义相同：不是 I/O 失败，而是不能继续。
4. **派生表达式统一处理**：`offset + size`、`size + additional`、`position + pending`、`length - position` 等一律用减法形式判定，或先做上界比较再相加。任何因相加溢出而放行的实现都是缺陷。
5. **写入侧的额外检查**，按实例实际具备的能力分档，不得要求普通 `Writer` 提供它没有的 `position`：

| 实例 | 检查内容 |
|---|---|
| 底层具备 `Seekable`（`W <: Seekable`） | 逻辑位置不超 `Int64.Max`：`底层.position + pending + 新输入`（`底层.position` 是物理位置，`pending` 尚未提交，二者相加才是提交后的物理位置；不要误读成包装器的逻辑 `position`，它已经包含 pending） |
| 普通 `Writer`（如 TCP、管道） | 只检查本层 pending 长度与本次调用计数的可表示范围；不引入“流累计位置”概念 |
| `MemoryStream.writeAt` | `offset + source.size` |
| `ByteQueue.write`/`reserve` | `size + additional` |

检查失败时不改变任何状态。缺少 `position` 不是缺陷，也不是跳过检查的理由：没有位置的流按第二档处理即可。

**为什么不写成“实现自由”**：如果允许“读到溢出才发现”，同一份输入在不同实现上会产生不同的 `transferred`，而 `transferred` 是调用方恢复的直接依据。上界处的行为必须可预测，即使实际很难达到。

## 8. UTF-8 文本层

```cangjie
public class Utf8Reader<R> <: Resource where R <: BufferedRead
public init(input: R, leaveOpen!: Bool = true)
public func readRune(): Option<Rune>
public func readLine(maxBytes!: Int64): Option<String>
public func readUntil(delimiter: Rune, maxBytes!: Int64, includeDelimiter!: Bool = true): Option<String>
public func readToEnd(maxBytes!: Int64): String
public func runes(): Iterator<Rune>
public func lines(maxBytes!: Int64): Iterator<String>

public class Utf8Writer<W> <: Flusher & Resource where W <: Writer
public init(output: W, leaveOpen!: Bool = true)
public func write(text: String): Unit
public func writeRune(value: Rune): Unit
public func writeLine(text: String): Unit
```

只设计**严格 UTF-8**：名称直接体现这一点。没有足够的第二种字符介质契约，不新增空泛的字符 `Reader`/`Writer` 继承体系，也不设计插件式编码框架。

`Utf8Reader` 只包装 `BufferedRead`，**不再偷偷创建第二层缓冲**。`BytesReader`、`MemoryStream`、`ByteQueue` 可直接接入；只有裸 `Reader` 需要显式套 `BufferedReader`。

### 8.1 `Utf8Reader.init(input: R, leaveOpen!: Bool = true)`

**功能** 在一个 `BufferedRead` 之上建立严格 UTF-8 解码器。

**参数** `input`：字节来源；`leaveOpen`：关闭本对象时是否保留来源。

**异常与副作用** 无前置读取；构造不做解码。

**成本** O(1)，不分配缓冲（缓冲由 `input` 提供）。

### 8.2 解码契约

- 严格拒绝非法 UTF-8 与 EOF 处截断的编码序列，报 `InvalidData`。
- 跨块解码只需最多 **4 字节**的编码暂存。
- 不把 NUL 当结束符：NUL 是合法字符 U+0000，正常解码。
- 不忽略短读。
- BOM 作为 U+FEFF 保留，不自动剥离，不自动探测其他编码。

### 8.3 `readRune(): Option<Rune>`

**功能** 读取一个字符。

**行为** 返回 `Some(rune)`；到达末尾返回 `None`。跨多次底层短读拼出一个完整 rune。

**返回** `Option<Rune>`。

**异常与副作用** 非法或截断编码抛 `IOException(InvalidData)`，`transferred` 为本次已消费的源字节数；失败后本对象进入 `Faulted`（见 8.8）。

**成本** O(rune 字节数)，通常 1–4 次字节访问。

### 8.4 `readLine(maxBytes!: Int64): Option<String>`

**功能** 读取一行。

**行为**

- 支持 LF（`\n`）、CRLF（`\r\n`）、单个 CR（`\r`）三种行结束符，返回值**去除一次**实际的行结束符。
- 空行返回 `Some("")`，与 EOF 的 `None` 区分。
- 末尾没有换行符的最后一行仍返回 `Some`。
- 最后一个换行符之后**不**凭空再生成一个空行。
- CRLF 的 CR 与 LF 可以跨缓冲区。读到 CR 后用 `peek` 检查下一个字节：**仅** LF 会被继续消费；非 LF 保留给下一次文本读取。
- `maxBytes` 统计返回内容的 UTF-8 字节数，**不计**被移除的行结束符。
- 超限检查最多读到第一项导致结果超限的**完整 rune**，不能无界扫描到下一个分隔符。

**参数** `maxBytes`：返回内容的最大 UTF-8 字节数，`>= 0`。

**返回** `Option<String>`。

**异常与副作用** `maxBytes < 0` 抛 `IllegalArgumentException`；超限抛 `IOException(LimitExceeded)`，`transferred` 为本次实际消费的源字节数（含已经消费的行结束符，它不仅是被移除的返回内容）；非法编码抛 `InvalidData`；底层失败传播。

**成本** O(行长)。

**注意**

> 裸 CR 位于当前数据末尾时，`readLine` 可能**阻塞等待**下一个字节或 EOF，才能判定后面是否有 LF。这是同步阻塞接口的直接后果，不是缺陷。该预读若失败，本次 `readLine` 失败，不把错误伪装成“输入已结束”。

### 8.5 `readUntil(delimiter: Rune, maxBytes!: Int64, includeDelimiter!: Bool = true): Option<String>`

**功能** 读到指定分隔符。

**行为**

- 找到 `delimiter` 时**消费**它。
- `includeDelimiter = true` 时返回值包含分隔符，`false` 时不含。
- 没有分隔符但先读到内容再 EOF，返回已读内容。
- **只有起始即 EOF** 才返回 `None`。
- `maxBytes` 统计返回内容；是否计入分隔符由 `includeDelimiter` 决定。
- `includeDelimiter = false` 且分隔符位于起始处时，`maxBytes = 0` 可以成功返回 `Some("")`；`includeDelimiter = true` 时同一分隔符计入返回内容限额。

**参数** `delimiter`：分隔字符；`maxBytes`：返回内容字节上限；`includeDelimiter`：是否保留分隔符。

**返回** `Option<String>`。

**异常与副作用** 同 8.4。

**注意**

> 不保留旧的任意谓词 `readUntil(predicate)` 重载。需要按谓词切分时，用 `runes()` 组合自己的逻辑，语义在调用方一侧显式可见。

### 8.6 `readToEnd(maxBytes!: Int64): String`

**功能** 读取剩余全部文本。

**行为**

- 零上限仍需检查 EOF。
- 超限时最多消费到**第一枚使返回内容越界的完整 rune**。
- 非法编码先按严格解码规则报 `InvalidData`，不用超限掩盖格式错误。格式错误的判定优先于限额判定。

**参数** `maxBytes`：返回文本的最大 UTF-8 字节数，`>= 0`。

**返回** 解码后的字符串。

**异常与副作用** 同 8.4。

**成本** O(返回文本字节数)。

**注意**

> 文本版与字节版的超限行为不同：字节版只多探测 **1** 个字节，文本版要多消费一整个 rune 才能确认越界。上限 3、输入 `abc` 后接一个四字节 rune 时，文本版 `LimitExceeded` 的 `transferred = 7`，字节版为 4。差异来自“文本必须以完整 rune 为单位判定”。

### 8.7 `runes(): Iterator<Rune>` / `lines(maxBytes!: Int64): Iterator<String>`

**功能** 把读取包装成迭代器。

**行为**

- 共享同一个读取位置，不生成可重复遍历的快照。
- 不拥有、不自动关闭来源。
- 首次返回 `None` 后，该迭代器保持结束状态，不因来源以后追加而复活；需要新一次遍历时重新取得迭代器。

**参数** `maxBytes`（仅 `lines`）：每行的内容上限。

**返回** 迭代器。

**异常与副作用** 迭代时按 8.3/8.4 的规则报错。

**注意**

> 文本类型**不提供** `position`、`length`、`seek`。文本层的偏移是“多少个字节”，在没有字符边界信息时不能安全地表达为字符位置；必须按字节定位的调用方使用字节层，并在已知 UTF-8 边界处重建文本 `Reader`。

### 8.8 `Faulted` 状态

**功能** 保证解码失败后不在未知编码边界上继续解码。

**行为**

- 格式、限额或底层 I/O 失败**并已向文本层抛出**后，`Utf8Reader` 进入 `Faulted`。若底层只是“交付了部分字节并保留了一个待报告错误”（3.16），解码可以继续消费这批字节，直到该错误真正被抛出才算失败。
- 进入 `Faulted` 的那一次调用抛出**原始** `kind`（例如 `InvalidData`）；此后的读取一律报 `Faulted`，`transferred = 0`，原始错误作为 `causes` 中的原因保留（分类规则见 4.6）。
- “首次失败用原分类、后续用 `Faulted`”是刻意的：调用方需要能区分“这次真的又发生了 I/O 失败”和“对象早已故障，这次没有触碰任何 I/O”。
- `close` 仍然有效。
- **参数校验错误不进入** `Faulted`（例如 `maxBytes < 0`）。

**注意**

> 出现半个 rune 后继续解码，会把后续字节当成新 rune 的起始，产生静默的数据错位。因此宁可在第一次失败处停下。

### 8.9 `Utf8Writer`

**功能** 把字符与字符串按 UTF-8 写给任意 `Writer`。

**行为**

- `write(text)`：用 `ByteView(text)` 直接访问字符串已有的 UTF-8 表示，再由 `writeAll` 提交，**不先 `toArray()` 复制**。
- `writeRune(value)`：把字符编码为 UTF-8。编码复用每实例至多 **4 字节**的暂存区，不为每个 rune 新建数组；暂存区不留待 `flush` 提交。
- `writeLine(text)`：固定附加 LF（`\n`），**不**隐式采用主机换行符，**不**自动 `flush`。分别提交正文和 LF，不为拼接换行而复制整段文本。
- `flush()`：把提交责任向下传播——底层是 `Flusher` 时调用其 `flush`，否则为无操作。
- **无内部字节缓冲**：不额外内建跨调用积累数据的缓冲。需要更大粒度时由调用方组合 `BufferedWriter`。
- `write`/`writeRune`/`writeLine` 是**完整文本写**，不返回短字符计数。

**参数** `text`：待写文本；`value`：待写字符。

**返回** 无。

**异常与副作用**

- 失败时 `transferred` 为本次公开调用已经接受的**编码字节总数**，可能停在一个 rune 中间。
- 正文成功而 LF 失败时，`transferred` **不得**丢掉正文进度。
- 输出或 `flush` 的 I/O 失败都使本实例进入 `Faulted`。
- 不保证文本原子性；需要细粒度恢复时使用字节层。
- `Faulted` 下仍允许显式 `flush` 已接受的字节，但不解除 `Faulted`，不重放失败文本。
- 本对象自身没有 pending，`flush` 异常顶层 `transferred = 0`，下层进度保留在 `causes`。

**成本** 正文长度 + 最多 4 字节编码暂存；不为每行/rune 分配新数组。

**注意**

> `Faulted` 下的 `close` 与正常状态完全相同：先尝试下层 `flush`，再按 `leaveOpen` 关闭，双错聚合。`Faulted` 只禁止接收**新文本**，不跳过既有数据的收尾。`Closed` 状态优先：关闭后任何操作报 `Closed`。

### 8.10 限额组合

**行为** 需要同时限制“输入片段长度”与“单次返回内容长度”时，组合顺序固定为：

```cangjie
let source = LimitedReader(rawFile, 1024)
let buffered = BufferedReader(source)
let text = Utf8Reader(buffered)
let line = text.readLine(maxBytes: 256)
```

- `LimitedReader` 的 `limit` 划定**输入片段**：片段结束按 EOF 处理；若片段边界落在 rune 中间，严格报 `InvalidData`。
- `maxBytes` 限制**返回内容**。
- `LimitedReader` 只实现 `Reader`，因此**不能**直接交给 `Utf8Reader`；必须经过 `BufferedReader`（或换成 `BufferedRead` 实现）。
- 若 `rawFile` 本身已经预读，新增限额只能限制从这个包装器逻辑消费的量，无法追回已有预读。

**注意**

> 顺序颠倒（把 `LimitedReader` 放在缓冲器外侧）会得到“最多返回 N 字节”但“实际读走超过 N 字节”的结果，这不是期望的片段限制。

### 8.11 结果表示上限

`maxBytes` 是**调用方给的输出上限**，它不保证该大小的结果一定可以表示或一定可以分配。文本层还必须处理第三种情况：输入合法、未超过 `maxBytes`，但结果超过目标 SDK 的 `String` 表示范围。

现状依据：仓颉官方 1.2 文档规定 `String` 的长度不超过 `UInt32` 的最大值字节，构造超长结果会抛 `IllegalArgumentException`。本提案不固定 SDK 版本，因此实现必须在自己选定的基线上核实该上限。

**规定** 采用**前置限制**（而不是让内部构造异常泄漏出去）：

- 合法范围：`0 <= maxBytes <= min(Int64.Max, 该基线的 StringMaxBytes)`。
- 超出范围：在任何来源操作**之前**抛 `IllegalArgumentException`；不消费输入，不进入 `Faulted`。
- **通过校验后不改变调用方给定的 `maxBytes`**：不做静默钳制，调用方传入的值要么被接受，要么被拒绝，不存在“实际用了更小的上限”这种中间状态。
- 因此“消费大量输入后才在末尾抛出字符串构造异常”这条路径不存在。
- 若某基线的表示上限大于 `Int64`，该检查等价于无操作。

**注意**

> 不做这条前置限制也能“工作”，但会把内部实现的参数异常暴露成公开契约的一部分：调用方会看到 `IllegalArgumentException`，却不知道它来自自己给的 `maxBytes` 还是来自内部字符串构造，也无法从异常中知道已经消费了多少输入。前置限制让失败发生在零消费处，语义唯一。

## 9. 能力矩阵

| 类型 | `Reader` | `Writer` | `ByteWriter` | `Flusher` | `Seekable` | `Sized` | `Resizable` | `ReaderAt` | `WriterAt` | `BufferedRead` | `Resource` |
|---|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|
| `ByteView` | | | | | | | | | | | |
| `BytesReader` | ✓ | | | | ✓ | ✓ | | ✓ | | ✓ | |
| `MemoryStream` | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | |
| `ByteQueue` | ✓ | ✓ | ✓ | | | | | | | ✓ | |
| `BufferedReader<R>` | ✓ | | | | 条件 | 条件 | | | | ✓ | ✓ |
| `BufferedWriter<W>` | | ✓ | ✓ | ✓ | 条件 | 条件 | | | | | ✓ |
| `ChainReader<R>` | ✓ | | | | | | | | | | |
| `LimitedReader<R>` | ✓ | | | | | | | | | | |
| `Utf8Reader<R>` | | | | | | | | | | | ✓ |
| `Utf8Writer<W>` | | | | ✓ | | | | | | | ✓ |

“条件”表示仅在类型参数满足第 6 节条件扩展的约束时提供，由编译器静态判定。`ByteView` 是值类型，不实现任何 I/O 能力接口。

## 10. 与平台包的能力边界

`oros.io` 定义字节通道契约，不实现操作系统 I/O。平台包复用这些接口，本提案不为它们新增操作系统实现。

| 平台对象 | 应提供 | 不提供 | 理由 |
|---|---|---|---|
| 文件 | `Reader`、`Writer`、`Seekable`、`Sized`，适用时 `ReaderAt`、`WriterAt`、`Resizable` | 追加模式下的定位控制 | 追加 Writer 的写入位置由打开模式决定，用 `Seekable` 假称可控会与真实行为不一致 |
| 文件权限 | 按真实打开模式只提供允许的能力 | 读写能力之外的伪装 | 只读打开的文件不应表现为可写 `Writer` |
| TCP / Unix 字节流 | 相应方向的 `Reader`/`Writer`、`Resource` | `Sized`、`Seekable` | 流长度未知，不可回退 |
| UDP 等数据报 | 消息边界语义的独立接口 | `Reader`/`Writer` | 数据报保留消息边界，塞进字节流接口会丢失这一语义 |
| 控制台、子进程管道 | 顺序字节源或目标 | `Seekable`、`Sized` | 顺序介质 |
| 网络超时 | 由网络层配置，传播为 `TimedOut` | 整段工具的总截止时间 | 超时是连接属性，不是传输工具属性 |

现状证据：

- `stdlib/libs/std/fs/file.cj:184-188` 的 `File.length` 已经直接查询文件长度，说明 `Sized` 不需要通过定位往返获得。
- `stdlib/libs/std/fs/file.cj:279-281` 的 `File.flush()` 是**空体**，说明当前 `flush` 与持久化没有关系，不能把既有 `flush` 当作“已落盘”的证据。
- `stdlib/libs/std/fs/native/file_system_unix.c:774-786` 的 `CJ_FS_FileWrite` 循环 `write` 后只返回 `Bool`，失败前的部分进度被丢失。因此精确进度的短写接口必须由保留原生进度的实现接入，不能无损套用旧的 `Unit` 写入口。
- `stdlib/libs/std/net/socket_api.cj:38-76` 明确流 socket 的能力与 `readTimeout`/`writeTimeout`；`:131-152` 是独立的数据报契约（`receiveFrom`/`sendTo`），证明数据报不走字节流接口。
- `stdlib/libs/std/time/zone_info_read.cj:82-114` 是在内存内容上反复定位读取的具体消费者（`buffer.seek(Begin(12))`、`buffer.seek(Current(4))`），支持引入 `BytesReader` 这类共享视图随机访问，而不是把所有内存缓冲都做成队列。

持久化不是 `File.flush` 已有的能力，也不属于本提案。未来如提供，应归 `fs` 的显式操作，与 `Flusher.flush` 区分；本提案不声明也不实现新的 fsync API。
