# oros.io 双模型异步接口规范

> 设计规范（冻结输入）。本页是 `oros.io` 的 `Async`、`Direct`、IOOptions 与 Operation 的唯一规范签名来源。共享类型见[基础契约](../../oros/foundations.md)。这些签名已随限定平台交付实现；可编译入口以源码和 [API 手册](../../oros/api.md) 为准。

## 1. 记法与共同边界

本页 I/O 公开名称归提议包 `oros.io`，ByteView 来自 `oros.bytes`。
CancellationToken／CancellationSource 来自 `oros.concurrent`，分别见[令牌](../../oros/foundations.md#3-cancellationtoken)与[取消源](../../oros/foundations.md#4-cancellationsource)。
MonotonicInstant 来自 `oros.time`。`method(args) -> T` 表示业务结果；
显式模型在完整声明中返回 `Operation<T>`，
直接模型在轻量任务中普通调用并可挂起。声明使用 `text` 围栏；示例中的 `await`、任务作用域和区间均为规范记法，不是对当前 SDK 的语法承诺。

复用 [ByteView](../../oros/foundations.md#2-byteview)、
[SeekFrom](../interfaces.md#35-enum-seekfrom)、[公共错误类型](../interfaces.md#4-错误模型)
和 [CopyException](../interfaces.md#44-copyexception)，本页不重声明同名枚举或异常。
I/O 公共错误仍以父级 interfaces.md 为准，其中包含 Cancelled、Busy、BrokenPipe 及操作截止时间的分类说明；
完整阅读与交付依赖为[总览列出的十四页闭包](design.md#1-范围与阅读入口)，不能脱离共享基础、平台边界及同步公共定义单独交付。

`Byte`、`Array<Byte>`、`Int64`、`Bool`、`Unit`、`Option<T>`、`String`、`Rune` 是基础类型。
`MonotonicInstant` 的归属、同一时钟域与 MonoTime／Duration 互操作职责见[共享时刻契约](../../oros/foundations.md#5-monotonicinstant)，本页只规定 I/O 截止行为。

`ByteView` 的只读访问不保证底层存储不可变；数组别名仍可改写。继承的行为写在能力接口上，具体类只规定差异。默认 `leaveOpen=true`，
表示借用下层的关闭责任，不允许绕过包装器访问其所独占的方向。

**异常位置。** 可在无等待、无 I/O 时判定的纯参数错误在调用点同步抛出。返回 `Operation` 的方法把 Closed、Busy、I/O
错误、取消、超时及依赖实际状态才能确定的范围错误保存为最终结果，由 `await` 观察；Direct 方法在调用点抛出对应异常。立即成员的异常都在调用点抛出。
动态范围错误仍为 IllegalArgumentException，不包装为 IOException；已完成的前置 I/O 不回滚。
分配失败和程序错误也不包装为 `IOException`。

**执行前提。** 两模型都需要宿主可挂起任务及结构化作用域。Async 通过 `await` 挂起，Direct 在调用栈内挂起当前轻量任务；外部 I/O
等待不占用调度工作线程。缺少执行上下文时，可能等待的方法在任何 I/O 前抛 `IllegalStateException`，不偷偷退化为阻塞当前 OS 线程。
纯参数校验仍在此前执行。构造器、纯查询和立即内存管理方法不要求该上下文。

## 2. 取消、选项与操作结果

```text
IOOptions
    init(token: CancellationToken = CancellationToken.none,
         deadline: Option<MonotonicInstant> = None)
    token -> CancellationToken
    deadline -> Option<MonotonicInstant>

Operation<T>
    isCompleted -> Bool
    requestCancel() -> Unit
    await -> T
```

### 2.1 CancellationToken

共享只读信号的成员、none、并发通知与安全注销仅见 [oros.concurrent 的 CancellationToken](../../oros/foundations.md#3-cancellationtoken)。
本节不重声明类型契约。

### 2.2 CancellationSource

构造、幂等取消、不 reset 及通知成本仅见 [oros.concurrent 的 CancellationSource](../../oros/foundations.md#4-cancellationsource)。
取消后 I/O 的最终结果与借用退役由下文 IOOptions／Operation 规定。

### 2.3 IOOptions

**功能** 给一个公开调用指定不可变取消令牌和绝对截止时刻。

**参数** `token` 默认 none；`deadline` 默认 None，Some 必须来自同一宿主单调时钟。**结果**
两个只读属性返回构造值。**行为** 整段工具与包装器向下传递同一选项及绝对 deadline，不重置相对 timeout。
**失败及进度** 已过期是操作的 TimedOut(0)，不是选项构造错误。**并发与成本** 可共享；O(1) 元数据，不持有用户字节区。

**规范示例** `IOOptions(deadline: Some(D))` 在时刻 6 和 9 发起的两次下层调用仍都使用 D=10。

**令牌示例** `IOOptions(token: CancellationToken.none)` 不因令牌主动停止，但仍受 deadline、宿主取消和资源终结影响。

**协议组合。** `withEarlierDeadline(candidate: MonotonicInstant): IOOptions` 取较早时刻，不替换令牌或解除继承的停止。`checkClock(clock: Clock): Unit` 拒绝与宿主或组合成员不同域的既有期限；`checkActive(clock: Clock): Unit` 在验域后检查继承停止、令牌、当前作用域和期限，已停止时以相应 `IOException(0)` 拒绝。两者都是入口预检，不登记或退役请求。

### 2.4 Operation

**功能** 稳定、可等待的最终结果载体，不是新任务或线程。

合法调用在调用时开始尝试，可能在返回载体前已经完成，没有额外 start。`isCompleted` 只查询最终完成，不鼓励忙轮询。
`requestCancel()` 幂等且只发请求，不等待；资源 abort 的操作载体忽略它。`await` 没有参数，也没有独立的“超时放弃等待”重载，
可重复观察同一值或异常，不重放 I/O。

> **注意**
>
> 重复观察数组或视图仍得到同一对象或同一存储，不为结果做快照，也不延长 peek 使用期。丢弃 Operation 不停止已提交 I/O，不提前归还缓冲。

**参数** 类型参数 T 是业务结果。**结果与失败** 最终成功 T 或本次最终异常；isCompleted=true 同时保证原操作已退役，见第 5 节。
对于 `ProviderEngine` 的普通请求，公开完成（含失败）表示本次接纳的方向槽、普通完成 credit 和字节预留已经归还。
通过 `await` 或 Direct 调用观察到业务最终结果后，继续同向 I/O 不会因该旧请求得到 `Busy(0)`；其他竞争或容量不足仍可拒绝。入参、上下文或自等待检查的异常不表示观察到最终结果。
**并发与使用期** 创建者及其结构化作用域负责已启动操作的收尾，await 不转移归属。
创建者取消时先请求其拥有的 I/O 停止，等待借用退役后才展开调用栈；其他观察者的取消按第 2.6 节处理。
并行任务由宿主结构化作用域组织，本包不设计 spawn、TaskGroup 或 select。

**时钟回调重入。** `ProviderEngine` 的首次终结时钟登记有一个同步等待限制：在该回调执行链上，可以取得 Async 句柄，但等待同一终结、等待宿主退出，或等待同绑定仍可由本终结投递 `Closed` 的未决普通请求，会抛 `IllegalStateException`。这按宿主已知状态判定，不预测 provider 是否将独立完成。拒绝 `await` 本身不改原操作，也不回滚此前已接纳的请求或已生效的 abort 升级。其他任务、其他绑定、已完成或已进入结算而只待权威归还的请求仍按通常规则观察。注销回调也不得同步等待依赖自己退出的操作或宿主。依据见 [Provider §3](../../oros/provider.md)。

**成本** 立即完成允许直接携带结果；挂起时才需要等待状态。不承诺所有语言绑定零分配，不以复用内部结果对象为由加入单次消费限制。

**规范示例** `op = writer.write(ByteView("abc")); await op == 3; await op == 3`
只写一次。

**取消源示例** `source.cancel(); await op` 中，只有后一个动作观察最终进度与缓冲归还。通用 Promise／任务完成设施归 `oros.concurrent` 的规划职责，不等同本页的 I/O Operation。

### 2.5 跨层停止上下文

**功能** 使工具、包装器及资源清理继承同一次公开操作的停止状态，不增加公开参数或新任务框架。

每次公开操作在任何热启动动作之前建立内部停止上下文，合并用户 token、原绝对 deadline、该 Operation 的局部取消，
以及操作所属任务的取消。Direct 调用使用同一契约的隐式上下文，不要求先分配 Operation。上下文不修改 IOOptions 或用户 token；
requestCancel 不会把 CancellationToken.none 变为已取消，也不会取消无关的后续公开操作。
宿主通过 [`CancellationToken.subscribe`](../../oros/foundations.md#3-cancellationtoken) 接入用户信号，独占管理原绝对 deadline。
用户发出取消与请求锁存停止是不同事件；原生 provider 的提交许可及锁存遵循[单一仲裁点](../../oros/provider.md#39-提交与终结仲裁)。

所有 Async／Direct 能力暴露 `ClockedIO.clock`，指向驱动该外观的 `Clock`；缓存访问前以此时钟检查 deadline。库内部派生
`IOOptions` 时附带父 `StopContext`，公开构造器仍只有 token 与 deadline。每层在子操作热启动前建立独立子上下文并单向
继承父停止状态；局部 `requestCancel` 只作用于本层及其后代，不反向取消父操作。每个子操作仍独立登记作用域退役。
具有 deadline 的多资源组合须在第一次状态变化前验证参与资源的 `ClockDomain` 一致。

内部调用在进入下层方法之前继承父上下文，继承与启动必须共同仲裁。父停止已锁存时，下层不能先启动排空再补发取消；
父停止与子请求提交竞争时，先提交的原请求可以晚完成，停止先锁存则不得启动该请求。仅在下层方法返回句柄后调用 requestCancel 不合规。
父停止也须唤醒或请求停止已经登记的子操作，并等待其退役；不能只阻止下一轮循环而遗留当前请求。

普通数据路径在停止后不再发起新数据 I/O。清理路径区分“禁止继续排空”与“仍须释放”：

- close 的停止上下文贯穿排空和释放，包括局部 requestCancel 与宿主取消；保护清理阶段不清除已有停止状态。
- 下层 close 在热启动之前已继承禁止排空状态。它跳过 flush，仍完成自身及所拥有下层的释放。
- close 排空首次失败也禁止后续各层重新排空；已锁存的分类保持不变，后到释放错误只按序加入 causes。
- abort 及资源级必要释放不受排空取消阻止；其借用退役等待仍不可跳过。

继承的是锁存原因的标识、类别及禁止排空状态，不是尚未完成的父异常对象。每层按自己的调用边界报告进度和子动作原因，
不得形成父子异常环或重复累加进度。清理中发起不排空的下层 close 属于停止后的必要释放，不属于新一轮数据传输。

下层已在 Closing 时，新 close 仍共享首次政策；显式局部停止及由拥有者传播的停止请求可以停止该共享收尾的排空，
其效果与对同一关闭操作 requestCancel 一致，不以替换后续 IOOptions 实现。资源已经 Closed 时仍成功无操作。

**规范示例** 两层拥有关系的写缓冲器使用未取消的 IOOptions。外层 close 局部取消后，内层旧 flush 可结算已提交前缀，
但随后进入内层 close 时已禁止排空；只释放，不能重新写剩余 pending。两层最终各释放一次。

### 2.6 创建者、观察者与作用域

**归属。** 热启动操作在调用时归属创建它的任务及其结构化作用域，在任何 I/O 前登记。内部子操作继承该公开操作的归属与停止上下文。
转交句柄、跨任务 await 或重复观察都不转移归属；本包不提供归属转移接口。重复 close 共享首次关闭操作及其归属。

**观察。** 允许多个任务并发 await 同一 Operation，均观察同一最终值或异常；数组／视图仍是同一存储，使用者须协调可变别名及失效动作。
任务 A 创建 op、任务 B 仅 await op 时，B 的宿主取消不自动取消 A 的操作，也不修改其稳定结果。
B 继续等待该次最终结果与借用退役，本次 await 仍观察原值或异常，随后宿主在 B 的下一取消检查点交付 B 自身的取消。
没有独立放弃该次等待的接口，因此 B 的取消处理可能延迟到 A 的操作结束；不能把这一等待宣称为及时取消保证。

B 若显式调用 op.requestCancel，则是在请求停止共享操作，所有观察者最终都观察该操作的同一结算结果。
A 或其所属作用域取消也会请求停止 op；资源拥有者按第 2.5 节传播停止并非仅作为观察者退出等待。
Direct 普通调用及共享 close 的等待者采用相同归属与观察政策，不为 Direct 新建公开操作载体。

**退出。** 无论正常退出还是异常退出，所属作用域都须收拢仍在途的热启动操作：请求可取消操作停止，等待全部原请求退役，
不可取消的 abort 则直接等其完成。丢掉句柄不脱离这一责任。保护清理阶段须继续完成拥有资源的释放，
但不能清除禁止排空状态。作用域只等待 I/O 结果不代替资源所有者显式 close/abort。

文件和流的受管绑定通过 [公共 `spawnScoped` 入口](../../oros/foundations.md#6-最小任务作用域)建立归属。
[宿主登记协议](../../oros/provider.md#6-父子上下文与作用域)独立于用户 token 与观察句柄；首次资源终结登记失败的收拢见 [Provider §3.2](../../oros/provider.md#32-入口)。

**规范示例** A 发起 write，B 与 C 并发 await。只取消 B 时写继续，最终三者仍可观察相同写入计数；
若 B 显式 requestCancel，则写按原请求退役后的精确进度取消，B 不会得到一份独立的零进度结果。

### 2.7 提供者与宿主接入责任

下表规定宿主与 provider 共同履行的行为义务。首版跨包接入使用公开扩展协议，不依赖兄弟包 `internal`，
也不把轮询用户 token 当作停止通知。

| 接入能力 | 必须保证的行为 |
| --- | --- |
| 操作创建与完成发布 | 启动前登记归属及父停止上下文；结果仅结算一次；完成发布具有必要的 release/acquire 可见性 |
| 停止检查与登记 | 与停止请求原子排序，检查后登记不得丢失取消；不可仅在下层返回句柄后补绑定 |
| 注销与状态寿命 | 完成前注销或安全收拢通知，迟到通知不得访问已释放状态；仍持有引用的通知只做幂等检查 |
| 子调用与清理进入 | 热启动之前继承禁止排空状态；保护释放不屏蔽既有停止；关闭与中止仍只释放一次 |
| 等待与唤醒 | 登记与条件检查不丢唤醒；只调度恢复，不在内部锁中重入执行用户续体 |
| 原请求退役 | 证明请求不再访问参数及内部借用存储，并结算最终精确进度；取消确认不能替代原完成 |
| 定位委托 | 按第 3.6 节把子定位成功和上层元数据提交连成同一次定位仲裁，不追加取消后的状态查询 |
| 发布的只读视图 | 对端异常不破坏已发布内容；在读侧自主失效前不得清零、覆盖或归还复用池 |

独立叶子文件和原始流分别用 [`ProviderEngine.bindFile` 与 `bindStream`](../../oros/provider.md#31-取得扩展面) 装配。
流复用本页的读、写、`WriteShutdown` 与 `Resource` 契约；用户 token 由宿主通过 [`CancellationToken.subscribe`](../../oros/foundations.md#3-cancellationtoken) 接入。
组合 provider 的跨包接入不属于这两个装配入口；本页的包装器义务与业务签名不变。

接入层没有这些能力时，该绑定不能宣称符合本规范；不得用阻塞调度线程、丢弃进度或令牌轮询模拟遗漏的保证。
原子提交是结果与状态一致性的要求，不是固定耗时承诺。任意大小的数组复制仍为 O(n)，不得据“短临界段”推导实时性；
提供者须说明大复制、固定容量管道及不可中断定位阶段的调度延迟预算，本提案没有测量或实时性保证。

### 2.8 仓颉宿主绑定边界

下列条件把上一节的语言无关责任落实到普通仓颉库；源码依据见[平台页](../../oros/platform.md#6-仓颉等待与稳定内存边界)。
它们是绑定的接纳条件，不是已经实现的标准宿主 API。

1. “宿主取消”指 `oros.concurrent` 作用域，或满足通知／登记契约的外部宿主发出的停止事件，不是任意标准 Future.cancel。
   Oros 自己的 CancellationSource 可以通知等待者；外部取消须显式接入真实通知路径，不用轮询标志伪造无丢通知。
2. 可用公开 Mutex／Condition、原子量和 spawn 组织状态、条件检查与挂起。Condition 通知和条件检查在同一同步协议内排序，
   不直接调用私有 CJThreadPark，也不继承 ThreadContext；通知只调度恢复，不在内部锁中执行用户续体。
3. 普通 CJThread 路径可以构成 Direct 的协作等待基础；foreign／exclusive 上下文不因此获准。
   绑定只接纳自身建立或已验证的可挂起上下文，不假定公开 API 可读取全部私有调度状态。
   缺少合规上下文仍按第 1 节在 I/O 前抛 IllegalStateException，不退化为阻塞调度工作线程。
4. 启动前登记操作归属并继承停止上下文；所属作用域退出先请求停止再等待退役，释放阶段不恢复排空许可。
   观察者取消不改写他人操作结果。第 2.5／2.6 节、关闭链和 seek 仲裁仍完整适用，标准 ThreadGroup 的存在不替代这些义务。
5. Operation 的 await 是语言无关规范动作，仓颉绑定可以用普通方法与协作等待表达；不声称需要或已经提供新的 async/await 语法。
   本页不把通用 Future、Promise 或任务完成设施直接视为合规的 I/O Operation。
6. 可选 Native Engine 是上述责任的一种实现路线：[协议页](../../oros/native-io.md)规定命令／完成队列、通知协议与退出顺序。
   native 完成记录不是公开 Completed，托管复制在结果发布之前完成；本页的签名、成员、入口顺序与错误种类不因此改变，
   队列算法也不在本页复制一份。

## 3. 完整能力声明与契约

末尾 `options` 均为可选命名参数。两套类型独立存在，不用别名或兼容 shim。position/length 是可等待的方法，不是隐藏挂起的属性。

### 3.1 Async 能力声明

```text
interface ClockedIO
    clock -> Clock

interface AsyncReader : ClockedIO
    read(destination: Array<Byte>, options: IOOptions = IOOptions()) ->
        Operation<Int64>

interface AsyncWriter : ClockedIO
    write(source: ByteView, options: IOOptions = IOOptions()) ->
        Operation<Int64>

interface AsyncByteWriter : AsyncWriter
    writeByte(value: Byte, options: IOOptions = IOOptions()) -> Operation<Unit>

interface AsyncFlusher : ClockedIO
    flush(options: IOOptions = IOOptions()) -> Operation<Unit>

interface AsyncSeekable : ClockedIO
    position(options: IOOptions = IOOptions()) -> Operation<Int64>
    seek(from: SeekFrom, options: IOOptions = IOOptions()) -> Operation<Int64>

interface AsyncSized : ClockedIO
    length(options: IOOptions = IOOptions()) -> Operation<Int64>

interface AsyncResizable : AsyncSized
    setLength(length: Int64, options: IOOptions = IOOptions()) ->
        Operation<Unit>

interface AsyncReaderAt : ClockedIO
    readAt(offset: Int64, destination: Array<Byte>, options: IOOptions =
        IOOptions()) -> Operation<Int64>

interface AsyncWriterAt : ClockedIO
    writeAt(offset: Int64, source: ByteView, options: IOOptions = IOOptions())
        -> Operation<Int64>

interface AsyncBufferedRead : AsyncReader
    peek(options: IOOptions = IOOptions()) -> Operation<ByteView>
    consume(count: Int64) -> Unit
    readByte(options: IOOptions = IOOptions()) -> Operation<Option<Byte>>

interface AsyncWriteShutdown : ClockedIO
    shutdownWrite(options: IOOptions = IOOptions()) -> Operation<Unit>

interface AsyncResource : ClockedIO
    close(options: IOOptions = IOOptions()) -> Operation<Unit>
    abort() -> Operation<Unit>
    isClosed() -> Bool

interface AsyncIterator<T> : ClockedIO
    next(options: IOOptions = IOOptions()) -> Operation<Option<T>>
```

### 3.2 Direct 能力声明

```text
interface DirectReader : ClockedIO
    read(destination: Array<Byte>, options: IOOptions = IOOptions()) -> Int64

interface DirectWriter : ClockedIO
    write(source: ByteView, options: IOOptions = IOOptions()) -> Int64

interface DirectByteWriter : DirectWriter
    writeByte(value: Byte, options: IOOptions = IOOptions()) -> Unit

interface DirectFlusher : ClockedIO
    flush(options: IOOptions = IOOptions()) -> Unit

interface DirectSeekable : ClockedIO
    position(options: IOOptions = IOOptions()) -> Int64
    seek(from: SeekFrom, options: IOOptions = IOOptions()) -> Int64

interface DirectSized : ClockedIO
    length(options: IOOptions = IOOptions()) -> Int64

interface DirectResizable : DirectSized
    setLength(length: Int64, options: IOOptions = IOOptions()) -> Unit

interface DirectReaderAt : ClockedIO
    readAt(offset: Int64, destination: Array<Byte>, options: IOOptions =
        IOOptions()) -> Int64

interface DirectWriterAt : ClockedIO
    writeAt(offset: Int64, source: ByteView, options: IOOptions = IOOptions())
        -> Int64

interface DirectBufferedRead : DirectReader
    peek(options: IOOptions = IOOptions()) -> ByteView
    consume(count: Int64) -> Unit
    readByte(options: IOOptions = IOOptions()) -> Option<Byte>

interface DirectWriteShutdown : ClockedIO
    shutdownWrite(options: IOOptions = IOOptions()) -> Unit

interface DirectResource : ClockedIO
    close(options: IOOptions = IOOptions()) -> Unit
    abort() -> Unit
    isClosed() -> Bool

interface DirectIterator<T> : ClockedIO
    next(options: IOOptions = IOOptions()) -> Option<T>
```

### 3.3 Reader.read

**功能** 读取当前可交付的字节前缀。

非空请求成功返回 1..destination.size，0 表示本次观察到的 EOF。暂未就绪的网络或管道挂起，不用 0 表示 WouldBlock。
有数据就交付，不等待凑满；成功不隐瞒本次已观察到的错误，唯一预读延迟规则见第 6 节。空请求按第 5 节顺序返回 0。

**参数** destination 是可写数组；options 见第 2 节。**结果** 有效前缀长度。**失败及进度**
IOException.transferred 是已写入目的区的有效前缀，可能非零。**并发与使用期** 占读槽，完成前目的区不得访问；完成后不再留存用于
I/O。内存型来源的目的区允许与来源区间重叠，语义等同 `ByteView.copyTo` 的 `memmove` 保证，与同步第 3.1 节一致；平台来源不承诺。
**成本** O(交付量)，预读成本由包装器另计。

**规范示例** 容量 8 的目的区得到 3；Direct 在 read 返回时得到 3，Async 在 await 时得到 3，二者都不继续等后 5 字节。

### 3.4 Writer.write 与 ByteWriter.writeByte

**功能** 接受字节前缀或单个字节。

write 非空成功必须为 1..source.size，接受可仅表示复制进本层缓存，不代表持久化或远端确认。底层违规返回 0 时整段工具报
WriteZero，不忙等。writeByte 成功接受一个字节，不以分配单元素数组作为默认实现。

**参数** source 是只读视图；value 是 Byte；options 同上。**结果** write 返回接受量，writeByte 返回
Unit。**失败及进度** write 的 transferred 是本次已接受量；writeByte 只能为 0 或 1，迟取消可能报 1。
**并发与使用期** 共用写槽；完成前不得经别名修改 source，完成后后端不再访问它，缓冲实现已把接受部分复制到自有存储。**成本** 常规 O(n)，
单字节 O(1)；越尾补零、扩容或提交旧 pending 另计。

**规范示例** 写 abcde 先成功 2，再从 cde 继续；不能重放 ab。两模型的单字节调用均无需数组。

### 3.5 Flusher.flush

**功能** 提交本层全部 pending，然后在下层具备同模型 Flusher 时传播。

不关闭资源、不改逻辑位置，不是降到低水位、落盘或对端确认。失败保留未提交后缀，可显式重试。Finished 写方向的 flush 无操作，资源 Closed
仍失败。

**参数** options。**结果** Unit。**失败及进度** transferred 仅计本次从本层 pending 交给下层的量，下层
flush 进度只在 causes，不相加。**并发与使用期** 占写槽，内部缓冲到最终完成才可回收。**成本** O(pending)，终端实现可无操作。

**规范示例** pending=5，接受 2 后取消，结果 Cancelled(2)、pending=3；下一次只提交后 3。

### 3.6 Seekable.position 与 seek

**功能** 查询或移动共享逻辑游标。

position 不消费、不定位、不 flush，允许大于 length。seek 按 Begin/Current/End 计算非负目标，使用受检算术；
定位本身不扩展数据。Current 以逻辑位置为基准。seek 的游标提交与成功结果统一仲裁：失败或取消不改变该调用边界的逻辑游标。
输出定位之前已完成的 flush 不回滚，其数据提交与目标定位是两个边界；可提前判定的纯参数错误不改状态。

**参数** from 是 SeekFrom；options 同上。**结果** 非负位置。**失败及进度** 纯参数范围错同步抛
IllegalArgumentException；依赖实际位置或排空后长度的范围错误通过最终结果报告，同为 IllegalArgumentException，
不撤销已完成的 flush。运行中 IOException、取消、超时的顶层 transferred=0，子动作在 causes。**并发与使用期**
共享游标独占槽，并与在途 At 请求互斥。**成本** 查询通常 O(1) 元数据；定位可能有 O(pending) 排空。

**规范示例** 底层位置 8、未消费 5，查询得 3；Direct position() 与 await Async position() 都不清缓存。

**定位仲裁。** 提供者可以等待准备条件，但在定位提交前锁存停止则不得再移动游标；一旦游标提交，定位成功也同时确定，
不能再报告 Cancelled(0)、TimedOut(0)、Closed(0) 或其他定位失败。不可中断的原子定位阶段若已开始，
中途取消只登记请求、不提前锁存失败，等待其确定结果；无其他失败且定位生效则成功，允许返回晚于 deadline。
该特例仅适用于 seek，不改变字节 read/write 的非零取消进度。

定位失败必须保证逻辑游标未改变，不能留下“实际已移动但仅报告相同异常”的状态。不能履约的原生入口不得直接提供此能力；
可使用能原子提交的原生定位，或以显式 offset 维护逻辑游标，但不能靠取消后额外查询、尝试回退或猜测错误类别来补偿。
此约束不保证先前 flush 的数据效果或长度变化回滚。

包装器发出下层 seek 后，定位结果仲裁委托给该子调用。等待期间上层停止请求向下传递，不独立锁存可覆盖子定位成功的失败；
下层成功时，本层缓存／位置元数据以不等待、不分配且不失败的步骤完成提交，公开 seek 同样成功。下层失败时保留本层原游标及未消费状态。
因此子 seek 成功已发布、上层任务尚未恢复的间隙，不能再把上层 seek 变成取消。若在发出子调用之前停止已锁存，则不调用下层。
缓存内定位不委托时，本层游标／E 的更新与成功也采用同一次仲裁。

### 3.7 Sized.length 与 Resizable.setLength

**功能** 查询逻辑总长度或改变它。

length 不定位、不 flush；扩大长度补零，缩短不移动 position，不承诺返还容量，重新扩大不得暴露旧字节。写方向 Finished 后
length 可查询，setLength 报 Closed。

**参数** length 必须非负；options 同上。**结果** 查询非负 Int64；修改 Unit。**失败及进度** 负参数同步失败；运行错误
transferred=0，副作用不回滚。**并发与使用期** 共享游标槽；setLength 与 At 请求互斥。**成本** 查询通常 O(1)，
扩大含清零和扩容，缩短可 O(1)。

**规范示例** position=5 时 setLength(0) 后位置仍为 5，下一次越尾写入先清零间隙。

### 3.8 ReaderAt.readAt 与 WriterAt.writeAt

**功能** 按绝对 offset 传输，不移动共享游标。

遵循 read/write 的短传输与空请求规则。readAt 在当前尾部返回 0；writeAt 可补零扩展，空写不扩展。不能通过未隔离的
seek+read/write 冒充并发定位请求。

**参数** offset 非负；destination/source 同读写；options 同上。请求与可表示范围相加前检查。**结果**
有效或接受前缀长度。**失败及进度** 参数错误同步抛；IOException 记录本次前缀。**并发与使用期** 平台提供者可并发处理多个定位请求，
无完成顺序保证；调用方确保目的区不重叠及写范围无冲突。内存介质仍单操作；seek/setLength 与在途定位请求互斥。**成本** O(n)，越尾写含
O(间隙)；不保存恢复共享位置。

**规范示例** 两次 readAt(0, a)、readAt(4096, b) 可由支持该能力的平台并行完成，先返回 b 不代表任何文件顺序。

### 3.9 BufferedRead.peek、consume 与 readByte

**功能** 获取连续只读段、显式消费，或读取单字节。

peek 不消费；缓存空时可等待填充，EOF 得空视图。它没有空请求参数，必须检查槽、取消与对端终态。consume 是立即、不等待、不做 I/O 的成员，
没有 options 或 Operation；count 必须非负且不超当前暴露的连续段。readByte 消费一个字节，EOF 为 None，
暂空则按介质规则等待或当前 EOF。

**参数** count 为消费量；其余只有 options。**结果** ByteView／Unit／`Option<Byte>`。**失败及进度**
peek 错误 transferred=0；readByte 为 0 或 1；consume 检查失败为 0，正数成功整体提交。consume
静态参数校验后先检查本端 Closed，再处理 0；正数争读槽，冲突同步 Busy。管道对端异常先于当前暴露范围检查报 BrokenPipe，见第 7 节。
**并发与使用期** 从发起 peek 到完成视图使用或消费，调用方独占读方向，详见第 5 节。**成本** peek/consume O(1) 元数据，
填充另计；readByte 无单字节数组分配。

**规范示例** 取得 abcd 后 consume(2)，下次从 cd 开始；consume(0) 不失效视图。管道环尾可能需要两次
peek/consume。

### 3.10 WriteShutdown.shutdownWrite

**功能** 提交已接受数据后结束写方向，保持读方向和资源所有权。

仅支持方向结束的类型提供此能力，文件不假称可向读者发送 EOF。普通预取消顺序与写槽适用；同向在途操作 Busy，不等待该操作结束再半关闭。接纳后进入
Finishing，失败或取消也最终 Finished，本层未提交余量被丢弃。完整竞争规则见第 8 节。

**参数** options。**结果** Unit。**失败及进度** 顶层 transferred=0，排空进度只在 causes，不回滚。
**并发与使用期** 共用写槽；完成后 write/writeByte/writeAt/setLength 报 Closed，重复 shutdownWrite
与 flush 无操作。**成本** O(pending)+后端结束等待。

**规范示例** pipe 写入 ab 后 shutdownWrite，读端先得 ab，再 EOF；isClosed 仍 false，还须
close/abort。

### 3.11 Resource.close、abort 与 isClosed

**功能** 收拢在途操作并释放本层及所拥有的下层。

close 可等待排空，abort 跳过排空但等待借用退役；两者不因在途操作 Busy。isClosed 是立即 O(1) 查询，仅整个对象 Closed 才
true，Closing/Aborting 虽 false 也已拒绝新数据调用。

> **注意**
>
> AsyncResource.close 和 AsyncResource.abort 均返回 `Operation<Unit>`。abort 不是立即成员，
> 不接受 options，不可取消；其 requestCancel 无操作。Direct abort 同样可挂起。

**参数** close 的 options 只限制排空，不能跳过释放；其余无参数。**结果** Unit／Bool。**失败及进度** 收尾顶层
transferred=0，首个失败决定 kind，后续原因按序加入 causes；失败后仍 Closed。**并发与使用期** close
重入共享首次收尾结果，abort 可升级 Closing；只释放一次。详见第 8 节。**成本** 等在途 I/O 结算及拥有资源释放，可能超过
deadline。

**规范示例** 预取消 close 仍进入 Closing、跳过排空并释放拥有的下层，最终报 Cancelled(0)，isClosed=true。

### 3.12 Iterator.next

**功能** 从同一文本位置读取下一项。

**参数** options。**结果** Some(T)，首次正常 None 后永久结束。**失败及进度** 取消、超时不是 None，也不把迭代器标为结束；
后续仍受文本 Faulted 约束。**并发与使用期** next 借用所属文本对象的方向槽，不独立复制输入，不拥有或自动关闭来源。**成本**
等于相应文本读取，详见第 6 节。DirectIterator 同样可挂起，不是同步 Iterator。

**规范示例** next 取消且零消费后，可用新 token 再取同一项；正常 None 后来源追加也不使旧迭代器复活。

## 4. 整段工具

### 4.1 两套完整声明

```text
readExactAsync<R: AsyncReader>(from: R, destination: Array<Byte>, options:
    IOOptions = IOOptions()) -> Operation<Unit>
readExactDirect<R: DirectReader>(from: R, destination: Array<Byte>, options:
    IOOptions = IOOptions()) -> Unit
writeAllAsync<W: AsyncWriter>(to: W, source: ByteView, options: IOOptions =
    IOOptions()) -> Operation<Unit>
writeAllDirect<W: DirectWriter>(to: W, source: ByteView, options: IOOptions =
    IOOptions()) -> Unit
readToEndAsync<R: AsyncReader>(from: R, maxBytes: Int64, options: IOOptions =
    IOOptions()) -> Operation<Array<Byte>>
readToEndDirect<R: DirectReader>(from: R, maxBytes: Int64, options: IOOptions =
    IOOptions()) -> Array<Byte>
copyAsync<R: AsyncReader, W: AsyncWriter>(from: R, to: W, options: IOOptions =
    IOOptions()) -> Operation<Int64>
copyAsync<R: AsyncReader, W: AsyncWriter>(from: R, to: W, buffer: Array<Byte>,
    options: IOOptions = IOOptions()) -> Operation<Int64>
copyDirect<R: DirectReader, W: DirectWriter>(from: R, to: W, options: IOOptions
    = IOOptions()) -> Int64
copyDirect<R: DirectReader, W: DirectWriter>(from: R, to: W, buffer:
    Array<Byte>, options: IOOptions = IOOptions()) -> Int64
remainingAsync<R: AsyncReader & AsyncSeekable & AsyncSized>(from: R, options:
    IOOptions = IOOptions()) -> Operation<Int64>
remainingDirect<R: DirectReader & DirectSeekable & DirectSized>(from: R,
    options: IOOptions = IOOptions()) -> Int64
```

### 4.2 readExact

**功能** 循环短读直到填满目标。每次只提交尚未填好的后缀。

**参数** from、destination、options。**结果** Unit。**失败及进度** 提前 0 报 UnexpectedEof；
底层失败为此前成功量加当前失败量，恰好计一次，不递归累加 causes。空目标无条件无工作成功，不查询底层生命周期、令牌或截止时间。**并发与使用期**
全调用独占源读方向；目的区到工具完成前不能访问。**成本** O(n)，无第二份目标数组。

**规范示例** 请求 8，来源依次 3、3、1、0，报 UnexpectedEof(7)。

### 4.3 writeAll

**功能** 循环短写直到全部接受。

**参数** to、source、options。**结果** Unit。**失败及进度** 底层失败累计当前工具量；违规零写报 WriteZero，
不自动重试任何错误（包括 Busy、Interrupted、Cancelled、TimedOut）。空源无条件无工作成功。**并发与使用期**
全调用独占目标写方向，source 到工具完成前不可修改。**成本** O(n)，循环不复制整段输入。

**规范示例** abcde 先接受 ab，下一次失败接受 c，工具 transferred=3，只能从 de 继续。

### 4.4 readToEnd

**功能** 有上限地收集剩余全部字节。

**参数** from；maxBytes 必须显式给出且非负；options。**结果** `Array<Byte>`。**失败及进度** 超限
LimitExceeded，不返回部分数组。刚到限额时至多多探测一字节，maxBytes=0 仍探测，额外消费计入 transferred；Int64
表示空间用尽时不探测，先报 LimitExceeded。任何失败保留累计消费数。**并发与使用期** 全调用独占源，内部累积数组到操作结算才可转移。
**成本** O(n) 空间；几何增长，最后取走内容，不再整段复制。

**规范示例** 上限 3，输入 abcd，报 LimitExceeded(4)，不能声称 d 未被消费。

### 4.5 copy

**功能** 读到 EOF 并完整提交各批数据，不隐式 flush/close 任一端。

**参数** from、to；指定 buffer 必须显式且非空；options。**结果** 目标接受总量 Int64。**失败及进度** 所有源或目标
I/O 失败（含 Busy、取消、超时）均为 CopyException，满足三个等式：

- transferred = writtenBytes。
- pending.size = readBytes − writtenBytes。
- readBytes = writtenBytes + pending.size，且两计数非负。

源部分失败时不自动写已读前缀；先结算后把它保留在 pending。目标失败保留尚未接受的连续后缀，不因 Busy(0) 清零 readBytes。默认一次分配
8192 字节工作区，失败结果直接持有它且不再复用；调用方 buffer 在失败时只把未写后缀复制一次到独立存储。完成前任何工作区不得复用或归还池；
结果仍引用默认工作区时，完成后也须保活。恢复必须先处理 pending 再读源，不自动重放。

**并发与使用期** 全调用独占来源读方向、目标写方向，共享游标对象则独占整个对象；不在两个端点持锁等待。**成本** O(n) 传输，一块工作区；
失败后缀最多一块工作区大小。

**规范示例** 读 abcde、目标接受 ab 后取消，CopyException(Cancelled, transferred=2,
readBytes=5, writtenBytes=2, pending=cde)。

### 4.6 remaining

**功能** 通过 length() 和 position() 返回 max(0, length−position)，不以 seek 往返计算。

**参数** from 具备声明中的三项能力；options。**结果** 非负 Int64。**失败及进度** 查询失败 transferred=0；
不消费、不 flush。**并发与使用期** 调用方独占共享游标对象，仍不是外部修改下的瞬时快照。**成本** 两次元数据查询，可能各自挂起。

**规范示例** length=10、position=13，结果 0，不定位回文件尾。

### 4.7 工具的独占前提与范围

全局工具不提供跨基础调用的事务性或排他租约。两个 writeAll 交错同一方向违反调用前提，不能依赖各次 write 的 Busy 捕获所有间隙，
也不保证输出块原子性。调用方在整个调用期间串行化相应方向，所有外观与别名都算同一个对象。

工具传递同一 IOOptions 和绝对 deadline；Busy 按失败处理，不变成 EOF/WriteZero，不自动重试，调用方不得忙轮询。计数接近
Int64.Max 时先缩请求再 I/O；表示空间为 0 时不得多读探测字节，按 LimitExceeded 报精确累计量。
offset+size、size+additional、position+pending 均以减法判界或受检加法处理，不让已执行进度超过可表示范围。

Busy 的零进度、无副作用保证限于本次调用自身在入口的接纳拒绝。包装器执行中传播下层 Busy 时，遵循当前公开方法的进度与 pending 规则：
flush 已下交 2 后遇到 Busy(0)，本次为 Busy(2)；为新 write 腾空间而已下交旧 pending 时，新 write 仍
Busy(0)，但旧提交副作用与原因不得丢失。工具也累计此前进度，不自动重试。

## 5. 入口、停止、并发与内存使用期

### 5.1 唯一入口顺序

普通数据方法按以下顺序检查：

1. 纯参数校验，包括 deadline 与该对象 `ClockedIO.clock` 的 `ClockDomain` 一致性；多资源组合在首个子调用前校验所有参与者。
2. 本端生命周期与文本 Faulted；资源 Closing/Aborting/Closed 或所请求写方向 Finished 报 Closed(0)，
   Closed 优先于 Faulted。
3. 空字节 read/write/readAt/writeAt 成功 0，无底层访问。
4. 取得本实例相应操作槽，冲突报 Busy(0)，不排队。
5. 检查取消与绝对 deadline 到期；用该外观的 `ClockedIO.clock` 检查 deadline。同时满足时先选显式取消，分别为 Cancelled(0)、TimedOut(0)。
6. 访问缓存或底层，包括管道对端终态检查。

执行上下文前提见第 1 节。预取消的非空请求无底层调用，不消费缓存；健康空请求不因取消失败，已关闭对象的空请求仍 Closed。全局空 exact/all
是不查询底层的无工作例外。peek 没有空请求形式，始终经过槽及取消检查。

管道对端放弃后旧写仍占槽时，新写先 Busy；槽释放后预取消新写为 Cancelled，未取消非空新写才是 BrokenPipe，空写仍 0。
对端终态不抢占上述入口顺序。close/abort 另按第 8 节接纳终结，不使用普通预取消拒绝规则。

### 5.2 终结原因只锁存一次

操作状态为 Pending → Stopping → Completed，也允许 Pending → Completed。

成功、本层检测失败、底层错误、Cancelled、TimedOut、由本对象终结发起的 Closed、对端异常发起的 BrokenPipe
共用一次终结原因锁存。第一次观察并锁存者决定最终结果类别。失败类别锁存后，后到错误可按序加入 causes，不改顶层 kind；后到错误的进度只计一次。
成功先锁存则晚取消无效，也不给成功值附加 causes。

该锁存只在**同一类别族内**排序（`IOException` 及其 `kind`）；close 期间出现的程序错误与分配失败不参与这一锁存，
按第 8.3 节的混序规则优先于任何已锁存的 `IOException` 传播。也就是说，“只锁存一次”约束的是 I/O 终结原因，
不是把所有异常类型压平成一个不可区分的结论。

停止先锁存后不再发起后续数据 I/O，但等待已提交请求结算；第 8 节的必要释放仍须执行，并继承第 2.5 节的禁止排空状态。
**计数不在锁存停止原因时冻结**：写 3 字节，先锁存取消，后端最终接受 3，最终仍是 Cancelled(3)。失败并不表示必须还有剩余字节。

seek 使用第 3.6 节的提交仲裁特例：准备阶段可以停止，游标提交后不能再以取消失败覆盖成功。
包装器等待子 seek 时把定位仲裁委托给子调用，避免下层成功而上层取消导致状态不可判定；已停止的 seek 不追加 position 查询。

Stopping 不能对外作为完成。驱动必须证明原请求不再访问调用方参数或内部借用存储，并已结算精确进度，才发布 Completed。
对委托给 provider 的请求，结果封存不等于公开完成；须等权威控制块实际归还，再由宿主归还接纳资源并提交公开结果，见 [Provider §3.9](../../oros/provider.md#39-提交与终结仲裁)。
取消确认消息不替代原请求退役；不要求调用方 await 或保留句柄才进行结算。close 等待后端结算，不等待用户观察结果。

### 5.3 借用与保活

只有 Completed，或 Direct 调用返回／抛出之后，后端才保证不再访问调用方参数区。期间实现保活存储，调用方：

- 不得修改写源，即使经其他数组或视图别名。
- 不得访问读目的区，也不得把区间移动到另一操作、复用或归还池。
- 不得复用工具内部工作区；默认 copy 的工作区若由失败 pending 继续引用，还须保持到结果释放。

保活不等于地址固定。原生驱动负责固定地址或安全中转，不能承诺所有后端零复制。任务取消时必须先等所属在途操作借用退役，再允许栈展开；丢掉 Operation
引用不解除宿主作用域的收尾责任。

**仓颉 native 接入顺序。**

- 就绪式的即时非阻塞 foreign 调用可使用合法的短期 acquire/release，指针不跨挂起或下一轮登记；不要求此类后端都增加中转复制。
- 跨等待的完成式请求使用拥有所有权的 native buffer，不设计长期托管数组 pin。原请求与通知状态都退役前不释放该存储；
  写在提交前把本次请求数据复制到 native 存储，之后保留最终实际接受量。
- 读在原请求退役、最终有效前缀 k 确定后，只把该 k 字节复制到调用方目的区。
  读失败或取消仍先交付有效前缀，再发布带 k 的最终错误；未传输后缀不写。若本次退役结果成功，则按同一前缀发布成功量。
- 结果发布前完成托管复制和必要的 native 释放／收拢，并安全注销或收拢通知。分配失败按语言原有规则传播，不伪装 IOException；
  native 分配失败时不提交 I/O。
- 中转不缩短上述公开借用期：调用方仍到 Completed，或 Direct 返回／抛出后才可复用源／目的区。
  存储保活、稳定地址、逻辑队列容量与全部 native 内存用量不是同一个保证。
- NetPollNotifyDel 返回、取消确认或普通 Future 的取消标记都不能独自证明原请求／回调退役。
  不能验证该条件的后端不得宣称合规；[平台资格表](../../oros/platform.md#3-四类接入资格)同时约束精确进度和接入能力。
- 采用可选 Native Engine 时，命令接纳、完成记录消费与 native-quiescent 屏障的完整顺序见[协议页](../../oros/native-io.md)：
  完成记录入队不等于公开 Completed，dispatcher 只在该前缀复制与必要释放之后发布结果。

取消或超时不回滚外部变化。能报告精确进度且保持一致性时，不强制关闭资源。真实不可恢复错误按资源的 Faulted/Closed 契约处理。
无法确定停止或进度的旧 API，必须等待可确定的原生最终结果，或明确不支持接入该入口，不能捏造 transferred=0。deadline 是停止工作的界限，
不是准时返回保证；不可中断后端可能在 deadline 之后才安全完成。

精确进度始终属于当前公开调用：此前成功量加本次失败量，不递归加 causes。copy 取消仍报告 CopyException，kind 为锁存的
Cancelled/TimedOut，transferred=writtenBytes，pending 保留 readBytes−writtenBytes。

### 5.4 操作槽与方向

| 对象／动作 | 允许与拒绝 |
| --- | --- |
| 独立收发流 | 最多一个读槽与一个写槽，一读一写可并行；第二个同方向操作 Busy(0) |
| 读槽成员 | read、readByte、peek；consume 正数是立即争槽动作 |
| 写槽成员 | write、writeByte、flush、shutdownWrite 共用；writeAt 依定位规则 |
| 共享游标对象及所有内存介质 | read/write/seek/position/length/setLength 共用独占槽；内存 readAt/writeAt 与存储管理也共用 |
| 平台 ReaderAt/WriterAt | 可支持多个定位请求，不改共享游标，不承诺完成顺序；seek/setLength 与在途定位请求互斥 |
| 包装器 | 独占下层对应方向；下层共享游标则独占整个逻辑流，leaveOpen 不放开别名访问 |
| close/abort | 不因在途操作 Busy，主动停止并等待结算 |
| isClosed、计数属性 | 无 I/O 的瞬时查询，不报 Busy，不承诺跨任务一致快照 |

槽由共享资源实例持有。一个资源若提供 Async 与 Direct 两种外观，不能各建一套槽；混用外观、引用或包装器不能绕开约束。
平台定位能力不自动放开重叠读目的区或冲突写范围。

包装器公共方法持有本包装器的槽直到该公开方法完成。内部递归工作复用持有权，不重新争用自己的槽；下层方向由独占使用前提保护。本文不新增
beginOperation、公开锁租约或跨两个 copy 端点持锁协议。

### 5.5 立即动作的互斥

consume、isClosed、bufferedBytes/size/capacity/remainingLimit、构造器与内存管理成员均不返回
Operation、不接受 options。纯计数查询不报 Busy；fromBytes 是独立构造，不占现有实例的槽。
ensureCapacity/reserve/clear/toArray/takeBytes/clone 访问现有存储，与在途数据动作互斥，冲突在调用点报
Busy(0)。

consume 的静态参数校验后先检查本端 Closed，再处理 count=0。正数共用读槽，被占同步 Busy，不等待。管道对端异常时取得槽后先
BrokenPipe(0)，不把被清空的队列误报成范围错误；其余情形才检查当前暴露范围并提交消费。

全部检查、head/size 推进、本端 close/abort、对端终止引起的队列重置，必须在同一不挂起临界区内排序，不能检查后被清空再继续推进。
consume 先提交则全部生效；本端终结先提交则 Closed(0)，对端异常终结先提交则 BrokenPipe(0)。没有 Operation
句柄也必须参与此互斥。

### 5.6 peek 的独占区间

调用方从发起 peek 开始，直到完成使用视图或消费，独占读方向，包括结果已完成但 await 尚未恢复的区间。此时槽可能已释放，其他读违反前提，不保证一定被
Busy 拦截。

视图有效至读侧自身的后续失效动作：正数消费、非空 read/readByte、peek、成功定位、存储变更或本端 close/abort。
挂起本身不失效，也不延长使用期；空读写、consume(0)、纯查询及无存储变化的容量管理不失效。
读侧所有者须协调同端别名上的失效动作，不能让另一任务关闭本读端后继续使用旧视图。

管道生产者只追加到空闲区，不覆盖未消费视图。对端 abort 可以废弃逻辑队列并使后续读取／消费 BrokenPipe，
但不能撤销已成功发布的 peek 视图内容保证，包括结果已完成而 await 尚未恢复的区间。直到读侧自身的失效动作发生前，
原字节不得被清零、覆盖或交回可被复用的池。abort 不等用户释放视图，也不增加公开租约；实现须保留必要存储。
这份内容保证不意味着队列仍可消费；对端异常后的正数 consume 仍 BrokenPipe(0)，该失败不改写已发布视图。

旧 ByteView 能保活内存，不保证失效后内容；它不是不可变快照或池化内存租约。要跨后续变更保留内容，用 toArray 一次复制。
本包不公开跨操作的内部可写缓冲。

## 6. 载体、包装器与 UTF-8

### 6.1 Async 具体类型完整声明

```text
class AsyncBytesReader : AsyncBufferedRead & AsyncReaderAt & AsyncSeekable &
    AsyncSized
    init(source: ByteView)

class AsyncMemoryStream : AsyncBufferedRead & AsyncByteWriter & AsyncReaderAt &
    AsyncWriterAt & AsyncSeekable & AsyncResizable
    init(capacity: Int64 = 0)
    static fromBytes(source: ByteView) -> AsyncMemoryStream
    capacity -> Int64
    ensureCapacity(minimum: Int64) -> Unit
    toArray() -> Array<Byte>
    takeBytes() -> Array<Byte>
    clone() -> AsyncMemoryStream

class AsyncByteQueue : AsyncBufferedRead & AsyncByteWriter
    init(capacity: Int64 = 0)
    size -> Int64
    capacity -> Int64
    reserve(additional: Int64) -> Unit
    clear() -> Unit
    toArray() -> Array<Byte>
    takeBytes() -> Array<Byte>

class AsyncBufferedReader<R: AsyncReader> : AsyncBufferedRead & AsyncResource
    init(input: R, capacity: Int64 = 8192, leaveOpen: Bool = true)
    bufferedBytes -> Int64
    conditional R <: AsyncSeekable : AsyncSeekable
    conditional R <: AsyncSized : AsyncSized

class AsyncBufferedWriter<W: AsyncWriter> : AsyncByteWriter & AsyncFlusher &
    AsyncResource
    init(output: W, capacity: Int64 = 8192, leaveOpen: Bool = true)
    bufferedBytes -> Int64
    conditional W <: AsyncSeekable : AsyncSeekable
    conditional W <: AsyncSeekable & AsyncSized : AsyncSized
    conditional W <: AsyncWriteShutdown : AsyncWriteShutdown

class AsyncChainReader<R: AsyncReader> : AsyncReader
    init(inputs: Array<R>)

class AsyncLimitedReader<R: AsyncReader> : AsyncReader
    init(input: R, limit: Int64)
    remainingLimit -> Int64

class AsyncUtf8Reader<R: AsyncBufferedRead> : AsyncResource
    init(input: R, leaveOpen: Bool = true)
    readRune(options: IOOptions = IOOptions()) -> Operation<Option<Rune>>
    readLine(maxBytes: Int64, options: IOOptions = IOOptions()) ->
        Operation<Option<String>>
    readUntil(delimiter: Rune, maxBytes: Int64, includeDelimiter: Bool = true,
        options: IOOptions = IOOptions()) -> Operation<Option<String>>
    readToEnd(maxBytes: Int64, options: IOOptions = IOOptions()) ->
        Operation<String>
    runes() -> AsyncIterator<Rune>
    lines(maxBytes: Int64) -> AsyncIterator<String>

class AsyncUtf8Writer<W: AsyncWriter> : AsyncFlusher & AsyncResource
    init(output: W, leaveOpen: Bool = true)
    write(text: String, options: IOOptions = IOOptions()) -> Operation<Unit>
    writeRune(value: Rune, options: IOOptions = IOOptions()) -> Operation<Unit>
    writeLine(text: String, options: IOOptions = IOOptions()) -> Operation<Unit>
    conditional W <: AsyncWriteShutdown : AsyncWriteShutdown
```

### 6.2 Direct 具体类型完整声明

```text
class DirectBytesReader : DirectBufferedRead & DirectReaderAt & DirectSeekable &
    DirectSized
    init(source: ByteView)

class DirectMemoryStream : DirectBufferedRead & DirectByteWriter &
    DirectReaderAt & DirectWriterAt & DirectSeekable & DirectResizable
    init(capacity: Int64 = 0)
    static fromBytes(source: ByteView) -> DirectMemoryStream
    capacity -> Int64
    ensureCapacity(minimum: Int64) -> Unit
    toArray() -> Array<Byte>
    takeBytes() -> Array<Byte>
    clone() -> DirectMemoryStream

class DirectByteQueue : DirectBufferedRead & DirectByteWriter
    init(capacity: Int64 = 0)
    size -> Int64
    capacity -> Int64
    reserve(additional: Int64) -> Unit
    clear() -> Unit
    toArray() -> Array<Byte>
    takeBytes() -> Array<Byte>

class DirectBufferedReader<R: DirectReader> : DirectBufferedRead &
    DirectResource
    init(input: R, capacity: Int64 = 8192, leaveOpen: Bool = true)
    bufferedBytes -> Int64
    conditional R <: DirectSeekable : DirectSeekable
    conditional R <: DirectSized : DirectSized

class DirectBufferedWriter<W: DirectWriter> : DirectByteWriter & DirectFlusher &
    DirectResource
    init(output: W, capacity: Int64 = 8192, leaveOpen: Bool = true)
    bufferedBytes -> Int64
    conditional W <: DirectSeekable : DirectSeekable
    conditional W <: DirectSeekable & DirectSized : DirectSized
    conditional W <: DirectWriteShutdown : DirectWriteShutdown

class DirectChainReader<R: DirectReader> : DirectReader
    init(inputs: Array<R>)

class DirectLimitedReader<R: DirectReader> : DirectReader
    init(input: R, limit: Int64)
    remainingLimit -> Int64

class DirectUtf8Reader<R: DirectBufferedRead> : DirectResource
    init(input: R, leaveOpen: Bool = true)
    readRune(options: IOOptions = IOOptions()) -> Option<Rune>
    readLine(maxBytes: Int64, options: IOOptions = IOOptions()) ->
        Option<String>
    readUntil(delimiter: Rune, maxBytes: Int64, includeDelimiter: Bool = true,
        options: IOOptions = IOOptions()) -> Option<String>
    readToEnd(maxBytes: Int64, options: IOOptions = IOOptions()) -> String
    runes() -> DirectIterator<Rune>
    lines(maxBytes: Int64) -> DirectIterator<String>

class DirectUtf8Writer<W: DirectWriter> : DirectFlusher & DirectResource
    init(output: W, leaveOpen: Bool = true)
    write(text: String, options: IOOptions = IOOptions()) -> Unit
    writeRune(value: Rune, options: IOOptions = IOOptions()) -> Unit
    writeLine(text: String, options: IOOptions = IOOptions()) -> Unit
    conditional W <: DirectWriteShutdown : DirectWriteShutdown
```

### 6.3 内存介质

**功能** BytesReader 共享只读视图，MemoryStream 独占随机访问存储，ByteQueue 维护未消费 FIFO。三者均无
Resource，不要求关闭。内存动作可立即完成，不提交线程、任务或 I/O 线程池，两套前端复用同一存储算法，不为“转异步”再复制输入。

**参数与构造结果** BytesReader(source) 不复制输入，初始 position=0、length=source.size；
外部别名修改仍可见。MemoryStream(capacity) 初始 position=length=0；ByteQueue(capacity) 初始
size=0；两者 capacity 默认 0，必须非负。构造不做 I/O，零容量不分配后备字节区。

MemoryStream 的 fromBytes(source) 立即复制有效内容恰好一次，初始
position=0、length=capacity=source.size。与输入无别名；返回同模型 MemoryStream。构造与管理方法不接受
options。

| 成员 | 功能、参数与结果 | 失败／副作用、使用期与成本 |
| --- | --- | --- |
| MemoryStream.capacity | 当前分配容量 Int64，至少 length | 纯瞬时查询 O(1)，不报 Busy |
| MemoryStream.ensureCapacity(minimum) | 非负绝对容量下限，返回 Unit | 不改位置或长度；无增长 O(1)，增长几何扩容、复制有效数据一次；负值参数错，冲突 Busy |
| MemoryStream.toArray() | 全部有效内容快照，不是 position 后缀 | 一次 O(length) 复制，不改状态或失效视图；冲突 Busy |
| MemoryStream.takeBytes() | 返回全部有效内容，清空并令 position=length=capacity=0 | 连续时 O(1) 转交，必要时只整理一次；旧 peek 失效，可能与结果别名；冲突 Busy |
| MemoryStream.clone() | 独立副本，保留 position，容量仅需容纳 length | O(length) 一次复制，不复制闲置容量，不改源；冲突 Busy |
| ByteQueue.size/capacity | 未消费量／已分配容量，Int64 | 0≤size≤capacity；瞬时 O(1) 查询，无 Busy，不是 Sized.length |
| ByteQueue.reserve(additional) | 非负相对 size 的额外容量，返回 Unit | 判界 size+additional；0 不扩容，无增长 O(1)，增长把未消费的一至两段各复制一次；冲突 Busy |
| ByteQueue.clear() | size=0、head 复位，保留容量，返回 Unit | O(1)，不保证安全擦除，使旧视图失效；冲突 Busy |
| ByteQueue.toArray() | 按读取顺序复制未消费内容 | O(size) 一次快照，不改状态或失效视图；冲突 Busy |
| ByteQueue.takeBytes() | 返回未消费内容，size=capacity=0、head 复位 | 连续时 O(1) 转交，跨尾整理一次；旧视图失效且不保证与结果无别名；冲突 Busy |

**继承行为差异。** MemoryStream 读取 min(目的容量, 当前可用量)，写入成功接受全输入；write 推进共享 position，
writeAt 不推进。越尾 seek 不分配、不扩展，非空越尾写先补零间隙，空写不扩展；setLength 扩大补零、缩短不改 position，
之后扩大不暴露旧数据。常规写 O(n)，另计间隙清零与扩容。BytesReader 的长度固定，越尾 read=0、peek=空、consume 只接受 0。

ByteQueue 使用环形空间，read 一次返回 min(目的容量,size)，跨尾先尾后头，不人为停在环尾；peek 只暴露连续段。
write/writeByte 容量不足时几何增长并接受全部输入，读取消费复用头部，不逐字节搬移。空队列当次 read=0、peek=空，之后追加可再次读取，
不等待未来生产者，不提供输入结束信号。

**失败及进度** 负容量／minimum／additional 是同步 IllegalArgumentException；表示范围耗尽按第 4.7 节；
分配失败不包装为 IOException。数据动作遵循预取消及槽规则。纯内存复制、状态更新与成功结果不可分割地提交，
先停止则零进度不改状态，成功先提交则晚取消无效；复制耗时仍为 O(n)，不承诺固定长度的短临界段。

**并发与视图** 全实例单槽，含 At，不因内存媒介可立即完成而放开并发。纯计数查询不失效；toArray/clone 是读快照；
takeBytes/clear 与实际存储变更使旧 peek 失效。无增长的 ensureCapacity 和 reserve(0)、空读写不失效。外部修改
BytesReader 的共享来源须由调用方同步。

**规范示例** 两模型的 MemoryStream 从 abc 构造，seek(Begin(1)) 后写 X，内容
aXc、position=2、length=3。ByteQueue 先空读为 0，写 ab 后可读出 ab；构造不产生第二份“异步副本”。

### 6.4 BufferedReader

**功能** 用一批预读摊销下层读取，提供 BufferedRead。

**参数** input 为同模型 Reader；capacity 默认 8192 且 >0；leaveOpen 默认 true。**结果** 新包装器，
bufferedBytes 为当前未消费量，关闭后为 0。构造只分配一次 O(capacity) 缓冲，不做 I/O；8192 是初始设计值，非测量最优值。
**条件能力** R 有 Seekable 时提供 Seekable，有 Sized 时独立提供 Sized。

**读取选择** 先交付已有缓存，不凑满。缓存为空但有待报告错误 E 时先报告 E，本次不访问下层。只有 n=0 且无 E，
destination.size≥capacity 才直读调用方数组；其他请求只填充一批。

普通预读错误复用[同步 n/E 状态机](../interfaces.md#316-缓冲读取的待报告错误状态机)，但入口先经过第 5.1 节的槽与取消检查：

| 状态／填充结果 | peek／非空 read／readByte |
| --- | --- |
| n>0，无 E 或有 E | 交付已有数据，保留 E；peek 不消费 |
| n=0，有 E | 报原分类(0)，清 E，只报一次，不调用下层，不因目的大小改走直读 |
| 本次填充 k>0 后普通错误 | 保存数据与 E；peek 得视图，read 交付前缀，readByte 消费一个 |
| 本次填充 k=0 后普通错误 | 当次抛，逻辑 transferred=0，不设 E |
| 内部填充后 Cancelled/TimedOut | 保留已得 k 字节，当前调用抛原分类(0)，不交付、不设 E |
| 直读调用方数组后错误／取消／超时 | 当前调用直接报告有效前缀 k，不套缓存路径的 0 |

空 read 不报告、不清除 E；consume 不报告、不清除 E。新令牌下一次调用可正常交付取消填充留下的字节。缓存交付和成功结果提交在同一短临界段；
成功先锁存，晚取消不撤销交付；预取消在消费缓存前检查。

**位置** position=下层位置−未消费量；length 透传查询，不清缓存、不 seek。Current 基于逻辑位置；缓存内定位可只改游标。
缓存外按第 3.6 节委托定位仲裁：下层成功则丢缓存/E，并以同一次成功完成本层；下层失败则保留原缓存/E 和逻辑位置。
不允许子 seek 已提交成功而本层另报取消，也不在停止后查询位置来猜测缓存处置。输入 close 不倒退已发生的预读位置。

**失败及进度** 以逻辑交付量为当前 read/readByte 进度，peek 恒为 0。**并发与使用期** 公共方法持有本层槽到完成，独占下层方向；
视图按第 5.6 节。**成本** 缓存交付一次复制，peek 无复制，大块直读绕过重复缓存；最坏额外 O(capacity) 存储。

**规范示例** cap=8，peek 填充取得 5 后 Other，先暴露并消费这 5。下一次 read 无论目的为 1、8、9，都 Other(0)
且不调用底层。

### 6.5 BufferedWriter

**功能** 用固定本层缓冲接受小写入，并显式排空。

**参数** output 为同模型 Writer；capacity 默认 8192 且 >0；leaveOpen 默认 true。**结果** 新包装器，
bufferedBytes 是 pending 数，0≤pending≤capacity，关闭或写方向 Finished 后为 0。构造不写入，
O(capacity) 一次分配。

**路径** 旧 pending 先按需要向下提交，再选择小写复制或 source.size≥capacity 的大块直通。小写不为腾空间调用下层 flush；
单次失败只删除已接受前缀，余量留在本层，下一次不重放。为提交旧 pending 失败的新 write，其 transferred=0，旧提交量只在
causes。不在后台自主排空，没有隐藏的无限队列。

flush 循环完整提交 pending，之后下层有同模型 Flusher 才调用其 flush。当前 flush 的 transferred 只计本层提交量；
下层刷新量不相加。取消／超时同样保留后缀，单独 flush 失败不改变资源 Open。

**条件能力与位置** W 有 Seekable 才提供 Seekable；同时有 Seekable 与 Sized 才提供 Sized；有
WriteShutdown 才提供 WriteShutdown。position=下层位置+pending。pending=0 时 length=下层
length，否则 length=max(下层 length,下层 position+pending)。查询不 flush。

seek 先校验可静态判定的参数；Current 在 flush 前按逻辑位置转绝对 Begin；flush 成功后才定位。End 在成功 flush
后向下调用 End，不要求仅 Seekable 的 W 具备 Sized。目标定位遵循第 3.6 节仲裁，子 seek 成功后本层同样成功；
定位失败不改变调用边界的逻辑游标，但不撤销已完成的 flush 或由其引起的长度变化。
仅可提前判定的纯参数错误保证无状态变化；例如先排空一字节再发现 End(-2) 目标为负，最终报告 IllegalArgumentException，
已提交字节不撤销。

**失败及进度** write 只计新输入接受量；flush 只计本层下交量。**并发与使用期** 写槽贯穿整个公开方法，内部工作复用持有权，pending
到结算前不能归还池。**成本** 小写 O(n) 一次入缓冲复制；旧 pending 排空另计；大写绕过本层缓存。半关闭与 close 见第 8 节。

**规范示例** 物理 position=10、pending=3，查询得 13。flush 交出 2 后取消，pending=1；重试不再交那 2 字节。

### 6.6 ChainReader 与 LimitedReader

**功能** 分别按序串联来源，或限制从下层实际取得的字节总量。

**参数** Chain 的 inputs 为同模型 Reader 引用数组，允许空数组；构造复制引用数组，不复制流内容。Limited 的 input
为来源，limit 必须非负。**结果** 新 Reader；Limited.remainingLimit 是 Int64 瞬时计数，不是已知可读量。

Chain 只在正常非空 read 返回 0 后推进当前索引，永不回访；取消、超时、Busy 或其他失败不跳来源。空请求不推进。Limited
每次把下层请求缩至剩余限额，成功或带进度失败均只按逻辑已交付量扣减。达到 0 后对合法未取消非空请求给当前 EOF；不说明底层真的结束，不追回下层先前预读。

**失败及进度** 负 limit 同步参数错；各自传播本次进度，不自动重试。**并发与使用期** 本层方向单槽，不关闭成员或下层，独占相应方向。**成本**
Chain 无字节缓冲，一次 read 可跳过 k 个 EOF 来源；Limited O(1) 计数，无字节复制。

**规范示例** `BufferedReader(LimitedReader(raw,4))` 令累计实际读取量≤4，每次下层请求不超过当时
remainingLimit。短读时请求长度总和可以大于 4，不能据请求长度提前扣额度。反向嵌套只限制逻辑交付，不能阻止已有预读。

### 6.7 UTF-8 读取入口

**功能** 严格按 UTF-8 解码、分行或分隔读取，不提供文本 seek/position/length。

构造 input 必须为同模型 BufferedRead，leaveOpen 默认 true，不读取。最多四字节跨块暂存，不再建一层字节缓存。拒绝非法
UTF-8、过长编码、非法标量及真正 EOF 的截断 rune，保留 NUL 与 BOM（U+FEFF），不自动猜编码或替换坏字符。

| 入口 | 参数、结果与行为 | 失败进度、成本与规范示例 |
| --- | --- | --- |
| readRune | options；Some(Rune) 或初始 EOF 的 None；短块继续拼完整 rune | O(1..4 字节)；消费两字节后真 EOF 报 InvalidData(2)，管道暂空则等待 |
| readLine | 必填 maxBytes、options；`Option<String>`，去一次 LF、CRLF 或裸 CR | O(行字节数)；a\\r\\nb\\nc\\r 得 a、b、c、None；末换行不多造空行 |
| readUntil | delimiter 为 Rune，必填 maxBytes，includeDelimiter 默认 true，options；消费分隔符，返回 `Option<String>` | O(消费量)；分隔符在首位且不包含时可在限额 0 得 Some(空串)；只有初始 EOF 才 None |
| readToEnd | 必填 maxBytes、options；返回 String，零限额仍查 EOF | O(消费量)；超限不返回部分文本，最多消费第一枚令结果越界的完整 rune |

**限额** 所有文本 maxBytes 在任何来源操作前检查 `0≤maxBytes≤min(Int64.Max,StringMaxBytes)`，
StringMaxBytes 由所选 SDK 基线核实；不静默钳制。参数错误不消费也不 Faulted。readLine 的限额统计返回内容，不含去掉的行尾；
readUntil 是否计分隔符取决于 includeDelimiter。正常 EOF 前已有内容返回 Some，即使无分隔符；空行是 Some(空串)，
不同于 None。

CR 后检查下一字节，仅 LF 被继续消费；非 LF 留下。裸 CR 在当前块末尾可挂起以区分 CRLF 与裸 CR。格式错误先于完整 rune 的限额判定；
超限最多多消费一枚完整 rune。表示计数将溢出时仍先缩请求，不为解码或限额探测执行不可表示的额外消费。

**失败及进度** transferred 统计当前调用已逻辑消费的源字节，含被去掉的行尾，不含仅预读进下层缓存而未消费的字节；失败不返回部分 String。
格式、限额、实际 I/O 错误按第 6.10 节 Faulted。**并发与使用期** 所有文本读共用本层读槽，保持下层 peek 独占到 consume；
临时编码区到最终完成才可复用。

**规范示例** 输入 abc 后四字节 rune、上限 3，文本 readToEnd 为 LimitExceeded(7)；字节工具只多探测一字节，为
LimitExceeded(4)。

### 6.8 迭代入口

**功能** 在同一个文本读取位置迭代，不生成快照，不拥有或自动关闭来源。

| 成员 | Async 实际返回 | Direct 实际返回 | 执行与参数 |
| --- | --- | --- | --- |
| runes() | `AsyncIterator<Rune>` | `DirectIterator<Rune>` | 立即构造，不读取、不返回 Operation |
| lines(maxBytes: Int64) | `AsyncIterator<String>` | `DirectIterator<String>` | 立即构造，验证每行限额，不读取 |
| next(options: IOOptions = IOOptions()) | `Operation<Option<T>>` | `Option<T>` | 真正读取，可挂起；具体声明见第 3 节 |

**结果与失败** 首次正常 None 后迭代器永久结束；取消／超时不是结束，零消费可用新 token 重试，有消费则后续文本 Faulted。结束后
next 无新 I/O，仍遵循所属对象的生命周期检查。**并发与成本** next 不与其他文本读取交错，成本等于 readRune/readLine，
runes/lines 本身 O(1) 状态构造。两种迭代器都不是现有同步 Iterator。

**规范示例** 旧 lines 迭代器已 None 后向 ByteQueue 追加数据，旧迭代器仍 None；新遍历须重新调用 lines。

### 6.9 UTF-8 写入入口

**功能** 完整提交字符串或字符编码，固定 LF 输出，无内部跨调用字节 pending。

构造 output 为同模型 Writer，leaveOpen 默认 true，不写入。正文通过 ByteView(text) 访问已有 UTF-8，不先
toArray；writeRune 使用每实例至多四字节暂存，不为每个 rune 分配数组。具备 WriteShutdown 的下层使本层条件提供同模型
WriteShutdown。

| 入口 | 参数与结果 | 行为、失败进度与成本 |
| --- | --- | --- |
| write | text: String、options；Unit | 完整写，不返回短字符计数；O(编码字节数)，失败计已接受编码前缀 |
| writeRune | value: Rune、options；Unit | 完整提交 1..4 字节；可在 rune 中间失败，不伪称字符原子性 |
| writeLine | text: String、options；Unit | 分别提交正文和 LF，共用选项、deadline 与累计进度，不拼接复制、不自动 flush |

**并发与使用期** 共用写槽，从整次文本调用开始到结束独占下层写方向；内部编码区完成前保活且不可复用。**继承 flush** 有同模型 Flusher
的下层才传播；本层无 pending，顶层 transferred=0，下层进度只留 causes。Faulted 下仍允许
flush/close/abort，不重放失败文本，不解除 Faulted。

**规范示例** writeLine(ab) 正文 2 字节成功，LF 提交前取消，结果 Cancelled(2)，进入 Faulted；不能重新写整行。

### 6.10 文本 Faulted

格式、限额或实际 I/O 失败真正抛至文本层时，首次报原 kind，随后新文本调用 Faulted(0)，原异常保留在 causes。下层只保留普通预读错误
E 而尚未抛出时，不提前 Faulted。

Cancelled/TimedOut 单列：本次逻辑 transferred=0 时不进入 Faulted，可换新 token 重试；
消费／接受任意字节后则抛原类别并 Faulted，后续新文本调用不保存隐藏半行恢复状态。仅下层预读不算文本消费。为旧下层 pending
排空的进度不算本次文本输入；取消的 flush 顶层为 0，依此不新增 Faulted。普通 flush 的实际 I/O 失败仍使写者 Faulted。

入口 Busy(0) 是未接纳，不是执行中的文本失败，不新增 Faulted；参数错误也不新增 Faulted。资源 Closed 优先于 Faulted。
迭代器仍受这一状态约束；需要恢复部分文本时使用字节层，不把取消当 EOF。

**规范示例** readLine 在下层缓存预读了 a 但尚未消费就取消，为 Cancelled(0)；已经消费 a 再取消，为 Cancelled(1)，
下次 readLine 为 Faulted(0)。

## 7. 固定容量管道

### 7.1 工厂与端点完整声明

```text
pipeAsync(capacity: Int64) -> (AsyncPipeReader, AsyncPipeWriter)
pipeDirect(capacity: Int64) -> (DirectPipeReader, DirectPipeWriter)
pipeDirectOnClock(capacity: Int64, clock: Clock) -> (DirectPipeReader, DirectPipeWriter)

class AsyncPipeReader : AsyncBufferedRead & AsyncResource

class AsyncPipeWriter : AsyncByteWriter & AsyncFlusher & AsyncWriteShutdown &
    AsyncResource

class DirectPipeReader : DirectBufferedRead & DirectResource

class DirectPipeWriter : DirectByteWriter & DirectFlusher & DirectWriteShutdown
    & DirectResource
```

**功能** 连接两个独立所有者的生产／消费方向，提供真实背压。

工厂立即创建共享的固定容量环形字节区及一对端点，不做外部 I/O，不返回 Operation。没有无界默认形式、grow/reserve 或
DropNewest/DropOldest。

`pipeDirect`、`pipeAsync` 不接收替代时钟；这两种工厂的一对端点共享系统单调时钟。显式 `pipeDirectOnClock`
 绑定给定的同一个 `Clock`，截止时刻须属于该域。两种 Direct 工厂共享相同的字节、背压、槽和退役规则。
绑定时钟不在管道或结果锁内调用：准入和有期限的在途动作分别用当前状态代次下的门外样本裁决到期，到期等值也失败，不依赖已经收到唤醒。
尚不可推进的在途动作不共享前一个动作的样本。字节提交仍在管道锁内与原始停止仲裁；已提交的交付不因迟到的唤醒回滚。

> **注意**
>
> 容量上限只约束管道自身有效负载，不包括调用方数组、任务状态、内核缓冲、读者快照或旧视图保活的存储。
>
> 队列读空并永久结束写入，或未读字节被丢弃后，管道释放自身的底层字节区引用；仍有效的 `peek` 视图不被清零或复用。

**参数** capacity 必填且 >0。**结果** 同模型的一对端点；读端没有 Writer/Flusher，写端没有
Reader/BufferedRead。**失败及进度** capacity≤0 同步 IllegalArgumentException，分配失败不包装
IOException，未发生传输。**并发与成本** O(capacity) 一次字节区分配，0≤size≤capacity，索引和计数用受检算术。
一个读与一个写可并行；同端第二个在途操作 Busy，不内部排队。

**规范示例** capacity=4，接受 abcd 后 write(e) 等待；读出 ab 后接受 e，未读 cde，容量仍为 4。

### 7.2 read、peek、readByte 与 consume

**行为** 队列为空且写端仍开放，非空 read 和 readByte 挂起，peek 总是等待。空 read 按第 5.1 节立即 0。
写端正常结束且队列耗尽，read=0、peek=空、readByte=None；异常结束则非空 read、peek、readByte 为 BrokenPipe。
不能把暂空或异常结束当 EOF。

read 一次复制 min(destination.size,size)，跨尾先尾后头，不因环尾人为提前短读。peek 暴露当前连续段，不搬移剩余内容；
consume 释放空间并唤醒写者，跨尾分两次获取。没有 examined 游标；消费后再 peek，需要保留扫描内容的解析器自行维护有界状态，
不能等待已有视图自动变大。

**失败及进度** 同第 5 节入口优先级。read/readByte 的复制、head/size 推进与成功结果提交处于同一短临界段：停止先胜出则 0
且不改队列，成功先提交则返回 k，晚取消无效。peek 不推进队列，异常 transferred=0。写端 abort 胜出时未提交的待决
read/peek/readByte 为 BrokenPipe(0)，不交付已丢弃队列。

consume 是立即争读槽动作，不创建 Operation。count<0 先参数错误；本端 Closed 先于 count=0；正数槽冲突 Busy。
取得槽后对端异常先于暴露范围校验，报 BrokenPipe(0)。检查、消费和队列重置在同一不挂起临界区排序，先消费则完整生效，先终结则按
Closed/BrokenPipe 拒绝，不得负 size、重复推进或误报范围错误。

**使用期与成本** 读出 O(k) 一次复制；peek/consume O(1) 可省去读出复制。调用方从发起 peek 至完成使用／消费独占读端；
生产者只写空闲区，不覆盖未消费视图。对端异常重置逻辑队列，但已发布视图按第 5.6 节保持内容，直到读侧自己的失效动作。
新 read/peek/readByte 按对端终态失败；已完成 peek 的首次检查不依赖 isClosed 查询，也不要求抢先 toArray。

**规范示例** capacity=4 的队列物理跨尾包含 cde，read(长度3) 得全部 cde；peek 可以先得 cd，consume(2) 后再
peek 得 e。

### 7.3 write、writeByte 与 flush

**行为** 有空间时 write 接受 min(source.size,空闲量)，一次入环复制后正数短成功；满时不接受新字节，保持等待。writeByte
同规则但只涉及一字节，不分配单元素数组。复制、尾索引/size 推进和成功结果提交在同一短临界段；先停止则零进度不改队列，先成功则晚取消不改结果。

数据先提交到环中再唤醒对端，登记等待与条件检查须原子排序，防止丢唤醒；不忙轮询、不重入执行用户续体。公共 write 不能因为尚未就绪而返回 0。
这里的原子内存动作不意味着所有原生驱动取消都零进度，原生请求仍可能报告非零晚完成量。

flush 的成功写入已对读端可见，不等待读者消费，不改容量或终态；它仍共用写槽、检查 options，方向 Finished 时无操作。写端没有额外
pending。

**失败及进度** 读端已放弃时新非空写在经过槽与取消检查后 BrokenPipe(0)，本端先关闭则 Closed(0)。等待的单次 write
被读端放弃终止时 BrokenPipe(0)；上层 writeAll 仍计此前成功接受量，不追溯撤销。**使用期与成本** 等待期间 source
保活且不得修改；完成后管道不再引用 source，已接受部分复制一次入环。

**规范示例** 队列满、write(e) 在途时 flush 和 shutdownWrite 均 Busy(0)；read 释放空间后旧写可以完成。

**显式消费屏障。** `DirectPipeWriter.queuedBytes: Int64` 返回读端当前未消费的字节数；清空队列同样可得到 0，不能作消费凭证。
`DirectPipeWriter.awaitConsumed(options!: IOOptions = IOOptions()): Unit` 占用同一写槽，等待读端实际消费准入时已发布的字节。
`peek` 不消费。正常 `shutdownWrite` 后仍可调用；本端已关闭返回 `Closed(0)`，读端丢弃未读数据返回 `BrokenPipe(0)`。
空前缀无需对端动作。停止先于最后一次消费时返回相应停止原因，且该等待不删除数据；最后一次消费先完成时，后续停止或关闭不能改写该决定。
等待连同停止登记退役后才向调用者返回。它不改变普通 `flush`，也不保证下游网络已传输。

### 7.4 端点终结

shutdownWrite 采用普通写槽接纳，已有写在途则 Busy，不等待已有写；接纳后没有在途写，将写方向置 Finished、对端标正常结束，
保留队列供读尽。它不释放写端资源，isClosed=false。

写端 close 先进入 Closing，拒绝新写，请求旧在途写以 Closed 停止，等结算后提交正常对端终态并保留队列。它不同于
shutdownWrite 的 Busy 接纳方式。两条路径正常结束后读尽才 EOF。

写端 abort 若在正常结束提交前胜出，则异常结束并废弃逻辑队列，解除尚未成功提交的待决 read/peek/readByte 为 BrokenPipe(0)，
后续非空读仍 BrokenPipe。已经成功发布的 peek 仍保持内容，不因此允许继续消费；不得通过擦除或池化复用破坏其使用期。
若正常结束已提交，后到 abort 只释放自身，不能改写对端终态或丢弃已承诺读尽的数据。正常／异常终态只选一次，
读动作成功提交先于异常时其已交付结果不改写。

读端 close/abort 表示放弃消费：停止本端读、丢弃队列，让等待及后续非空写 BrokenPipe。本端已关闭后新数据调用先 Closed。读端放弃后，
写端 close/shutdownWrite 仍可结束自身，不为已成功接受后被放弃的字节追溯报错。

对端标志独立于本端资源状态：对端终止、本端仍 Open 且 isClosed=false 合法，所有者仍须 close/abort。
本端资源终结与对端标志均在同一核心排序。写端单独终结不撤销已发布视图；两端关闭后读端自己的失效动作已发生，
共享存储可释放，旧视图仅保活内存，不再保证内容。不能把“逻辑队列已废弃”直接实现为提前复用仍受保证的字节区。

**规范示例** 已正常 shutdownWrite 并有 ab 未读，再 abort 写端，读者仍依次得到 ab、EOF；若先 abort，则 ab 丢弃，
读者 BrokenPipe，不是 EOF。

### 7.5 与 ByteQueue 的边界

Async/DirectByteQueue 暂空时返回当前 EOF，可增长且可稍后追加再读；pipe 暂空等待、固定容量、可正常结束或异常终结。二者不能互换。
pipe 没有每字节搬移或重复扩容；其硬容量不限制读者保存独立快照的总内存。

## 8. flush、半关闭与资源终结

### 8.1 两套独立状态

有资源对象采用 Open → Closing/Aborting → Closed；写方向采用 Open → Finishing → Finished。
Faulted 是文本接收新文本的独立状态，对端正常／异常结束也是独立标志，都不能代替资源主状态。

isClosed 仅在资源整体 Closed 后 true。Closing/Aborting 已拒绝新数据调用，即使 isClosed 仍 false。
Finished 仅禁止写方向，单方向管道写端也仍须 close/abort 释放所有权。

单独 flush 不改资源 Open，失败／取消保留未提交后缀，可重试；但不可恢复的真实下层错误仍按其实际 Faulted/Closed 契约处理。
需要保留可重试 pending，先显式 flush，处理失败后再 close。close/abort 完成后不提供 pending 恢复，没有
finalizer 隐式 flush 保证。

### 8.2 shutdownWrite 的接纳与结算

普通入口检查和写槽适用：预取消或过期在接纳前分别失败，状态仍 Open；同方向在途操作 Busy(0)，不等待其完成。接纳后进入 Finishing，
先尝试提交已接受数据再结束写方向，不关闭读方向。

执行中失败／取消仍须终结本层方向，丢弃本层无法提交的余量，最终 Finished，不重新开放写方向。顶层 transferred=0，排空进度在 causes，
副作用不回滚。失败只保证本层 Finished，不保证下层已半关闭或对端已见 EOF。

包装器本层排空成功后，向具有同模型 WriteShutdown 的下层传递同一 IOOptions，并在热启动前继承第 2.5 节的停止上下文。
停止已锁存则不再发起下层排空；不能丢掉停止状态，另启无截止时间的排空来“保证 EOF”。之后仍须按所有权 close/abort。

Finished 后：

- write/writeByte/writeAt/setLength（若具备）都 Closed(0)，包含空写。
- flush、重复 shutdownWrite 无操作，不重新排空或发送结束信号；资源级 Closed 优先，仍按已关闭对象处理。
- 写侧 bufferedBytes=0，isClosed=false。
- read/readAt、position/length 查询、seek（若具备）仍可执行，按能力、槽与下层实际结果处理；移动游标不重新开放写入。

资源 close/abort 与 Finishing 竞争时，资源级终结接管收尾。shutdownWrite 按同一原因锁存规则结算，不再释放一次下层；
正常结束与异常结束的提交竞争仍按第 7 节。

### 8.3 close 的政策

close 的 options **只限制排空，不限制进入 Closing 和释放**。预取消／过期也接纳关闭，跳过排空，按所有权完成释放，最后 Closed，
再报 Cancelled/TimedOut(0)；两者同时满足先显式取消。

正常首次接纳后立即进入 Closing，按序：

1. 拒绝新数据调用，请求本层在途操作以 Closed 停止。
2. 等待本层发起的原请求退役，结算其自己的结果，不等用户 await。
3. 本层有可排空输出，且首次 close 的选项和继承停止上下文均允许时，尝试输出 flush。中途停止或首次排空失败后，不再继续任何层的排空。
4. 不论前面是否失败，都释放本层并按所有权收尾下层；最后清空缓存/pending，进入 Closed。
5. 全部收尾完成后才发布本次最终值或异常。

取消和 deadline 不能跳过释放，不可中断操作仍须等到安全结算。在途操作的进度属于它们自己的结果，不能记进 close。close 顶层
transferred 始终为 0；flush、下层释放错误按发生顺序保留在 causes。

无用户态待排空数据的原始 TCP／OS pipe 不做第 3 步，也不把全关闭隐式改为 `shutdownWrite`；本端必要释放仍须完成。
其装配与终结路径见 [Provider §3.1–3.4](../../oros/provider.md#31-取得扩展面)。

**失败类别的取舍。** 第 5.2 节的“首次锁存者决定类别”只在 **`IOException` 类失败之间**成立；程序错误与分配失败不进入该锁存：

| 情形 | 调用方观察到什么 |
| --- | --- |
| 只有 `IOException` 类失败 | 首个原因决定顶层 `kind`，`transferred=0`，`causes` 按发生顺序保留全部 `IOException`（含停止原因） |
| 只有程序错误／分配失败 | 必要释放执行完后抛首个此类原始异常，不携带 `kind`／`transferred`，也不进入 `causes` |
| 两类混合（任一先后顺序） | **程序错误优先**：抛该原始异常；已锁存的 `IOException` 不再作为顶层结果，也不附在其 `causes` 上 |
| 多个程序错误 | 抛首个，后续不覆盖、不聚合 |

理由与同步第 4.5 节一致：编程错误必须被修复而非按 I/O 重试，塞进 `IOException` 会让“关闭是否失败于 I/O”不可判定。
代价是混序下 `IOException` 的细节丢失，调用方需修复程序错误后重新观察。无论走哪一行，本层仍进入 Closed、资源仍只释放一次，
后到的错误、取消或 abort 都不能把已完成的释放改回未释放。

关闭期间的清理阶段需要宿主保护：停止可禁止排空，不能留下借用或拥有资源再展开调用栈。向所拥有下层 close 仍传同一 options，
但在热启动之前必须同时继承禁止排空状态；预取消 token、deadline、局部 requestCancel 和宿主取消都适用，不得先调用再补取消。

### 8.4 abort 的政策

AsyncResource.abort() 返回 `Operation<Unit>`，DirectResource.abort() 返回 Unit 且可挂起。
无 IOOptions、不可取消、无截止时间；其 Operation.requestCancel 无操作，宿主任务取消也不能跳过正在执行的 abort。

abort 进入 Aborting，跳过 pending 排空，停止在途操作，等其最终进度与借用结算后丢缓存，再按所有权释放下层。可能等待不可中断后端，
不是立即完成捷径。abort 的顶层 transferred=0，清理错误按首次分类及发生顺序报告。

### 8.5 重入与竞争

| 事件 | 结果与责任 |
| --- | --- |
| Closing 中再次 close | 观察同一次收尾的最终结果；后续 options 不改变首次政策 |
| Closing 中 abort | 升级 Aborting 并停止排空；原 close 尚无失败原因则锁存 Cancelled(0)，已有原因则保留 |
| Aborting 中再次 abort | 参加同一次清理，不重复释放 |
| Aborting 中 close | 等待已进行的终结；不重新排空，观察该终结的结果 |
| abort 参与升级 | 返回其参与清理得到的结果，不把旧 close 的排空失败当作自己的传输进度 |
| 已 Closed 后 close/abort | 成功无操作，不重放旧错误；重复观察旧 Operation 仍得其原结果 |

全部终结只释放一次。关闭的多个等待者可以观察同一最终异常，不能因为一个等待者取消而提前展开其仍借用的存储。成功先提交后，晚到取消无效。

### 8.6 包装器所有权

默认 leaveOpen=true，仅结束本层。不能用关闭／abort 借用下层来强停本层请求；先等待本层发起的下层操作结算，再丢缓存。
输入关闭不把物理游标倒退至逻辑位置。

leaveOpen=false 且下层具备同模型 Resource：

- 正常 close 调下层 close，传递首次原 IOOptions，并在启动前继承内部停止上下文；禁止排空时仍完成释放。
- abort 调下层 abort，不用 close 代替 abort 重新排空。
- Closing 升级 Aborting 时，向正在关闭的自有下层传播 abort。

下层无 Resource 则只结束本层；包装器独占方向的规则仍成立。Faulted 文本对象执行相同收尾，Faulted 不成为省略 flush、close
或 abort 的理由。

### 8.7 对端状态与本端资源

正常写方向终结保留已接受数据，读尽才 EOF。异常写方向终结或读端放弃使对应方向 BrokenPipe；不自动把本端 isClosed 改为 true。
管道读端放弃后，写端 close/shutdownWrite 仍能终结自身，不对已经接受后丢弃的字节追溯报错。对端终态只在第 5.1 节最后阶段检查；本端
Closed、空请求、Busy、预取消／超时的优先级不变。

## 9. 能力与立即成员矩阵

✓ 为无条件提供，— 为不提供，条件单元写出必要约束。矩阵包含继承能力；每张表的列名都使用本模型前缀，其后缀依次为
Reader、Writer、ByteWriter、Flusher、Seekable、Sized、Resizable、ReaderAt、WriterAt、
BufferedRead、WriteShutdown、Resource。

### 9.1 Async 载体与包装器

| 类型 | Reader | Writer | ByteWriter | Flusher | Seekable | Sized | Resizable | ReaderAt | WriterAt | BufferedRead | WriteShutdown | Resource |
| --- | :-: | :-: | :-: | :-: | --- | --- | :-: | :-: | :-: | :-: | --- | :-: |
| AsyncBytesReader | ✓ | — | — | — | ✓ | ✓ | — | ✓ | — | ✓ | — | — |
| AsyncMemoryStream | ✓ | ✓ | ✓ | — | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | — | — |
| AsyncByteQueue | ✓ | ✓ | ✓ | — | — | — | — | — | — | ✓ | — | — |
| AsyncBufferedReader | ✓ | — | — | — | R <: AsyncSeekable | R <: AsyncSized | — | — | — | ✓ | — | ✓ |
| AsyncBufferedWriter | — | ✓ | ✓ | ✓ | W <: AsyncSeekable | W <: AsyncSeekable & AsyncSized | — | — | — | — | W <: AsyncWriteShutdown | ✓ |
| AsyncChainReader | ✓ | — | — | — | — | — | — | — | — | — | — | — |
| AsyncLimitedReader | ✓ | — | — | — | — | — | — | — | — | — | — | — |
| AsyncUtf8Reader | — | — | — | — | — | — | — | — | — | — | — | ✓ |
| AsyncUtf8Writer | — | — | — | ✓ | — | — | — | — | — | — | W <: AsyncWriteShutdown | ✓ |
| AsyncPipeReader | ✓ | — | — | — | — | — | — | — | — | ✓ | — | ✓ |
| AsyncPipeWriter | — | ✓ | ✓ | ✓ | — | — | — | — | — | — | ✓ | ✓ |

### 9.2 Direct 载体与包装器

| 类型 | Reader | Writer | ByteWriter | Flusher | Seekable | Sized | Resizable | ReaderAt | WriterAt | BufferedRead | WriteShutdown | Resource |
| --- | :-: | :-: | :-: | :-: | --- | --- | :-: | :-: | :-: | :-: | --- | :-: |
| DirectBytesReader | ✓ | — | — | — | ✓ | ✓ | — | ✓ | — | ✓ | — | — |
| DirectMemoryStream | ✓ | ✓ | ✓ | — | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | — | — |
| DirectByteQueue | ✓ | ✓ | ✓ | — | — | — | — | — | — | ✓ | — | — |
| DirectBufferedReader | ✓ | — | — | — | R <: DirectSeekable | R <: DirectSized | — | — | — | ✓ | — | ✓ |
| DirectBufferedWriter | — | ✓ | ✓ | ✓ | W <: DirectSeekable | W <: DirectSeekable & DirectSized | — | — | — | — | W <: DirectWriteShutdown | ✓ |
| DirectChainReader | ✓ | — | — | — | — | — | — | — | — | — | — | — |
| DirectLimitedReader | ✓ | — | — | — | — | — | — | — | — | — | — | — |
| DirectUtf8Reader | — | — | — | — | — | — | — | — | — | — | — | ✓ |
| DirectUtf8Writer | — | — | — | ✓ | — | — | — | — | — | — | W <: DirectWriteShutdown | ✓ |
| DirectPipeReader | ✓ | — | — | — | — | — | — | — | — | ✓ | — | ✓ |
| DirectPipeWriter | — | ✓ | ✓ | ✓ | — | — | — | — | — | — | ✓ | ✓ |

Resource 列的 Async close/abort 均为 `Operation<Unit>`，Direct 两者均可能挂起。PipeWriter 的
Flusher 表示已接受字节对读端可见，不等待读者消费；文件不提供 WriteShutdown。Utf8Writer.write(String) 不是字节
Writer.write(ByteView)，不能因此在 Writer 列勾选。

### 9.3 立即成员

| 两模型的成员 | 结果 | options／Operation | 冲突与作用 |
| --- | --- | --- | --- |
| 构造器、MemoryStream.fromBytes、pipe 工厂 | 新实例／端点 | 无 | 不对已有实例争槽，不做外部 I/O |
| BufferedRead.consume | Unit | 无 | 正数争读槽，Busy 同步抛；0 仍先检查 Closed |
| Resource.isClosed | Bool | 无 | 瞬时查询，不 Busy |
| size/capacity/bufferedBytes/remainingLimit | Int64 | 无 | 瞬时查询，不 Busy，不触发 I/O |
| ensureCapacity/reserve/clear | Unit | 无 | 与在途数据操作互斥，冲突 Busy |
| toArray/takeBytes | `Array<Byte>` | 无 | 与在途数据操作互斥，快照／转移 |
| MemoryStream.clone | 同模型 MemoryStream | 无 | 与在途数据操作互斥，一次复制 |
| Utf8Reader.runes/lines | 同模型 Iterator | 无 | 不读取，next 才可挂起 |

abort 不在立即成员表；position/length 也不在本表，它们可能查询后端，必须使用第 3 节的等待方法。
