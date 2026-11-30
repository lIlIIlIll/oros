# oros.io 规范行为

> 设计提案，尚未实现。本页是 `oros.io` 的**预期行为规范**：每个场景给出前提、步骤与必须出现的结果，可逐步推演验证。它不是测试执行报告，没有在当前 SDK 上运行过任何一条；示例中“必须”“返回”“抛出”都是对实现的要求，不是观测记录。

I/O 签名以 [interfaces.md](interfaces.md) 为准，设计意图见 [design.md](design.md)，契约来源见 [rationale.md](rationale.md)。
共享 ByteView 归 [oros.bytes](../oros/foundations.md#2-byteview)。
CancellationToken／CancellationSource 归 `oros.concurrent`，分别见[令牌](../oros/foundations.md#3-cancellationtoken)与[取消源](../oros/foundations.md#4-cancellationsource)。
MonotonicInstant 归 [oros.time](../oros/foundations.md#5-monotonicinstant)；示例短名按这些归属解释。

约定：

- 记 `T` 为“本次调用已传输字节数”，即 `IOException.transferred`。
- “底层调用次数”指到达操作系统或最内层字节源的 `read`/`write` 次数。
- 场景中的具体数字是规范要求的结果，实现必须复现这些数字，而不是“大致如此”。

## A 短传输与完整传输

### A.1 短读 3、3、1、0

**前提** 来源依次返回：第一次 `read` 得 3 字节、第二次 3 字节、第三次 1 字节、第四次 0。共 7 字节内容：`abcdefg`。

**步骤 1** `readToEnd(from, maxBytes: 100)`。

**预期** 返回 7 字节 `abcdefg`。第 4 次调用返回的 0 结束循环，**不**把这 0 当作数据，可见长度恰为 7，没有补零字节。`T` 不适用（成功无异常）。

**关于容量** 只要求**可见长度**为 7。实现可以在内部按几何增长拿到容量 8，再返回长度 7 的区间以避免收尾时整段复制，此时后备分配仍可能是 8 字节。可见长度、容器容量与实际持有的后备存储是三个不同的量，文档不得用一个数字同时约束它们。

**步骤 2** 换一个新来源，做同样的短读序列。`readExact(from, destination)` 其中 `destination.size == 8`。

**预期**

- 前三次调用依次填好 3、3、1 字节，累计 7。
- 第 4 次调用返回 0，`readExact` 判定“仍缺 1 字节且来源已结束”。
- 抛出 `IOException`，`kind == UnexpectedEof`，`transferred == 7`。
- `destination` 的前 7 个字节有效，第 8 个字节保持调用前的值（未被写入）。

**要点** 短读的 3、3、1 都不是 EOF；只有 0 是。`readToEnd` 与 `readExact` 都在**首次** 0 处结束循环，不等待来源以后追加数据。

### A.2 短写 2、1、2

**前提** 目标依次接受：第一次 `write` 接受 2 字节、第二次 1 字节、第三次 2 字节。待写内容 5 字节 `vwxyz`。

**步骤 1** `writeAll(to, ByteView("vwxyz"))`。

**预期** 无异常，5 字节全部提交。前两次的短接受由 `writeAll` 循环处理；每次调用只提交尚未接受的后缀，前缀不重复。

**步骤 2** 换一个新目标：第一次 `write` 接受 2 字节，下一次 `write` **返回 0**。

**预期** 抛 `IOException`，`kind == WriteZero`，`transferred == 2`（此前已接受量恰为 2）。`writeAll` 不以 0 进展忙等重试，也不把 0 当成功。目标中已有前 2 字节 `vw`。

**步骤 3** 换一个新目标：第一次 `write` 接受 2 字节；第二次 `write` 先接受 1 字节、随后抛错（该次调用的 `transferred == 1`）。

**预期** 抛 `IOException`，顶层 `transferred == 3`（2 + 1）。聚合恰好计入一次：此前成功返回值之和 2，加上失败那一次的 1。目标中已有 `vwx` 3 字节，剩余 2 字节未被接受。

**要点** 步骤 3 的 3 是工具调用边界的累计进度（2 + 1），不是对 `causes` 的递归相加。

### A.3 成功的短计数不携带未报告错误

**前提** 某 `Reader.read` 返回 2（请求 8）。

**预期** 这不表示后面还会出错，也不表示已经到末尾；调用方必须继续读。反过来，如果实现已经观察到错误，它**不能**用一个短成功返回把错误丢弃：除了 `BufferedReader` 的预读延迟报告（见 D.1），错误必须在本次调用抛出。

## B 空请求与生命周期

### B.1 健康对象上的空请求

**前提** 用一个记录底层调用次数的包装器包住某个健康来源与目标。

**步骤** 在未关闭状态下调用 `read(Array<Byte>(0))`、`write(ByteView(""))`、`consume(0)`、`reserve(0)`。

**预期**

| 调用 | 返回值 | 底层调用次数增量 | 位置变化 |
|---|---|---|---|
| `read(空数组)` | 0 | 0 | 无 |
| `write(空视图)` | 0 | 0 | 无 |
| `consume(0)` | — | 0 | 无 |
| `reserve(0)` | — | — | 无，不扩容 |

**要点** 空 `read` 的 0 **不**证明 EOF。这与非空 `read` 在末尾返回 0 是两种不同事实，调用方不能用同一个判断处理它们。

### B.2 非空 EOF 与空 read 的 0 必须区分

**前提** 空 `BytesReader`（`length == 0`）。

**预期** `read(Array<Byte>(4))` 返回 0，表示“本次观察到的末尾”；`read(Array<Byte>(0))` 也返回 0，但表示“没有工作可做”。前者可以据此结束一次读取循环，后者不能——若循环条件写成“读到 0 就继续”，空数组会无限循环，因此调用方必须先判断请求是否为空。

### B.3 已关闭对象的空请求

**前提** 一个已 `close()` 的 `BufferedReader`。

**步骤 1** 直接调用 `reader.read(Array<Byte>(0))`。

**预期** 抛 `IOException(kind == Closed)`。关闭检查发生在空请求判断**之前**。

**步骤 2** 若对象具备写能力（如 `BufferedWriter`），调用 `write(ByteView(""))`。

**预期** 抛 `IOException(kind == Closed)`。

**步骤 3** 全局 `readExact(reader, Array<Byte>(0))`，以及 `writeAll(writer, ByteView(""))`——后者必须用一个独立的、已关闭的 `BufferedWriter`，因为 `BufferedReader` 不实现 `Writer`，把同一个对象传进 `writeAll` 首先就不满足类型约束。

**预期** 两者**都无条件成功**，不抛异常，也不检测对象是否已关闭。这是明确的无工作约定：工具在没有工作时不做任何检查。它与步骤 1、2 的差别是**有意的**——直接调用进入对象，工具在没有工作时根本不进入对象。

### B.4 空队列与后来的追加

**前提** 空 `ByteQueue`。

**步骤 1** `read(Array<Byte>(4))`。

**预期** 返回 0；`peek()` 返回空视图。

**步骤 2** 随后 `write(ByteView("hi"))`，再 `read(Array<Byte>(4))`。

**预期** 返回 2，内容 `hi`。这是**新一次**读取，不是“等待中的读取被满足”。

**要点** 队列没有“稍后再来”状态，也没有 `endInput`。它不是管道。

### B.5 `ChainReader` 不回访已跳过的成员

**前提** `ChainReader([first, second])`，`first` 当前返回 0（EOF），`second` 有 3 字节；之后 `first` 又被追加了数据。

**步骤** 连续读取。

**预期** 第一次 `read` 看到 `first` 返回 0 后永久推进到 `second`，返回 `second` 的 3 字节；此后继续从 `second` 读。**不会**回头再问 `first`，即使它后来有了数据。

**补充** 空数组 `ChainReader([])` 的 `read` 直接返回 0。

## C 缓冲读取与逻辑位置

### C.1 预读 8、消费 3

**前提** `BufferedReader` 的 `capacity == 8`，底层是位置 0 起、内容为 `abcdefghijkl` 的来源。先调用 `peek()`：缓存为空，按填充路径取得一批 8 字节 `abcdefgh`，物理位置变为 8。`peek` 不消费，因此未消费预读为 8，逻辑 `position == 0`。

**步骤 1** `read(destination[3])`。

**预期** 返回 3，内容 `abc`。缓存中仍有 `defgh` 5 字节，物理位置仍为 8。

**步骤 2** 查询 `position`。

**预期** 返回 **3**（底层物理位置 8 减未消费预读 5）。查询**不**调用底层 `seek`，**不**丢弃缓存。

**步骤 3** `seek(SeekFrom.Current(1))`。

**预期** 返回 4。目标 4 落在现有缓存区间 `[0, 8)` 内，因此只移动游标，**不**调用底层 `seek`。

**步骤 4** `read(destination[1])`。

**预期** 返回 1，内容 `e`——即**原输入索引 4** 的字节。

**要点** 若实现把 `position` 直接等同于底层游标，步骤 2 会得到 8，步骤 3 会定位到 9，读出错误的字节。这是预读必须扣减的直接后果。

### C.2 查询不清缓存

**前提** 同 C.1 状态（`position == 3`，缓存中 `defgh` 5 字节未消费）。

**步骤** 依次查询 `position`、`length`（底层具备 `Sized`）、`bufferedBytes`。

**预期** 三者都只读；`bufferedBytes == 5`；缓存仍然有效，后续 `peek()` 仍返回剩余 5 字节 `defgh` 的视图，不触发新的底层读取。

**要点** 查询不移动游标、不消费数据、不丢弃缓冲、不 `flush`。

### C.3 缓存不足时只补一批

**前提** 缓冲容量 8，缓存为空，目的数组小于容量（因此不走直读路径）。

**步骤** `read(destination[3])`。

**预期** 只补充**一批**（一次底层读取，最多 8 字节），从缓存交付 3 字节后返回；剩余部分留在缓存。**不**为了凑满调用方数组之外的需求继续等待第二批数据。

**对照** 若目的数组不小于容量且缓存为空，则走 C.4 的直读路径，不填缓存。

### C.4 大块直读绕过缓存

**前提** 缓冲容量 8，缓存为空，`destination.size == 64`（不小于容量）。

**步骤** `read(destination[64])`。

**预期** 底层直接读入 `destination`，**不**填充本层缓存；返回计数按底层实际返回值（可短）。此后缓存仍为空，`bufferedBytes == 0`，`position` 的增量等于底层实际返回的字节数。

**补充** 若缓存**非空**，即使目的数组很大也先从缓存交付（快速路径），缓存耗尽后才可能走直读。

## D 缓冲输出、flush 与定位

### D.1 同一次底层读取“先给数据再报错”

**前提** `BufferedReader` 的 `capacity == 8`，缓存为空。底层的**同一次** `read` 先写入 5 字节 `abcde`，随后抛 `IOException(T = 5, kind = TimedOut)`。注意是**同一次调用**内先交付后失败，而不是“第一次成功 5 字节、第二次才失败”——后者根本不会触发延迟报告（那时包装器尚未进行第二次读取，也就没有错误可记住）。

**步骤 1（填充路径）** `read(destination[5])`。

> 目的数组必须**小于**容量（这里是 `5 < 8`）才进入填充路径。若写成 `destination[8]`，`8 >= 8` 成立且缓存为空、无待报告错误，按 6.1 会走直读路径，结果是**当次抛 `TimedOut(T = 5)`**，不会产生延迟报告——这正是本用例要避免的错位。

**预期** 返回 5，内容 `abcde`，**不抛异常**。包装器保存这 5 字节的有效前缀与待报告错误 `E`（3.16）。

**步骤 2** 再次 `read(destination[4])`。

**预期** 抛 `E`（即那个 `TimedOut`），顶层 `T == 0`——本次调用没有取得任何新字节，以前取得的 5 字节早已交付。`E` 随后被清除。

**步骤 3** 第三次 `read(destination[4])`。

**预期** **不会重复报告同一个 `E`**（只报告一次）。此时缓存已空且 `E` 已清除，包装器会重新访问底层；若底层再次产生新的超时，那是一个**新的** `TimedOut` 异常，与步骤 2 的 `E` 不是同一个。

**步骤 4（`copy` 的填充路径）** 同样的来源，`copy(from, to)` 使用**工作区 4 字节**。

**预期** `copy` 先取得并写出 4 字节，再取得并写出剩余 1 字节（共写出 5），之后的下一次读取才遇到 `E`。得到的 `CopyException`：`readBytes == 5`，`writtenBytes == 5`，`pending` 为空。

**步骤 5（`copy` 的直读路径）** 同样的失败模式，但 `BufferedReader` 的 `capacity == 8`、缓存为空、`copy` 使用**工作区 8 字节**。

**预期** 目的数组不小于容量，走直读路径，因此**不进延迟报告**——这里不延迟的原因是**走了直读**，不是“没有取得字节”：底层确实交付了 5 字节。错误当次传播，且该次失败附带的 5 字节前缀按 7.4 进入 `pending` 而不自动写出。得到 `CopyException`：`readBytes == 5`，`writtenBytes == 0`，`pending.size == 5`。

**要点** 步骤 4 与步骤 5 的差别完全来自工作区大小决定的执行路径，因此两者都必须固定参数才能验收，并且**各自使用重新初始化的来源与包装器**——步骤 4 结束后包装器已经有消费进度与清除过的 `E`，不能接着用它跑步骤 5。

`copy` 统计的是**已经取得的 5 字节**，不把底层物理预读量再加一遍；延迟报告的 `T` 是 0，不是 5。

**新增验收：待报告错误不得被目的数组大小绕过**

在已进入“缓存耗尽且 `E` 存在”的状态后（例如先 `peek()` 取得 `abc` 并保存 `E`，再 `consume(3)` 耗尽缓存），分别用大小为 `1`、`capacity`、`capacity + 1` 的目的数组调用 `read`。**三个用例彼此独立**：每个都重新建立“`n == 0` 且 `E` 存在”的初始状态（重新构造包装器与来源），而不是在同一实例上连续三次调用——状态机规定 `E` 只报告一次，在同一实例上重复调用得到的是“第一次抛 `E`、后两次走正常路径”，那验证不了本条规则。

| 目的数组 | 预期 |
|---|---|
| `1` | 抛 `E`，`T == 0` |
| `capacity` | 抛**同一个** `E`，`T == 0` |
| `capacity + 1` | 抛**同一个** `E`，`T == 0` |

三者都必须先报告 `E` 且**不增加底层调用次数**。若大数组走了直读并重新访问底层，同一份输入的错误可见性就会取决于缓冲区大小——这是缺陷，不是实现选择。

### D.2 底层 10 字节、接受 3 字节后的逻辑位置

**前提** `BufferedWriter` 包住一个 `position == length == 10` 的目标，无 pending。

**步骤 1** `write(ByteView("xyz"))`。

**预期** 返回 3。逻辑 `position == 13`，逻辑 `length == 13`；目标物理 `length` 仍为 **10**（3 字节在 pending 中）。

**步骤 2** 查询 `position` 与 `length`。

**预期** 分别返回 13、13。查询**不** `flush`，`bufferedBytes == 3`。

**步骤 3** `seek(SeekFrom.Begin(0))`。

**预期** 先提交 3 字节 pending（物理长度变为 13，`bufferedBytes == 0`），然后定位；返回 0。

### D.3 越尾定位不虚增长度

**前提** 目标 `length == 10`，无 pending。

**步骤 1** `seek(SeekFrom.Begin(100))`。

**预期** 返回 100。`position == 100`，而 `length` 仍为 **10**。`seek` 不扩展数据，也不补零。

**步骤 2** `write(ByteView("Z"))`。

**预期** 逻辑 `length == 101`（100 之后补零间隙再加 1 字节）；物理 `length` 在 `flush` 前仍为 10。

**要点** `length` 是数据长度，不是游标位置。若把越尾定位当作扩展，步骤 1 之后 `length` 就错了。

### D.4 部分 flush 后保留未提交后缀

**前提** 目标 `length == 0`，`BufferedWriter` 已接受 5 字节 `abcde`（pending 5）。

**步骤 1** `flush()`。目标第一次 `write` 接受 2 字节，第二次 `write` 抛 `IOException(T = 0)`。

**预期** 抛 `IOException`，顶层 `T == 2`（本次从本层 pending 交给下层的字节数）。已提交的 2 字节被移除，剩余 **3 字节** `cde` 保留在 pending 中。目标物理长度变为 2。

**步骤 2** `flush()` 再次调用，目标此时正常接受。

**预期** 只提交 `cde` 3 字节。**不重复**已提交的 `ab`。目标内容变为 `abcde`，物理长度 5，`bufferedBytes == 0`。

**步骤 3** 改为另一场景：pending 已有 3 字节 `cde`，目标仍处于失败状态。此时 `write(ByteView("fg"))` 需要先为腾出空间提交旧 pending，提交失败。

**预期** 本次 `write` 抛 `IOException`，`T == 0`——新输入的接受量是 0，旧 pending 的提交进度只出现在 `causes` 中。不得把旧 pending 的进度冒充成“新输入的已接受量”。

**要点** 步骤 3 是进度归属的核心案例。若此处报 `T == 2`（旧 pending 的提交量），调用方会误以为 `fg` 的前两个字节已被接受，从而跳过它们。

### D.5 正文与换行的进度不丢失

**前提** `Utf8Writer` 包住一个目标：接受正文 `hi`（2 字节）后，写 LF 的调用抛错。

**步骤** `writeLine("hi")`。

**预期** 抛 `IOException`，顶层 `T == 2`——正文的 2 字节已经接受，LF 失败不能让这 2 字节的进度消失。文本实例随后进入 `Faulted`。

**补充** 不保证文本原子性：目标中已经出现 `hi`。

## E 内存类型

### E.1 `MemoryStream` 的写入、越尾与补零

**前提** `let s = MemoryStream.fromBytes(ByteView("abc"))`。此时 `length == capacity == 3`，`position == 0`。

| 步骤 | 操作 | `position` | `length` | 内容 |
|---|---|---|---|---|
| 1 | `seek(SeekFrom.Begin(1))` | 1 | 3 | `abc` |
| 2 | `write(ByteView("X"))` | 2 | 3 | `aXc` |
| 3 | `seek(SeekFrom.Begin(5))` | 5 | 3 | `aXc` |
| 4 | `read(destination[4])` | 5 | 3 | 返回 **0** |
| 5 | `write(ByteView("Y"))` | 6 | 6 | `aXc\0\0Y` |

**预期要点**

- 步骤 2 写覆盖 `position` 处内容并推进 `position`，不延长 `length`（仍在已有 3 字节范围内）。
- 步骤 3 的越尾定位**不**扩容、不补零。
- 步骤 4 因 `position >= length` 返回 0，不阻塞。
- 步骤 5 补零间隙后才写入，`length` 变为 6，内容第 4、5 字节为 0。

### E.2 `setLength` 与 `position` 的独立性

**前提** E.1 结束时内容为 `aXc\0\0Y`，`length == 6`，`position == 6`。

**步骤 1** `setLength(2)`。

**预期** `length == 2`，`position` **保持 6**。不承诺返还容量（`capacity >= 2`）。

**步骤 2** `read(destination[4])`。

**预期** 返回 0（`position > length`）。

**步骤 3** `setLength(6)`。

**预期** `length == 6`，`position` 仍为 6；索引 0、1 保持不变（`a`、`X`），重新暴露的索引 2..5 全为 **0**，不得出现此前的 `c`、`\0`、`\0`、`Y` 残留。此时 `position == length`，故 `write(ByteView("Z"))` 追加到末尾，内容变为 `aX\0\0\0\0Z`，`length == 7`。

**补充** `ensureCapacity(0)` 在以上任意状态调用都**不**改变 `length`、`position`、`capacity`。

### E.3 `toArray` 复制全部有效内容

**前提** `MemoryStream` 内容 `abcdef`，`position == 4`，`length == 6`。

**步骤** `toArray()`。

**预期** 返回 6 字节 `abcdef`——**全部**有效内容，不是从 `position` 开始的 `ef`。`position` 不变。

### E.4 `ByteQueue` 的环形复用

**前提** 空 `ByteQueue`。

| 步骤 | 操作 | `size` | 未消费内容 |
|---|---|---|---|
| 1 | `write(ByteView("ab"))` | 2 | `ab` |
| 2 | `read(destination[1])` | 1 | `b` |
| 3 | `write(ByteView("cd"))` | 3 | `bcd` |

**预期** 步骤 3 的写入使用被步骤 2 释放的头部空间（或其后空间），**不**因“曾经写入过 4 字节”而按累计写入量扩容。`size` 是未消费量，不是已写入总量。

**步骤 4** 循环“写 1 字节、读 1 字节”一万次。

**预期** 在无并发使用的前提下，`capacity` 保持在初始增长后的量级，**不**随循环次数线性增长；队列只在未消费量确实超出容量时按几何策略增长。`toArray` 返回的是独立快照，不引用队列存储，因此不构成前提；只有仍存活的旧 `peek` 视图可能引用旧存储，而它影响的是**堆保留量**（旧数组何时可回收），不是 `capacity` 这个当前分配量。两个量必须分开描述。

### E.5 `reserve` 的两种不动作情形

**前提** `ByteQueue` 当前 `size == 1`，`capacity == 8`。

**步骤 1** `reserve(0)`。

**预期** 无任何动作：`capacity` 仍为 8，不搬移数据。

**步骤 2** `reserve(3)`。

**预期** 保证还能容纳 3 个额外字节；`size` 不变（仍为 1），未消费内容不变。增长时未消费的一段或两段数据各只复制一次。

### E.6 持久快照与临时视图不混淆

**前提** `MemoryStream` 内容 `abc`。

**步骤 1** `let view = s.peek()`。

**预期** 返回 3 字节视图（从 `position == 0` 到 `length`）。这是**临时**视图。

**步骤 2** `let snapshot = s.toArray()`。

**预期** 独立的 3 字节数组。`toArray` 只读取当前内容生成快照，**不改变**流的区间与存储，因此步骤 1 的 `view` 在此步骤**仍然有效**（见 interfaces.md 3.14 的失效表）。

**步骤 3** `let taken = s.takeBytes()`。

**预期** 返回 3 字节；流被清空：`length == 0`、`position == 0`、`capacity == 0`。

**步骤 4** `s.write(ByteView("Z"))`，`s` 内容变为 `Z`。

**预期** `taken` 仍为 `abc`，`snapshot` 仍为 `abc`，都不受后续写入影响。步骤 1 的 `view` 则已因 `takeBytes`（其后又被 `write` 强化）失效：它仍可安全访问，但**不保证**内容仍为 `abc`。

**要点** 别名关系必须分两组说清，不能笼统称“返回数组”：

| 两个对象 | 是否保证无别名 |
|---|---|
| `snapshot`（`toArray` 的结果）与流 | **保证**无别名：`toArray` 复制一次 |
| `snapshot` 与 `taken`（`takeBytes` 的结果） | **保证**无别名：两者是独立分配 |
| 旧 `view`（`peek` 的结果）与 `taken` | **不保证**：`takeBytes` 可以转交原存储，两者可能共享同一块内存 |

需要与任何其他对象隔离的副本时，用 `toArray`，或对 `takeBytes` 的结果再复制一次。

## F 视图与别名

### F.1 `BytesReader` 与原数组有别名

**前提** `let data = Array<Byte>(3, repeat: 0x61)`；`let reader = BytesReader(ByteView(data))`。

**步骤 1** `data[0] = 0x62`，然后 `reader.read(destination[1])`。

**预期** 读到 `0x62`。视图与数组共享存储。

**步骤 2** 对读取到的缓冲区做修改，再读 `data`。

**预期** `data` 不变。只读是**访问方向**的限制，不是对来源的冻结。

**要点** 文档必须说“只读访问”，不得说“数据不可变”。

### F.2 `MemoryStream.fromBytes` 与原数组无别名

**前提** 同一 `data`；`let stream = MemoryStream.fromBytes(ByteView(data))`。

**步骤 1** `data[0] = 0x62`。

**预期** 流的内容仍以 `0x61` 开头。构造时已复制一次。

**步骤 2** 写入流，再读 `data`。

**预期** `data` 不变。

### F.3 `ByteView.slice` 不复制

**前提** `let v = ByteView("abcdef")`。

**步骤** `let s = v.slice(2, 3)`；查询 `s.size`；写 `s.toArray()`。

**预期** `s.size == 3`，`s[0] == 0x63`（`c`）；`slice` 本身不分配字节存储，`toArray()` 才复制。

**边界** `slice(4, 3)`（超出）抛 `IndexOutOfBoundsException`；`slice(6, 0)` 合法，得到空视图；`slice(0, 7)` 越界。区间判定必须用减法形式，`start + length` 溢出 `Int64` 时仍须拒绝而不是放行。

## G 文本层

### G.1 四字节 rune 跨多次短读

**前提** 内容为 U+1F600（`F0 9F 98 80`），来源每次只返回 1 字节。

**步骤** `readRune()`。

**预期** 返回 `Some` 该 rune。解码器最多用 4 字节暂存跨调用拼接，不因短读而失败。

**对照** 同一个 rune 通过一个阻塞 `Reader` 以多次正数短读送达时结果相同。**不**把“跨多次短读”与“分批 feed 同一个队列”混为一谈（见 G.3）。

### G.2 嵌入 NUL

**前提** 内容为 `a\0b`。

**步骤** 依次 `readRune()`。

**预期** `Some('a')`、`Some(U+0000)`、`Some('b')`、`None`。NUL 是合法字符，不是结束标记。

### G.3 半个 rune 在队列里就是截断输入

**前提** `ByteQueue` 中只有 `E4 BD`（一个三字节汉字的前两字节），交给 `Utf8Reader`。

**步骤** `readRune()`。

**预期** 抛 `IOException(kind == InvalidData)`，`T` 为已消费的源字节数（2）。**不**假装等待以后 `write` 补齐。

**对照** 若来源是一个阻塞 `Reader`，同样的两个字节之后还会到达第三个字节，则解码器在同一次 `readRune()` 内继续等待并成功返回该字符。差别不在字节内容，而在**来源是否还能提供更多数据**：队列的当前内容就是全部输入。

**结论** 增量 feed 式解码不在本设计范围内。

### G.4 非法与截断序列

| 输入 | 结果 |
|---|---|
| `FF` | `InvalidData` |
| `C0 AF`（过长编码） | `InvalidData` |
| `E4 BD`（三字节序列缺尾） | `InvalidData` |
| `F0 9F 98`（四字节序列缺尾） | `InvalidData` |
| `ED A0 80`（代理区） | `InvalidData` |

**预期** 一律报 `InvalidData`，不做替换字符降级。失败后 `Utf8Reader` 进入 `Faulted`：后续 `readRune()` 报 `Faulted` 且 `T == 0`，首个错误保留在 `causes` 中；`close()` 仍有效。

### G.5 行输入 `a\r\nb\nc\r`

**前提** 内容恰为字节 `61 0D 0A 62 0A 63 0D`，缓冲容量小到 CR 与 LF 可能跨缓冲边界。

**步骤** 连续 `readLine(maxBytes: 100)`。

**预期**

| 次序 | 返回 | 消费的字节 |
|---|---|---|
| 1 | `Some("a")` | `a`、`CR`、`LF` |
| 2 | `Some("b")` | `b`、`LF` |
| 3 | `Some("c")` | `c`、`CR`（随后 `peek` 见 EOF，确认无 `LF`） |
| 4 | `None` | 无 |

**要点**

- CRLF 的 CR 与 LF 跨缓冲区时仍按一个行结束符处理。
- 末尾的裸 CR 之后遇到 EOF，判定为行结束，返回 `Some("c")`；若后面还有数据，`readLine` 会等待下一个字节来确认。
- 最后一个行结束符之后**不**再生成一个空行：第 4 次返回 `None` 而不是 `Some("")`。

### G.6 单独一个换行

**前提** 内容为 `0A`。

**预期** 第一次 `readLine` 返回 `Some("")`（空行），第二次返回 `None`。空行与 EOF 必须可区分。

### G.7 CR 位于数据末尾时的阻塞

**前提** 来源是一个尚未到达 EOF 的阻塞 `Reader`，内容暂时只有 `a\r`。

**步骤** `readLine(maxBytes: 100)`。

**预期** 调用**阻塞**，等待下一个字节或 EOF 才能判定 CR 后是否跟着 LF。这是同步阻塞接口的直接后果，不是实现缺陷。若在此期间预读失败，本次 `readLine` 抛该错误，实例返回 `Faulted`，**不**把错误伪装成“输入已结束”。

### G.8 文本层没有字节定位

**前提** 一个 `Utf8Reader`。

**步骤** 尝试查询 `position`、`length`，或调用 `seek`。

**预期** 编译失败：这三个成员不存在。需要按字节定位时使用字节层（`BytesReader`/`MemoryStream`），在已知 UTF-8 边界处重建文本 `Reader`。

### G.9 `readToEnd` 的上限判定：字节版与文本版不同

**前提** 两种情形共用输入 `abc` 后接 U+1F600（`F0 9F 98 80`），`maxBytes == 3`。

| 版本 | 结果 | 已消费字节 | 说明 |
|---|---|---|---|
| 字节版 `readToEnd` | `IOException(LimitExceeded)` | 4 | 达到 3 字节上限后只额外探测 **1** 个字节即确认超限 |
| 文本版 `Utf8Reader.readToEnd` | `IOException(LimitExceeded)` | 7 | 必须消费**完整**的 4 字节 rune 才能确认“加入它会超限” |

**预期** 字节版 `T == 4`，文本版 `T == 7`。两版都**不**返回部分结果。

**补充** 输入恰为 `abc`（3 字节）时两版都成功返回；`maxBytes == 0` 对空输入成功，对非空输入超限（字节版 `T == 1`，已消费的探测字节不由工具撤销）。

### G.10 `readUntil` 的边界

**前提** 内容为 `,abc`。

| 调用 | 结果 | 消费 |
|---|---|---|
| `readUntil(',', maxBytes: 100, includeDelimiter: true)` | `Some(",")` | `,` 一个字节 |
| `readUntil(',', maxBytes: 100, includeDelimiter: false)` | `Some("")` | `,` 一个字节 |
| `readUntil(',', maxBytes: 0, includeDelimiter: false)` | `Some("")` | `,` 一个字节（返回内容为空，不含分隔符） |
| `readUntil(',', maxBytes: 0, includeDelimiter: true)` | `LimitExceeded` | 分隔符计入返回内容，超过 0 |

**补充** 空输入上 `readUntil` 返回 `None`（只有起始即 EOF 才是 `None`）；有内容但无分隔符时返回全部内容。

### G.11 `readByte` 与 `writeByte` 不逐次分配

**前提** 一个有 1 字节内容的 `BytesReader` 与一个 `ByteWriter` 目标。

**步骤** `readByte()`、`writeByte(0x41)`。

**预期** 分别返回 `Some(byte)` 与成功；两者都不构造单元素 `Array<Byte>`。`readByte` 在末尾返回 `None`（不是 0 或异常）；`writeByte` 失败时 `T` 只能是 0 或 1。

### G.12 `BytesReader` 直接接入文本层

**前提** 内容为 `a你b` 的 `BytesReader`。

**步骤** `let text = Utf8Reader(reader)`；连续 `readRune()`。

**预期** 依次得到 `a`、`你`、`b`、`None`。**不**产生第二层预读数组（`BytesReader.peek` 已经给出连续可读区）。`MemoryStream` 同理；只有裸 `Reader` 需要显式套 `BufferedReader`。

## H 复制与进度聚合

### H.1 目标接受 2 字节后失败

**前提** 源一次 `read` 返回 5 字节 `abcde`；目标第一次 `write` 接受 2 字节，第二次 `write` 抛 `IOException(T = 0)`。

**步骤** `copy(from, to)`。

**预期** 抛 `CopyException`：

| 字段 | 值 |
|---|---|
| `readBytes` | 5 |
| `writtenBytes` | 2 |
| `transferred` | 2（等于 `writtenBytes`） |
| `pending.size` | 3 |
| `pending` 内容 | `cde`——精确的、已读出但未被接受的后缀 |
| `kind` | 触发它的目标异常 `kind` |

**恢复方式** 先处理 `pending`（不会重复 `ab`），再继续从源读取；不要重新从源读那 3 个字节。

### H.2 源附部分数据后失败

**前提** 源的 `read` 返回 3 字节后，在下一次 `read` 抛 `IOException(T = 2)`（即报错时又带出 2 字节有效数据）。

**预期** `CopyException.readBytes` 包含那 2 字节（`5`），`pending` 精确保存差额。工具**不自动**把报错时附带的部分数据写进目标——它交由 `pending` 保留，由调用方决定。

**要点** 这与 `Writer` 的短成功不同：失败调用附带的前缀是“可以救回的数据”，不是“已经完成的工作”。把它直接写入目标会掩盖错误，丢弃它则会丢失数据。

### H.3 调用方工作区被复用

**前提** `buffer: Array<Byte>` 由调用方提供；复制过程中产生 `pending` 3 字节。

**步骤 1** 捕获异常后，立即 `buffer[0] = 0xFF`。

**预期** 异常的 `pending` 不变。使用调用方数组时，异常路径把未写后缀**复制一次**到独立存储。

**步骤 2** 对比：使用默认重载（内部工作数组）。

**预期** 异常直接持有该数组，`copy` 不再复用；此处**不**发生额外的后缀复制。

### H.4 嵌套缓冲的 flush 计数按层归属

**前提** `inner = BufferedWriter(base, capacity: 16)`，初始 pending 5 字节；`outer = BufferedWriter(inner)`，初始 pending 3 字节。**必须注入失败点**，否则内层不会有异常进度：没有错误时内层只是正常提交 8 字节，写不出 `transferred = 5` 这种数值。

**步骤 1** `outer.flush()`。

**预期** 外层把 3 字节交给内层，外层 pending 清空。此时 `inner.pending == 8`（原来的 5 加新来的 3），`inner.capacity == 16` 足以容纳，因此不触发内层的额外提交。

**步骤 2** 内层接着向下层提交：`base` 第一次 `write` 接受 5 字节，第二次 `write` 抛 `IOException(T = 0)`。

**预期**

| 边界 | 异常 `transferred` | 保留状态 |
|---|---|---|
| `outer.flush` | 3 | 外层 pending 已清空（那 3 字节确已交给内层） |
| `inner.flush` | 5 | 内层保留 3 字节 pending；下层的异常作为 `causes` |

**要点** 顶层异常的 `T` 是外层边界的量，不是 3 + 5 = 8；内层的 5 只出现在 `causes` 里的一层原因中。两层各自只报告“本次从本层交给下一层”的字节数。

### H.5 计数边界与停止政策

**前提** 流式 `copy` 已累计 `Int64.Max - 2` 字节，来源还有更多数据。

**步骤** 继续 `copy`。

**预期** 实现必须在**发起读取之前**把本次请求量缩小到剩余表示空间以内（这里是 2 字节），而不是先读再检测溢出——溢出发生时来源已经前进，异常字段就无法表示精确的累计值。达到 `Int64.Max` 后**不得**为了探测 EOF 再多读一个字节。

最后 2 字节读写都成功后的可验收结果：

| 字段 | 值 |
|---|---|
| `kind` | `LimitExceeded` |
| `readBytes` | `Int64.Max` |
| `writtenBytes` | `Int64.Max` |
| `transferred` | `Int64.Max`（等于 `writtenBytes`） |
| `pending` | 空 |
| 来源调用 | **不再**调用探测 EOF |

**范围** 同样的“先缩请求”适用于：`readToEnd` 的 `maxBytes` 探测、`BufferedWriter` 的逻辑位置检查（仅底层具备 `Seekable` 时）、`offset + size`、`size + additional`。

**要点** “使用受检算术”只排除回绕，不回答“耗尽时怎么停”。允许在到达上界前停止，是规范要求，不是实现自由。

## I 限额组合

### I.1 正确顺序：限额在内，预读在外

**前提** 原始源内容 100 字节；`limit == 10`。

**步骤** 按 `Utf8Reader(BufferedReader(LimitedReader(raw, 10)))` 组装，连续 `readLine(maxBytes: 100)` 直到 `None`。

**预期** 最多只能从原始源逻辑消费 10 字节；`LimitedReader` 达到上限后返回 0，文本层看到 EOF。**不**出现“预读把原始源读到第 20 字节”的情况，因为限额贴着原始源、位于预读缓冲的**内侧**。

### I.2 错误顺序会越过片段末尾

**前提** 同上，但组装成 `Utf8Reader(BufferedReader(raw))` 且 `LimitedReader` 在外侧。

**预期** 缓冲器的预读已经在原始源上读过片段边界之外的字节。此时“最多返回 N 字节”也许仍然成立，但“最多读走 N 字节”**不**成立。

**要点** 这两种限制是不同的东西：

| 限制 | 由谁表达 | 作用对象 |
|---|---|---|
| 输入片段最多多少字节 | `LimitedReader.limit` | 从原始源逻辑消费的量 |
| 单次返回内容最多多少字节 | `maxBytes` | 返回的字符串 |

把两者混为一谈会导致“以为限制了读取量，实际没有”。

### I.3 片段边界落在 rune 中间

**前提** 原始源内容 `a` 加三字节汉字的前两字节；`limit == 3`。

**步骤** 按 I.1 的顺序组装并 `readRune()` 两次。

**预期** 第一次返回 `Some('a')`；第二次抛 `IOException(InvalidData)`——片段结束按 EOF 处理，而 EOF 处的截断序列是严格错误，不是“等待更多数据”。

### I.4 已经预读过的来源无法追回

**前提** 原始源是一个已经预读了 20 字节的 `BufferedReader`；在其外侧新增 `LimitedReader(raw, 10)`。

**预期** 新增的限额只能限制从这个包装器**逻辑消费**的量，已经发生的 20 字节预读无法撤回。文档不得声称限额能阻止已经发生的读取。

## J 关闭

### J.1 `leaveOpen` 的两种结果

**前提** 一个可观察关闭状态的底层 `Resource`。

| 配置 | `wrapper.close()` 后 | `wrapper.isClosed()` | `base.isClosed()` |
|---|---|---|---|
| `leaveOpen: true`（默认） | 本层缓存释放 | `true` | `false` |
| `leaveOpen: false` | 先 flush（输出侧）再关底层 | `true` | `true` |

**补充** 底层不是 `Resource` 时，`leaveOpen: false` 也只结束包装器自己的生命周期。

### J.2 关闭两次

**步骤** 连续两次 `close()`。

**预期** 第二次是**无操作**，不抛异常，不重复 flush，不重复关闭底层。

### J.3 flush 与 close 同时失败

**前提** `BufferedWriter(leaveOpen: false)`，pending 2 字节；`flush` 因底层 `write` 失败，底层 `close` 也失败。

**步骤** `close()`。

**预期**

- 抛一个 `IOException`。
- `causes` 按 `flush`、`close` 的**发生顺序**排列，两个原因都在，后者不覆盖前者。
- 顶层 `kind` 取首个 `IOException` 原因的 `kind`；本例两个原因都是 `IOException`，因此类别来自 `flush` 的失败。
  若首个原因是程序错误或分配失败，则**不包装**为 `IOException`：必要清理完成后按宿主异常规则传播原始异常，见 4.5。
  这是 4.6 表格中“沿用原因分类”的场景之一：透明传播（直接转发底层异常）与 `copy` 同样沿用触发原因的分类。
  三者的共同点是“本层没有自行判定错误类别”，而不是只有 `close` 如此；其余场景下 `causes` 只是背景信息。
- 包装器**仍然**进入 Closed，`isClosed() == true`，`bufferedBytes == 0`。
- 不保留可重试的 pending：那 2 字节无法通过再次 `close()` 提交。

**要点** 需要重试提交的调用方必须先显式 `flush`，处理失败后再 `close()`。

### J.4 关闭后的操作面

**前提** 两个分别关闭的包装器：已关闭的 `BufferedReader`（底层为 `Seekable & Sized`）与已关闭的 `BufferedWriter`（底层为 `Seekable & Sized`）。两者能力不同，必须分开验收：`BufferedReader` 不实现 `Flusher`，对它调用 `flush` 不是“抛 `Closed`”，而是**不存在该方法**。

| 已关闭对象 | 应抛 `IOException(Closed)` 的成员 | 不适用 |
|---|---|---|
| `BufferedReader` | `read`、`peek`、`consume`、`readByte`、`seek`、`position`、`length` | `flush`（无此成员）、`write`（无此成员） |
| `BufferedWriter` | `write`、`writeByte`、`flush`、`seek`、`position`、`length` | `read`、`peek`（无此成员） |

**预期** 上表左列成员全部抛 `IOException(kind == Closed)`；两者 `isClosed()` 均返回 `true`，`bufferedBytes == 0`。

**补充** 输入侧关闭**丢弃**本层预读区；`leaveOpen: true` 不承诺把物理游标退回逻辑位置。需要继续消费时继续用同一个包装器，不要绕开它去读底层。

### J.5 位置查询既不关闭也不提交

**前提** `BufferedWriter` 有 3 字节 pending。

**步骤** 查询 `position`、`length`、`bufferedBytes`。

**预期** 三次查询都不 `flush`、不关闭、不丢弃 pending。查询后 `bufferedBytes` 仍为 3，底层物理长度不变。

### J.6 关闭时 I/O 失败与程序错误混合

**性质** 契约推演，不是运行结果。两个例子的差别只在两类失败的**先后顺序**，用于固定 4.5 的混序规则。

**例一：`IOException` 在前。**
**前提** `BufferedWriter(leaveOpen: false)`，pending 2 字节；`flush` 因底层 `write` 失败（`IOException(Other)`）；拥有下层的 `close` 因该实现自身缺陷抛出 `IndexOutOfBoundsException`。
**步骤** `close()`。
**预期** 抛出的是 `IndexOutOfBoundsException`。已发生的 `IOException(Other)` 不再作为顶层结果，也不作为 `causes` 附在其上。包装器仍进入 Closed，`bufferedBytes == 0`，下层只被尝试关闭一次。

**例二：程序错误在前。**
**前提** 同例一，但 `close` 阶段内部先触发 `IndexOutOfBoundsException`，随后 `flush` 阶段报告 `IOException(Other)`。
**步骤** `close()`。
**预期** 同样抛 `IndexOutOfBoundsException`；后到的 `IOException` 不改变结论，也不把类别改回 `Other`。终结状态与例一相同。

**要点** 只要混有两类失败，`close` 就只报告程序错误，`IOException` 的细节（`kind`、已下交的进度）在该次调用上不可得。要区分“是否因 I/O 失败”必须先修复程序错误再重新观察，不能把该异常当作可重试的 I/O 失败处理。
