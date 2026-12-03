# oros.io 设计依据与取舍

> 设计记录（冻结输入）。本页记录 `oros.io` 的契约来源：与主流语言官方 I/O 契约的对照、采纳与不采纳的理由，以及当前 `std.io` 每项能力的去向。签名以 [interfaces.md](interfaces.md) 为准，本页不复述完整声明。

共享类型以[基础契约](../oros/foundations.md)为准：ByteView 归 [oros.bytes](../oros/foundations.md#2-byteview)，
CancellationToken／CancellationSource 归 `oros.concurrent`，分别见[令牌](../oros/foundations.md#3-cancellationtoken)与[取消源](../oros/foundations.md#4-cancellationsource)。
MonotonicInstant 归 [oros.time](../oros/foundations.md#5-monotonicinstant)；I/O 错误仍归 oros.io。

## 1. 对照方法与边界

对照维度固定为十项，每个语言都按同一组问题描述，不做优劣排名：

| 维度 | 要回答的问题 |
|---|---|
| 短读与 EOF | 一次读取可以少读吗？0 与“结束”是什么关系？ |
| 空请求 | 长度为 0 的请求是否合法？是否触碰底层？ |
| 短写与完整写入 | 一次写入可以部分接受吗？谁来循环？ |
| 错误时的进度 | 失败时能否知道已经完成了多少？ |
| 定位与长度 | 位置和长度是同一件事吗？查询有没有副作用？ |
| 缓冲后的逻辑位置 | 预读/待写如何影响“我在哪”？ |
| 字节视图生命周期 | 借用视图能活多久？谁负责失效？ |
| 文本定位 | 文本层能否按字节偏移定位？ |
| 关闭所有权 | 包装器关不关底层？默认值是什么？ |
| `flush` 与持久化 | `flush` 是否意味着落盘？ |
| 复制成本 | 哪些操作会复制字节？ |

第 2–6 节按语言展开，第 7 节说明跨语言的共性结论，第 8 节给出 `std.io` 能力去向。

## 2. Go

### 2.1 `io.Reader` / `io.Writer` 的计数与错误并存

[`io.Reader`](https://pkg.go.dev/io#Reader) 的契约是 `Read(p []byte) (n int, err error)`，并且**允许同时返回 `n > 0` 和非 `nil` 的 `err`**：调用方必须先处理这 `n` 个字节，再处理错误。这一条是 Go 最有价值的 I/O 设计之一，oros.io 明确继承其**意图**——进度与错误必须能同时表达。

官方源 [`src/io/io.go`](https://raw.githubusercontent.com/golang/go/master/src/io/io.go) 对 `Reader` 的注释还明确：实现应返回 `0, nil` 以外的方式表达 EOF；调用方应把 `0, nil` 视为“什么都没发生”而不是结束。

[`io.Writer`](https://pkg.go.dev/io#Writer) 的契约是“Write 必须在 `n < len(p)` 时返回非 `nil` 的 error”。也就是说 **Go 不允许无错误的短写**：短写本身就是错误信号，必须与错误一起报告。

**采纳**：短传输合法、计数与进度必须精确。
**不采纳**：Go 用第二个返回值携带错误。仓颉的错误通道是异常，所以 oros.io 把进度放进 `IOException.transferred`，而不是扩宽返回类型。

**差异原因**：双返回值让每个调用点都必须写 `n, err :=` 并判断；异常让成功路径只看到一个 `Int64`。代价是失败路径要分配异常对象，且调用方必须 `catch` 才能拿到进度。

### 2.2 `io.ReadFull` 与 `io.Copy`

[`io.ReadFull`](https://pkg.go.dev/io#ReadFull) 循环读取直到填满，提前 EOF 报 `ErrUnexpectedEOF`。[`io.Copy`](https://pkg.go.dev/io#Copy) 在 `WriterTo`/`ReaderFrom` 缺失时用一个内部缓冲循环读写，并返回写入字节数。

**采纳**：完整传输必须是独立的显式工具，不能是 `Read` 的默认行为。oros.io 的 `readExact`/`writeAll`/`copy` 是同一思路，但增加两点：进度放在异常的 `transferred`，以及 `copy` 失败时用 `CopyException.pending` 保留“已读出但未写”的后缀——Go 的 `io.Copy` 在错误时只返回计数，那一段数据的位置信息随之丢失。

### 2.3 `io.ReaderAt` / `io.WriterAt` 的“读满”与并发契约

[`io.ReaderAt`](https://pkg.go.dev/io#ReaderAt) 的官方注释要求：`ReadAt` 在 `n < len(p)` 时**必须**返回非 `nil` 错误，并且“即使读到一些字节，也应返回错误”。它还规定并发调用 `ReadAt` 必须是安全的。

**不采纳**（部分）：

- oros.io 的 `readAt` **允许短成功且不报错**，与普通 `read` 一致。理由：让 `readAt` 与 `read` 具有相同的传输语义，调用方只需要记住一套规则；需要“读满”时用 `readExact` 风格的循环显式表达。
- 本提案**不**承诺 `ReaderAt` 实现线程安全。Go 的并发承诺是 `ReaderAt` 特有的强约束，把它写进接口会让每个实现都必须加锁；oros.io 把同步责任留给调用方，并在文档中明确“拥有 `ReaderAt` 不等于线程安全”。

[`io.WriterAt`](https://pkg.go.dev/io#WriterAt) 与之对称：`WriteAt` 要求写入全部字节否则报错，同样承诺并发安全。oros.io 的 `writeAt` 因此也偏离两点：允许短成功、不承诺线程安全。

### 2.4 `bufio.Reader.Peek` 的临时视图

[`bufio.Reader.Peek`](https://pkg.go.dev/bufio#Reader.Peek) 返回缓冲区内部的切片，官方注释说明该切片“只在下次读取操作之前有效”。这是一个**共享、零复制、生命周期受约定约束**的视图。官方源 [`src/bufio/bufio.go`](https://raw.githubusercontent.com/golang/go/master/src/bufio/bufio.go) 的注释同样强调返回值可能被后续调用改写。

这一条对本提案很重要：它证明“临时共享视图”**不需要** Rust 式的借用检查才能成立，GC 语言可以靠文档约定实现同样的零复制语义。

**采纳**：`BufferedRead.peek` 返回 `ByteView`，`consume` 显式推进，视图有效期由 [interfaces.md](interfaces.md) 第 3.14 节集中规定。
**差异**：Go 的 `Peek(n)` 由调用方指定想要多少字节；oros.io 的 `peek()` 返回**当前已有的连续可读区**，不需要参数，因为“我要多少”与“现在有多少”在同步接口里常常无法同时确定。需要恰好 n 字节时用 `readExact` 或循环 `peek`/`consume`。

### 2.5 `bytes.Buffer` 与 `bytes.Reader` 的两种内存模型

- [`bytes.Buffer`](https://raw.githubusercontent.com/golang/go/master/src/bytes/buffer.go)：**消费式追加模型**。读取消费**未读前缀**，写入把数据追加到**尾部**，`Len()` 是尚未读出的字节数，`Bytes()` 返回未读部分的切片。它不是单游标随机访问：读 1 字节后再写 `X`，内容变成 `bcX`，而不是覆盖某个位置。
- [`bytes.Reader`](https://raw.githubusercontent.com/golang/go/master/src/bytes/reader.go)：在一个只读字节切片上提供 `Read`/`ReadAt`/`Seek`/`Len`/`Size`，零复制，有独立游标。

两者模型不同，这一点直接决定 oros.io 的对应关系（先前版本把 `bytes.Buffer` 描述成共享游标的随机访问流，是错的，见下表右侧一列）：

**采纳**：两个模型分开，而且分开得比 Go 更彻底。

| 操作 | Go `bytes.Buffer` | 单游标 `MemoryStream` |
|---|---|---|
| 初始内容 | `abc` | `abc` |
| 读取 1 字节 | 消费 `a`，未读 `bc` | `position` 变为 1 |
| 写入 `X` | 未读内容变为 `bcX`（尾部追加） | 整体内容变为 `aXc`（就地覆盖） |

| Go | oros.io | 对应理由 |
|---|---|---|
| `bytes.Reader` | `BytesReader` | 相同：共享只读存储、独立游标、可定位 |
| `bytes.Buffer` | `ByteQueue` | 同为主模型：消费未读前缀、尾部追加、以未读量为长度概念 |
| （无直接对应） | `MemoryStream` | 随机访问对照见 3.3 与 5.3：Rust `Cursor`、.NET `MemoryStream` |

`bytes.Buffer` 的 `Bytes()` 暴露可写内部切片，这与 `ByteView` 的“只读访问”取向相反。oros.io 只给 `peek`（临时只读）与 `toArray`（独立副本），不给可写别名。

## 3. Rust

### 3.1 `Read` / `Write` 的层次

[`std::io::Read`](https://doc.rust-lang.org/std/io/trait.Read.html) 的 `read` 返回 `Result<usize>`，`Ok(0)` 表示 EOF，允许短读；`read_exact` 保证填满否则报错。

[`std::io::Write`](https://doc.rust-lang.org/std/io/trait.Write.html) 的 `write` **允许成功短写**（返回 `Ok(n)` 且 `n < buf.len()`）；`write_all` 负责循环。官方文档对 `write_all` 的错误语义有明确限制：返回 `Err` 时**不保证**已经写入了多少字节，调用方不得假设。

**采纳**：短成功 + 显式 `write_all` 的层次结构。oros.io 的 `Reader`/`Writer` 与 `readExact`/`writeAll` 一一对应。

**刻意偏离**：Rust 在返回 `Err` 时不携带已传输前缀。要点是两层差异不同，不能合并成一句“进度是否可恢复”：

| 层次 | Rust | oros.io |
|---|---|---|
| 单次 `read`/`write` | `Err` 时该次**保证零进度**（`Err` 不是“进度未知”，而是“本次没有传输”） | 同一次失败**可以**携带非零前缀 |
| 工具层（`write_all` / `writeAll`） | 可能在若干次成功调用后失败，返回值**不提供累计写入量**，调用方不得假设 | `transferred` 按调用边界精确累加并回传 |

这是本提案相对 Rust 契约的增强，不是“Rust 也这样做”：

- 好处：失败后可以安全重试剩余部分，不需要回退来源，也不需要丢弃已接受的前缀。
- 代价：实现必须在失败路径上准确记录前缀（而不是“出错就放弃”）；调用方必须读 `transferred` 才能恢复，不读也不会更糟。

因此本提案**不声称**其他语言已有相同的进度承诺。`CopyException.pending` 在本次对照范围内没有可援引的对应物，是本提案新增的契约。

### 3.2 `BufRead` 的借用与 `consume`

[`std::io::BufRead`](https://doc.rust-lang.org/std/io/trait.BufRead.html) 的 `fill_buf` 返回 `&[u8]`，借用检查器保证在借用存活期间无法再次可变借用；`consume(amt)` 显式推进消费位置。这是“零复制视图 + 显式消费”的范本。

**采纳**：`peek` + `consume` 的形状。
**不能移植**：借用检查。仓颉没有生命周期参数，无法让编译器拒绝“视图失效后继续使用”。因此 oros.io 用**文档规定有效期**（interfaces.md 第 3.14 节）替代静态检查：

- 失效后视图对象仍可安全访问（GC 保证存储存活），不会悬垂；
- 但内容没有快照保证，错误用法**不会编译失败**。

这是本设计最明确的可靠性退让，写在这里而不是藏在别处。

### 3.3 `Cursor` 的单游标

[`std::io::Cursor`](https://doc.rust-lang.org/std/io/struct.Cursor.html) 在一个内存缓冲区（或 `Vec`）上提供单一 `position`，同时实现 `Read`/`Write`/`Seek`，读写共用同一位置；写入可以扩展缓冲区。

**采纳**：`MemoryStream` 的单游标模型与之同构。区别是 oros.io 额外把 `length` 与 `position` 明确分离为 `Sized.length` 与 `Seekable.position` 两个能力（interfaces.md 5.2），并把 `capacity` 只作为分配量暴露，不参与读写语义。

### 3.4 `Seek` 与 `SeekFrom`

[`std::io::Seek`](https://doc.rust-lang.org/std/io/trait.Seek.html) 定义 `seek(&mut self, pos: SeekFrom) -> Result<u64>`，`SeekFrom` 为 `Start`/`End`/`Current`。注意 `seek` 返回新位置，而不是靠单独的 `position()` 查询来完成。

**采纳**：`SeekFrom` 的三分法，以及“`seek` 返回新位置”。
**差异**：oros.io 把查询独立为 `position` 属性，并**禁止**把 `Current(0)` 当作查询手段。当前 `std.io` 的 `Seekable.position` 默认体正是 `seek(Current(0))`（`stdlib/libs/std/io/stream.cj:90-94`），因此每次查询都可能产生真实定位、改变缓冲状态。这是必须修掉的契约缺陷。

`Seek` 在 Rust 里是 `&mut self`，隐含独占；oros.io 没有这条，所以线程安全必须显式声明“不默认保证”。

### 3.5 `BufWriter` 的失败恢复

[`std::io::BufWriter`](https://doc.rust-lang.org/std/io/struct.BufWriter.html) 的 `into_inner()` 会执行 `flush` 并把错误返回给调用方；`Drop` 时也会尝试 `flush`，但 `Drop` 中的错误**被忽略**。

**采纳**：缓冲写入必须提供一条能拿到 `flush` 错误的显式路径。oros.io 的对应物是显式 `flush()` 与 `close()`：`close` 尽最大努力刷新但仍如实报告，不依赖 `Drop`/finalizer 的隐式成功。
**不采纳**：用析构做隐式刷新。仓颉没有确定性的 `Drop` 时机语义可用于此，而且这条路径的错误无法被观察。

**补充契约**（Rust 未规定）：oros.io 明确“部分 `flush` 失败后只移除已接受前缀，未提交后缀保留，显式重试不重复已提交前缀”（interfaces.md 6.2）。没有这一条，重试会重复写入。

## 4. Java

### 4.1 `InputStream` / `OutputStream`：完整写入风格

[`java.io.OutputStream.write(byte[])`](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/io/OutputStream.html) 的契约是“写出全部字节”，要么完成要么抛异常；它不返回计数。按块读写的 [`InputStream.read(byte[])`](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/io/InputStream.html) 返回实际读到的字节数，`-1` 表示流结束。

**不采纳**：`void write` + 完整写入。增加子类必须实现完整写入的义务，并且让“部分接受”这一真实存在的情况无法表达——实现只能在内部循环或抛异常，调用方也无法知道是否已经写了一半。

这不等于说 Java 设计错了：`void write` 是“模板方法 + 子类只实现单字节 `write(int)`”这一整套体系的一部分，在它的体系内自洽。oros.io 不采用那套体系，因此也不采用它的返回形状。

### 4.2 NIO channel：计数返回与“默认写完”

[`WritableByteChannel.write(ByteBuffer)`](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/nio/channels/WritableByteChannel.html) 返回实际写入的字节数，该数目可能小于缓冲区剩余量。同步阻塞 channel 通常写到无法继续为止，但**接口层面仍允许短传输**，并规定调用方需要循环；`ReadableByteChannel.read` 返回计数，`-1` 表示结束。

**结论**：Java 的同步 channel **不是**“一律短写”，也**不是**“一律写完”：

- `WritableByteChannel` 的契约允许短传输，调用方负责循环；
- 特定 channel 实现可以约定“写完或抛异常”；
- 因此不能把 Java 概括成单一风格。

**采纳**：计数返回 + 调用方循环，与 oros.io 的 `Writer` + `writeAll` 相同。

### 4.3 `ByteBuffer` 的 position/limit/capacity

[`java.nio.ByteBuffer`](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/nio/ByteBuffer.html) 用 `position`/`limit`/`capacity` 三个量加上 `flip()`/`compact()`/`clear()` 管理一次读写窗口。这是**第三种缓冲模型**：它不是“流的逻辑位置”，而是“当前操作的窗口”。

**不采纳**：三量模型。原因：

- `flip()`/`compact()` 的正确使用顺序是 Java NIO 学习曲线的主要来源；每个调用点都要保证状态机正确。
- 它把“缓冲区状态”和“数据内容”耦合在同一个对象里，而 oros.io 的读者只需要“我在哪”（`position`）、“总共有多少”（`length`）、“已分配多少”（`capacity`）三个只读概念。

**采纳其意图**：把容量与内容长度分开。`MemoryStream.capacity` 与 `Sized.length` 是这一意图的更简单表达。

### 4.4 `SeekableByteChannel` 与 `Closeable`

[`SeekableByteChannel`](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/nio/channels/SeekableByteChannel.html) 提供 `read`/`write`/`position(long)`/`size()`/`truncate(long)`——它把 `position` 做成**方法**而非属性，并且 `truncate` 接受任意非负值：更大的值不会扩展实体，也不会仅因超过当前大小而被拒绝。[`Closeable`](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/io/Closeable.html) 规定 `close()` 必须是幂等的。

**采纳**：能力拆分（`Seekable`、`Sized`、`Resizable`）与 `close` 幂等。
**差异**：`setLength` 允许扩大且新区域为零，比 Java `truncate` 更强。`truncate` 对更大的值只是**不扩展**，本身不提供扩容语义；oros.io 需要“先预留、再写入”的形状，因此与 .NET `SetLength` 同向。

## 5. .NET

### 5.1 `Stream` 的共享位置与运行期能力开关

[`System.IO.Stream`](https://learn.microsoft.com/en-us/dotnet/api/system.io.stream.read) 的 `Read` 返回 `int`，0 表示结束；`Write` 被契约为写出全部或抛异常。基类通过 `CanRead`/`CanWrite`/`CanSeek` **运行期布尔属性**表达能力，不支持的操作抛 `NotSupportedException`。

**不采纳**：运行期能力开关。这是 oros.io 与 .NET 最大的结构性差异：

- 布尔开关让“这个流能不能定位”变成运行期才知道的事，编译期无法检查，误用只能在运行时暴露；
- 它迫使基类携带所有可能操作的声明，即使大多数子类不支持；
- 仓颉有条件扩展（`extend ... where W <: Seekable`），可以在**编译期**决定某个实例是否具备某能力。

因此 oros.io 的 `BufferedReader` 只在 `R <: Seekable` 时才是 `Seekable`，不需要也不提供 `canSeek`。

### 5.2 `ReadExactly` 与 `EndOfStreamException`

[`Stream.ReadExactly`](https://learn.microsoft.com/en-us/dotnet/api/system.io.stream.readexactly) 读满指定字节数，否则抛 `EndOfStreamException`。

**采纳**：完整读取是独立方法而非 `Read` 的默认行为，提前结束是独立的异常类别。oros.io 对应 `readExact` + `UnexpectedEof`。

### 5.3 `MemoryStream`

[`MemoryStream`](https://learn.microsoft.com/en-us/dotnet/api/system.io.memorystream) 有 `Position`/`Length`/`Capacity`，`ToArray()` 返回**全部有效内容**的副本（不是从 `Position` 开始的后缀），`GetBuffer()`/`TryGetBuffer()` 可以暴露内部数组。

**采纳**：`toArray()` 复制全部有效内容而非剩余部分（interfaces.md 5.2.5）；`Position` 可以大于 `Length` 而不扩展数据。
**不采纳**：暴露内部数组。`GetBuffer()` 让调用方拿到超出 `Length` 的闲置区域，.NET 用一个额外的 `TryGetBuffer` 来区分“是否允许”——这正说明暴露内部存储需要额外契约。oros.io 用 `peek`（只读、临时）与 `takeBytes`（转移所有权）覆盖两种正当需求，不提供可写别名。

**避免的推断**：不能因为 `MemoryStream` 不持有 OS 资源就推出“关闭后任何操作仍然合法”。oros.io 的内存类型干脆不实现 `Resource`，把这个问题从设计里移除，而不是靠“关掉也无所谓”来解释。

### 5.4 `StreamWriter` 的 `leaveOpen` 与 `Stream.Flush`

[`StreamWriter` 构造器](https://learn.microsoft.com/en-us/dotnet/api/system.io.streamwriter.-ctor) 的 `leaveOpen` 参数**默认是 `false`**，即默认情况下 `StreamWriter.Dispose`/`Close` 会关闭底层流。

**刻意反向选择**：oros.io 的包装器默认 `leaveOpen = true`，即默认**不**关闭底层。理由：

- 本提案的包装器大多是调用链中的临时适配器（`Utf8Writer(BufferedWriter(file))`），底层通常还有别的用途；
- 默认关闭底层会让“我只是想在上面加个文本层”变成“我顺手关掉了文件”，这类 bug 在 .NET 里足够常见，以至于需要提供 `leaveOpen` 来绕开；
- 需要转移所有权时显式写 `leaveOpen: false`，意图写在调用点。

[`FileStream.Flush`](https://learn.microsoft.com/en-us/dotnet/api/system.io.filestream.flush) 有 `Flush()` 与 `Flush(bool flushToDisk)` 两个版本，后者才保证写入磁盘。

**采纳其区分意图**：`flush` 与“落盘”是两件事。oros.io 的 `Flusher.flush` 只做“交给下一层”，不提供持久化参数；持久化若需要，属于文件系统的显式操作（interfaces.md 第 10 节）。

## 6. Python

### 6.1 raw / buffered / text 三层

[`io` 模块](https://docs.python.org/3/library/io.html) 明确分成 `RawIOBase`、`BufferedIOBase`、`TextIOBase` 三层，各类通过 `readinto` 等原语组合，`BufferedReader`/`BufferedWriter`/`TextIOWrapper` 是标准装配。

**采纳**：分层思想与“文本层包装缓冲层”的装配方式。oros.io 的 `Utf8Reader<R> where R <: BufferedRead` 就是这一结构的静态版本：文本层只能叠在缓冲层上，不能直接叠在裸 `Reader` 上。

**差异**：Python 的三层是**类继承**体系，`TextIOWrapper` 依赖 `BufferedIOBase` 的具体方法；oros.io 用**泛型约束**表达同样的依赖，能力缺失在编译期报错，而不是运行期 `AttributeError`。

### 6.2 `readinto` 与零分配读取

[`RawIOBase.readinto`](https://docs.python.org/3/library/io.html#io.RawIOBase.readinto) 把数据读入调用方提供的可写缓冲区并返回字节数，避免为每次读取分配返回数组。

**采纳**：oros.io 的 `Reader.read(destination)` 就是同一形状——目的数组由调用方提供并复用，成功路径不产生结果对象。

### 6.3 `BytesIO.getbuffer` 与扩容禁令

[`BytesIO.getbuffer()`](https://docs.python.org/3/library/io.html#io.BytesIO.getbuffer) 导出一个 `memoryview`；在视图存在期间，**缓冲区不允许被扩容**（尝试会抛 `BufferError`）。这是一条强保护：导出的视图不会因为重分配而悬垂。

**不采纳其锁定策略**：oros.io 不禁止在视图存在时扩容，而是规定“视图在使存储或区间发生变化的操作后失效”（interfaces.md 第 3.14 节）。

原因：

- Python 的机制依赖引用计数与显式的 `release()`，仓颉没有等价的“视图持有计数”设施，要实现同级保护需要引入额外的生命周期跟踪；
- 失效窗口的代价是“旧视图内容不保证”，而它的收益是 `peek`、`toArray`、`write` 之间不需要协调；
- 两种策略都能保证内存安全（GC 让存储存活），差别只在“内容是否仍代表当前状态”。

因此本提案**不声称**沿用 Python 的锁定存储策略，这是明确的不同选择。

### 6.4 文本定位 cookie

[`TextIOWrapper.seek`](https://docs.python.org/3/library/io.html#io.TextIOWrapper.seek) 接受 `tell()` 返回的**不透明 cookie**，而不是裸字节偏移，因为文本流的位置无法用“第几个字节”安全表达（涉及编码状态与解码器缓冲）。

**采纳其结论**：文本层**不暴露**字节定位。oros.io 的 `Utf8Reader` 没有 `position`/`length`/`seek`（interfaces.md 8.7），需要按字节定位的调用方用字节层，并在已知 UTF-8 边界处重建文本 `Reader`。
**不采纳**：cookie 机制。cookie 的不透明性需要与特定解码器实现绑定；本提案只有严格 UTF-8 一种编码，重建 `Reader` 比维护 cookie 更简单且语义更清楚。

另需注意：Python 不同版本的 `TextIOWrapper` 默认编码不同，把“某版本的默认编码”当作普遍事实是错误做法。本提案不涉及默认编码问题，因为只支持严格 UTF-8。

## 7. 跨语言结论

以下判断在对照中反复出现，构成本提案的形状依据：

1. **短读不等于 EOF**。本次对照的 `read` 契约都允许短读；把短读当结束是调用方错误。oros.io 明确“0 才表示本次观察到的末尾”。
2. **同步阻塞接口不表达 `WouldBlock` 不是缺陷**。Go 的 `io.Reader` 注释、Java 的流、.NET 的 `Stream` 都按阻塞语义定义。Python 需要单独说明：`RawIOBase` 在非阻塞且无数据可读、或无法接受字节时**可以返回 `None`**，因此它确实把非阻塞状态放进了返回值里。oros.io 选择只支持阻塞，这是**本提案的选择**，不能用 Python 的形状来类比论证“所有同步接口本来就如此”。
3. **普通写失败不承诺事务回滚**。整段传输流程可能在若干次成功传输后失败，已完成的写入通常不自动回滚；单次调用本身的失败进度按各接口契约解释（见 3.1）。oros.io 因此只承诺**精确进度**，不承诺原子性。
4. **单游标读写流成立（但不包括 `bytes.Buffer`）**。Rust `Cursor`、.NET `MemoryStream`、Java `SeekableByteChannel` 都用单一位置表示读写位置，oros.io 的 `MemoryStream` 采用同一模型。Go `bytes.Buffer` **不在其中**：它读取未读前缀、写入追加到尾部，`Len` 是未读量，对应的是 `ByteQueue` 而不是单游标随机访问（见 2.5）。
5. **读取不改变总长度**。本次对照中表示“数据总量”的查询（.NET `Length`、Java `size()`、Rust `Cursor` 的缓冲区长度）都与游标位置无关。注意 Go `bytes.Buffer.Len()` 是**未读量**而非总量，属于消费式队列的度量，不能并入这一条（见 2.5）。
6. **读取过的文件内容不自动回收**。没有语言在读取后自动截断来源；`MemoryStream` 保留历史数据是随机访问语义的必然结果（见 [design.md](design.md) 第 7 节）。
7. **只读视图不等于不可变存储**。Go `bufio.Peek` 返回的切片底层仍可被其他引用改写；Python `memoryview` 同样不冻结来源。它的可写性**取决于导出者**：`bytes` 导出的视图只读，`bytearray` 导出的视图可写，因此不能说“memoryview 默认可写”，也不能说“只读视图都要先调用 `toreadonly()`”。`ByteView` 的定位是“类型本身不提供写入口”，与 `bytes` 视图这类天然只读的情形可比；它同样不冻结底层。
8. **`flush` 不等于持久化**。.NET 需要 `Flush(true)`，Java 的 `flush` 只到操作系统层面，Go 则由 `os.File.Sync()` 这类操作系统封装提供提交到稳定存储的操作——准确说法是“通用字节接口不承担持久化”，而不是“Go 没有持久化概念”。oros.io 把持久化留在文件系统层。
9. **关闭所有权必须有明确默认值**。.NET 的 `leaveOpen` 与 Java 的 `Closeable` 链式关闭是两种不同答案；oros.io 选择“默认借用”，并强制显式声明转移。
10. **零复制视图需要生命周期契约**。Rust 用借用检查，Go/Python 用文档约定，Python `BytesIO` 用扩容禁令。oros.io 采用文档约定（失效窗口），并承认它不如借用检查可靠。

关于“这些能力是不是新思想”，必须区分两件事：**单项能力**多数已有先例，**统一成一套组合规则**才是本提案的贡献。

| 能力 | 已有先例 | 本提案的实际贡献 |
|---|---|---|
| 失败时携带传输进度 | Java `InterruptedIOException.bytesTransferred` | 覆盖到**每一次**公开调用，而不是只在中断类异常上 |
| 保留多个独立原因 | Java suppressed exceptions、.NET `AggregateException` | 固定 `flush`/`close` 的**顺序**与顶层 `kind` 的选择责任（4.6） |
| 复制失败保留未写出的数据 | 本次对照的 API 中未找到直接对应 | `CopyException.pending` 由本提案明确并验证，上限为一个工作区 |
| 进度按调用边界归属 | 本次对照的 API 中未找到直接对应 | 明确区分“新输入的已接受量”与“旧 pending 的提交量” |

因此不得声称“`transferred` 或 `causes` 是本提案独有的思想”，也不得声称“其他语言已有相同契约”。准确的表述是：单项机制有先例，**统一覆盖面、明确的调用边界归属与组合规则**是本提案的定义。

其中 `CopyException.pending` 在本次对照范围内没有可援引的先例；该契约由 oros.io 明确定义并验证，文档必须把它当作本提案新增的承诺。不必（也无法）证明整个生态从未出现类似机制。

## 8. 当前 `std.io` 能力的去向

本表以**普通接口能力**归类，不把现有 local-mode 重载逐个复制进新提案。每项都给出明确去向，不用“省略”来代替决策。

“能力去向”是新契约的职责划分，不表示任意 std 实现可直接适配。
标准 OutputStream／File／TCP 写的泛型包装器无法观察失败累计量，不符合精确 Writer；输入也须逐实现审查异常进度。
结论同样适用于 Async／Direct，不能以套工作池绕过；见[平台资格表](../oros/platform.md#3-四类接入资格)与[具体拒绝轨迹](../oros/platform.md#4-精确-io-的适配判定)。

| 当前能力 | oros.io 去向 |
|---|---|
| [`InputStream.read`](interfaces.md#31-readerreaddestination-arraybyte-int64) | `Reader`；保留短传输与“0 表示末尾”，去掉 `never zero` 的绝对化表述 |
| [`OutputStream.write`](interfaces.md#32-writerwritesource-byteview-int64) / `flush` | `Writer` + `writeAll`；`flush` 独立为 `Flusher`，不再是 `OutputStream` 的成员 |
| `IOStream` | 删除；用 `Reader & Writer` 表达双向，不再有空的复合标记接口 |
| [`Seekable.position`](interfaces.md#36-seekableposition-int64) / `length` / `remainLength` / `seek` | 纯 `position` 属性；`length` 独立为 `Sized`；`remainLength` 改为工具 `remaining`；`seek` 保留但不再承担查询职责 |
| `SeekPosition` | `SeekFrom` |
| `ByteBuffer` 空/容量/数组构造 | 拆成 `BytesReader(ByteView)`（共享只读）、`MemoryStream.fromBytes`（单次复制）、`ByteQueue(capacity)`（FIFO） |
| `ByteBuffer.capacity` | `MemoryStream.capacity` / `ByteQueue.capacity`；语义限定为“已分配量” |
| `ByteBuffer.reserve` | 拆为 `MemoryStream.ensureCapacity`（绝对下限）与 `ByteQueue.reserve`（相对未消费量）；两者语义不同，因此不同名 |
| `ByteBuffer.read` / `write` / `readByte` / `writeByte` | 队列与随机访问各自具备；`readByte`/`writeByte` 作为 `BufferedRead`/`ByteWriter` 的高效路径保留 |
| `ByteBuffer.seek` / `setLength` | `Seekable.seek` / `Resizable.setLength`；只有 `MemoryStream` 提供 `setLength`，`ByteQueue` 不提供 |
| `ByteBuffer.bytes()` | 删除可写别名；临时只读用 `peek`，独立副本用 `toArray` |
| `ByteBuffer.clone()` | `MemoryStream.clone()`（只复制有效数据一次） |
| `ByteBuffer.clear()` | `ByteQueue.clear()` 保留（清空并保留容量）；`MemoryStream` 清空用 `setLength(0)` + `seek(Begin(0))`，避免同一个词在两种类型上含义不同。注意 `setLength(0)` 只清空逻辑内容，不返还容量——需要交出存储用 `takeBytes` |
| `BufferedInputStream` / `BufferedOutputStream` 默认及容量构造 | `BufferedReader` / `BufferedWriter` 保留；新增 `leaveOpen`、独立关闭状态、`bufferedBytes` 查询 |
| 两个 `Buffered*` 的外部 buffer 构造 | 删除；缓冲器拥有自己的存储 |
| `BufferedInputStream.reset(T)` / `BufferedOutputStream.reset(T)` | 删除；重新组合包装器，避免 `reset` 后预读数据与资源归属不清 |
| [`StringReader.read`](interfaces.md#83-readrune-optionrune) / `readln` / `readUntil(Rune)` / `runes` / `lines` / `readToEnd` | `Utf8Reader.readRune` / `readLine` / `readUntil` / `runes` / `lines` / `readToEnd`；整段与逐行返回**必须**提供 `maxBytes` |
| `StringReader.readUntil(predicate)` | 删除；用 `runes()` 组合，谓词逻辑在调用方显式可见 |
| `StringReader` 的 `seek` / `position` | 删除；文本层不再暴露字节定位（见 6.4） |
| [`StringWriter.write(String)` / `write(Rune)` / `writeln` / `flush` / `close`](interfaces.md#89-utf8writer) | `Utf8Writer.write` / `writeRune` / `writeLine` / `Flusher` / `Resource`；空行用 `writeLine("")` |
| `StringWriter` 的数字、`Bool`、`ToString` 重载 | 删除；格式化先在调用方产生 `String`，I/O 不承诺独立的数字格式策略 |
| [`ChainedInputStream`](interfaces.md#63-chainreader) | `ChainReader` 保留；允许空数组（直接 EOF），成员首次 EOF 后永久推进 |
| `MultiOutputStream` | 删除，理由见 8.1 |
| [`readString`](interfaces.md#86-readtoendmaxbytes-int64-string) | 删除；由严格 `Utf8Reader.readToEnd` 取代，不允许“按剩余长度一次读”的无上限路径 |
| `readStringUnchecked` | 删除；不保留跳过校验的公共工具 |
| [`readToEnd`](interfaces.md#73-readtoend) | 保留但**必须**带 `maxBytes`，且不再要求 `Seekable` |
| [`copy`](interfaces.md#74-copy) | 保留；增加可复用工作区重载与 `CopyException` |
| `IOException` | 重设计为带 `kind`/`transferred`/`causes` 的类型；`oros.io` 中的同名类型与 `std.io.IOException` 无继承关系 |
| `ContentFormatException` | 删除；格式错误归入 `IOException(InvalidData)` |

### 8.1 为什么删除 `MultiOutputStream`

多目标写入被删除，是**范围选择**而不是“无法实现”的断言：本提案不为它设计逐目标进度、逐目标独立接纳状态与逐目标恢复协议。

- `Writer.write` 的返回值必须是一个**单一**的“已接受前缀长度”。多个目标各自的接受量可能不同（一个写满、一个写一半、一个失败），“已接受 3 个字节”这句话在多目标下没有确定含义。
- 失败时的 `transferred` 同样无法用单一数字定义：目标 A 接受了 5 字节、目标 B 失败，顶层 `transferred` 应该是 5 还是 0？两种答案都会误导其中一部分调用方。
- “没有回滚”本身不是缺陷——`Writer` 从不承诺原子性——但**需要逐目标进度与逐目标重试决策**时，这已经是广播业务的职责，不是通用 `Writer` 的职责。

因此 `MultiOutputStream` 的去向是“移出通用 `Writer`，由调用方的广播逻辑管理”。这与把 `readUntil(predicate)` 移回调用方是同一原则：**本提案只为能用统一契约精确表达的语义提供能力**；具备逐目标协议的广播类型可以另行设计，但那超出本提案范围。

### 8.2 为什么保留 `ChainReader` 却删除 `MultiOutputStream`

不对称是刻意的。串行读取的语义可以精确表达：`ChainReader.read` 就是“当前成员的 `read`，成员 EOF 后前进”。它返回的计数与 `transferred` 都有唯一确定含义。并行写入不具备这一性质。

## 9. 采纳清单与代价

| 采纳的契约 | 来源 | 代价 |
|---|---|---|
| 短传输 + 显式完整传输 | Go `ReadFull`、Rust `read_exact`/`write_all`、.NET `ReadExactly` | 调用方必须知道何时该用工具、何时该用单次调用 |
| 精确失败进度 `transferred` | 本提案统一的**调用边界记账规则**；Rust `write_all` 不提供累计失败进度 | 实现必须在失败路径准确记账；失败路径分配异常 |
| `CopyException.pending` | oros.io 自有 | 使用调用方工作区时要复制一次后缀 |
| 临时零复制视图 + 显式 `consume` | Go `bufio.Peek`、Rust `BufRead` | 失效窗口靠文档约束，编译器不检查 |
| 能力拆分 + 条件扩展 | 反面借鉴 .NET `CanRead`/`CanSeek` | 类型参数约束在复杂装配时可读性下降 |
| 单游标读写 | Rust `Cursor`、.NET `MemoryStream` | 双向独立游标需要另外的对象 |
| 内存模型三分 | Go 把“消费式追加”放在 `bytes.Buffer`、把随机访问放在 `bytes.Reader` 的先例；oros.io 再拆出独立的可写随机访问 `MemoryStream` | 类型数量增加（三个而不是一个）；`ByteQueue` 与 `bytes.Buffer` 的对应关系见 2.5 |
| 文本层只叠在缓冲层之上 | Python 三层结构 | 裸 `Reader` 需要显式套 `BufferedReader` |
| 默认不关闭底层（`leaveOpen = true`） | 反向于 .NET `StreamWriter` 默认 `false` | 需要转移所有权时必须显式声明，漏写会泄漏 |
| `flush` 不等于持久化 | .NET `Flush(true)` 的区分 | 需要落盘的调用方必须到 `fs` 层显式操作 |
| 整段读取强制限额 | 无直接对应（各语言多为无参 `read_to_end`） | 每次调用都要给出上限，增加调用噪音；它移除的是无上限的默认形状，**不**消除内存耗尽风险 |

最后一条值得单独说明：`std.io.readToEnd` 与 Rust 的 `read_to_end` 都没有上限。移除无参形式是本提案**有意**的严格化——一个“可能读到内存耗尽”的默认行为不应作为 API 的默认形状存在。代价是每个调用点都必须决定上限，而这个决定本来就该由调用方做出。
