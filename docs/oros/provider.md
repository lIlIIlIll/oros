# Oros 宿主与 Provider 接入规范

> 设计规范（冻结输入）。本文是**跨包 provider 接入面**的唯一规范来源。`P2-03` 的 Linux POSIX 流资格及 R1／R2 已按历史证据签收；本页定义语义义务与契约形状，不代替当前源码的重新验收。
> 可编译入口以源码和 [API 手册](api.md) 为准。

入口：[全库设计](design.md)、[包边界](packages.md)、[平台依据](platform.md)、[共享基础契约](foundations.md)、
[同步 I/O](../oros-io/design.md)、[异步 I/O](../oros-io/async/design.md)、[Native Engine](native-io.md)。

## 1. 定位

[异步接入责任](../oros-io/async/interfaces.md#27-提供者与宿主接入责任)列出 provider **必须做到什么**；
本文规定 provider **通过哪些公共能力做到**。前者是合规条件，后者是可调用协议，二者不可互相替代。

服务的对象是**实现方**，不是业务调用方：`oros.fs`、`oros.net`、`oros.process`、`oros.term`、`oros.io.native`
以及第三方后端都只依赖本文的公共面接入，不访问兄弟包 `internal`。

本文不新增业务 API。`Reader`／`Writer`／`Operation`／`IOOptions` 的形状、入口次序、错误分类都不因此改变；
本文只在它们之下补一层 provider 契约。

**不解决的问题。** 本文不定义事件循环、线程池配置、`sendfile`、零拷贝或回调式用户 API；也不把任意标准 `Future`
变成合规宿主。它只让“一个独立包只依赖公共接口即可实现 Oros 行为契约”这件事成立。

## 2. 三层可见性

| 层 | 内容 | 谁能用 |
| --- | --- | --- |
| 业务 API | `Reader`／`Writer`／`Operation`／`IOOptions`／错误类型 | 所有调用方 |
| **扩展面**（本文） | 接入句柄、停止登记、完成发布、时钟端口、定位仲裁 | 实现 Oros 能力的包与第三方 provider；不面向业务代码 |
| 包内实现细节 | 具体状态的字段布局、队列、缓冲策略 | 仅所属包 |

扩展面**设计为公开且稳定**：设计目标是它可被外部包实现与调用，不承诺面向业务调用方的手感，也不因业务 API 演进被连带重命名。
判据是“能否只靠这一层写出一个合规 provider”，而不是“业务者是否需要知道它”。

**“稳定”目前是设计要求，不是已兑现的承诺。** 文件原型已有收窄范围的证据，流扩展面仍待实现和验证；
第 [14](#14-与既有文档的关系) 节记录的仍然有效。因此第三方 provider 的正确做法是：按本文设计接入、
**不把本文当作已冻结的签名基线**去发布依赖。稳定性只有在实现与验证之后才会成为承诺。

`internal` 不提供跨包可见性。任何“先让 `oros.fs` 读 `oros.io` 内部字段，以后再收口”的路线都不被接受，
因为收口时公开面已经与实现耦合。

## 3. 契约形状

以下声明使用与[异步接口](../oros-io/async/interfaces.md)一致的 `text` 记法：只给形状与义务，不给函数体。
`oros.io` 提供实现，provider 只依赖这些类型。

### 3.1 取得扩展面

`bindFile` 装配已取得、独占游标的叶子文件；`bindStream` 装配已取得并由装配方独占拥有的流端点。装配入口确定资源种类，不从操作位集反推种类，也不另传 kind。尚未取得描述符的只读文件和仅拥有目录租约的终结绑定使用 [D-033](../../DECISIONS.md#d-033描述符相对获取使用既有文件-provider-的普通仲裁) 的专用 File 接入。
`oros.io` 返回绑定到同一资源状态的 Async／Direct 外观。这里不定义 Datagram、TTY、DNS 或进程资源的装配入口。

```text
// 由 oros.io 实现；一实例拥有一套共享账本
ProviderEngine
    init(limits: EngineLimits, clock: Clock)
    func bindFile(binding: ProviderBinding, capabilities: CapabilitySet): FileViews
    func bindOpeningFile(binding: ProviderBinding, capabilities: CapabilitySet): ProviderFileOpening
    func bindFileTerminal(binding: ProviderBinding): ProviderFileTerminal
    func bindStream(binding: ProviderBinding, capabilities: CapabilitySet): StreamViews
    func stopAdmission(): Unit
    func shutdown(): Unit

struct EngineLimits
    ordinaryNativeBytes: Int64
    ordinaryCompletions: Int64
    maxBindings: Int64  // 也是可预留的单资源终态槽数

struct FileViews
    async: AsyncReader & AsyncWriter & AsyncReaderAt & AsyncWriterAt
           & AsyncSeekable & AsyncSized & AsyncFlusher & AsyncResource
    direct: DirectReader & DirectWriter & DirectReaderAt & DirectWriterAt
            & DirectSeekable & DirectSized & DirectFlusher & DirectResource

struct StreamViews
    async: AsyncStream
    direct: DirectStream

AsyncStream : AsyncResource
    reader: Option<AsyncReader>
    writer: Option<AsyncStreamWriter>

DirectStream : DirectResource
    reader: Option<DirectReader>
    writer: Option<DirectStreamWriter>

interface AsyncStreamWriter : AsyncWriter & AsyncWriteShutdown
interface DirectStreamWriter : DirectWriter & DirectWriteShutdown

interface ProviderBinding
    func attach(host: ProviderHost): AttachedProvider

struct CapabilitySet
    operations: UInt64
    maxPayloadBytes: Int64
    maxNativeBytes: Int64
    static FileOperations: UInt64
    static StreamReadOperations: UInt64
    static StreamWriteOperations: UInt64
    static StreamDuplexOperations: UInt64

interface AttachedProvider
    func invoke(admitted: AdmittedRequest): Unit
    func shutdown(): Unit
```

host 从发起调用的资源实例选定 `AttachedProvider`，先在该资源上完成接纳记账，再调用其 `invoke`。
Async、Direct 和同一资源的别名共用绑定与操作槽。混合装配的文件和流由同一个 `ProviderEngine` 统一记账，
原生执行器、队列和通知设施可以独立；每次 `invoke` 只访问接收者持有的资源，不从请求或凭据反推原生句柄。
Linux 组合入口遵守 [Native I/O §1.1](native-io.md#11-linux-混合装配)。

`invoke` 返回 `Unit`，只表示分发入口已退出。同步与晚到完成都经 `publish`，适用同一套退役和可见性规则。

`bindOpeningFile` 要求 `attach` 返回 `AttachedOpeningFile`，只接受顺序读与关闭的位集 `StreamReadOperations`，资源仍是 **File**。`ProviderFileOpening.open(options:)` 在校验时钟域和作用域后认领一次获取，`invokeOpen(admission, context, nativeBytes)` 使用原普通槽、完成数和 native 字节预算。其完成的传输量为零，结果值是捕获的非负长度；适配器委托后须由同一权威退役，成功返回才交付 `ProviderReadOnlyFile`。获取失败须汇合原有终结，清理失败不得改写获取结果。

`bindFileTerminal` 预留 File 的唯一终结，不公开数据操作、不占普通槽；`ProviderFileTerminal.admitsDependents()` 在宿主终结入场时即观察到封存，早于物理关闭。利用该结果获取跨绑定租约时，provider 须持有自身封存原生句柄的同一把锁，直到取得租约。`Close` 和实际解绑均完成后，宿主才能释放绑定额度。两个入口都不增加通用 `OperationRequest.Open`。
可捕获的分发失败由 provider 在入口内收拢，不从 `invoke` 向 host 抛出。

调用方提供 adapter 及不可变的 `CapabilitySet`。host 在预留绑定身份或控制槽、调用 `attach` 之前，
除仅终结的 File 外，校验 `maxPayloadBytes > 0`、`maxNativeBytes ≥ 0`，并按下表校验操作位。位号见 [§3.7](#37-操作种类)。

| 装配剖面 | 必需操作 | 公开能力与槽 |
| --- | --- | --- |
| `File`／`FileOperations` | `ReadSeq`、`ReadAt`、`WriteSeq`、`WriteAt`、`Seek`、`Position`、`Length`、`Flush`、`Close` | `FileViews`，共享游标和一个普通槽。要求包含全部九位；其他位不授予能力或路由。 |
| `Stream`／`StreamReadOperations` | `ReadSeq`、`Close` | OS pipe 读端，一个读槽。 |
| `Stream`／`StreamWriteOperations` | `WriteSeq`、`ShutdownWrite`、`Close` | OS pipe 写端，一个写槽。 |
| `Stream`／`StreamDuplexOperations` | `ReadSeq`、`WriteSeq`、`ShutdownWrite`、`Close` | 已连接 TCP，一个读槽和一个写槽；终结槽仍只有一个。 |

流的声明必须**精确匹配**其中一个流掩码。缺项、定位等额外位、未知位或非法额度同步抛 `IllegalArgumentException`，不进入 `attach`。
方向缺失表现为 `None`，现有方向能力不暴露定位、长度、At 或 `flush`。只有资源外观暴露 `close`、`abort`、`isClosed`。
流外观只组合[既有读、写、半关闭及资源接口](../oros-io/async/interfaces.md#3-完整能力声明与契约)，不另造共享类型。
每个成员进入同一宿主语义路径：Async 热启动，Direct 在原任务协作等待，不要求构造公开 `Operation`。
host 只校验声明；实际操作是否符合声明须由该 adapter 的资格轨迹证明。

**D-048：TCP 读向结束。** 仅显式 TCP 装配可通过额外的 `AttachedTcpReadShutdown.invokeShutdownRead(admission, context, nativeBytes)` 提供读半关闭。它使用普通读槽、原生预留和原作用域，不加操作位，不占终结槽。已装配的旧 provider 不必实现该接口。适配器须在执行前确认宿主提供 `ProviderTcpReadShutdown` 并成功委托原请求；不得将未执行的请求交给系统。

`ProviderTcpReadShutdown.publishReadShutdown(admission, completion, outcome)` 绑定同一请求的公开完成与执行事实。`TcpReadShutdownOutcome` 的 `NotExecuted` 表示确定未执行，`Succeeded` 表示内核已完成，`Failed(errno)` 保留真实正错误号。进度为零。认领前停止不执行；认领后停止仍可赢得公开结果，不能覆盖方向事实。原始记录须在 ack 前核对并保存；注销失败不撤销成功。归还读槽前发布方向状态，委托后仍须 `authorityRetired`。无法证明结果时隔离，不释放仍被引用的资源，不保证终结能返回。

合法声明进入绑定事务。同一引擎内同一个 `ProviderBinding` 不能跨入口重复装配（含仍在装配中）：违者为 `IllegalStateException`；
已停止接纳为 `Closed(0)`；该宿主的 `maxBindings` 耗尽为 `Busy(0)`，在 `attach` 前拒绝。绑定槽由文件与流共用，实际分配失败保留原异常。
`attach` 接收绑定专属的 `ProviderHost`，不得提交 I/O 或转移句柄所有权。绑定提交与停接纳同锁互斥，
只有提交成功才发布外观并把关闭责任交给宿主。`attach` 抛错时自行清理；若 `attach` 成功而提交失败，
host 调用 `AttachedProvider.shutdown` 只清理临时状态，不派送 `Close`，句柄仍由装配方释放。

**单资源终结。** `close` 与 `abort` 走本资源预留的 `Close` 路径：停止该资源的新数据接纳，向各活动方向提交 `Closed` 停止意图，并等待此前已接纳的请求退役
（包括尚未派送的请求），按所有权释放本资源。`Close` 发布原请求退役结果后，宿主收尾任务还须等 adapter 的控制引用退役，再同锁归还绑定槽并公开终结结果（D-013）。重复终结按[异步接口 §8.5](../oros-io/async/interfaces.md#85-重入与竞争)合并或无操作，不再次释放；不关闭其他绑定或共享引擎。

**故障时停止接纳。** `stopAdmission` 必须幂等、无阻塞、不等待在途请求：同步关闭新绑定和普通接纳，此后空请求与元数据请求也报 `Closed`；
它不替代正在进行的收尾，也不使 `shutdown` 的等待提前返回。dispatcher 发现通知设施已失效时先调用它，
再通知集成方预留的收尾执行者调用 `shutdown`；dispatcher 继续交付完成，不自行等待。接纳边界以同一把宿主锁判定；native 侧的数据命令拒绝不能替代该端口，
因为零量请求、元数据和装配并不经过数据命令。调用方不得再用已停止接纳的共享引擎发布新绑定。

**宿主收尾（`ProviderEngine.shutdown`）。** `oros.io` 同锁停接纳、标记尚未终结的已提交绑定并启动其预留终结路径；不临时分配活动列表或绑定快照。
已经开始的终结继续走原路径；引擎驱动的 abort 不安装调用者登记。
停止接纳不丢弃已接纳但尚未进入 `invoke` 的请求：它们仍派送给原绑定，按停止状态退役。
向某绑定派送完毕且已进入的 `invoke` 均返回后，宿主收尾任务才调用它的 `shutdown()`；不在 dispatcher 或回调内等待。
宿主等已进入的装配退出并清理临时状态，全部绑定脱离且相关控制引用归还后才置宿主 `stopped`，放行等待 `ProviderEngine.shutdown` 的调用者。
这个谓词不包含 native join，不放行等待 [Linux 组合 `shutdown`](native-io.md#11-linux-混合装配) 的调用者。
`AttachedProvider.shutdown` 不再发起一次 `Close`。所有绑定退役前不能销毁共享收尾设施；不可中断的后端仍须等待真实退役。
已确认原 `Close` 退役而 `AttachedProvider.shutdown` 抛出程序错误时，终结观察者得到首个程序错误，宿主保留未确认的 binding 控制槽、停接纳，不报告已停止。端点释放中的 I/O 错误由原 `Close` 结果报告，不从 adapter 控制清理异常推导。

### 3.2 入口

`invoke` 是接纳后的分发入口，`publish` 是退役结果的提交入口；委托请求在 `authorityRetired` 才对外完成。跨包调用方通过 `bindFile` 或 `bindStream` 的外观进入 host；
额度、槽与 credit 只由 host 记账。

```text
// Admission 是不透明完成凭据，provider 不自行构造
interface ProviderHost
    func publish(admission: Admission, completion: Completion, retired: Bool): Unit
    func decideBeforeDelegation(admission: Admission, candidate: Completion): Completion
    func delegate(admission: Admission, authority: RequestAuthority): Unit
    func authorityRetired(admission: Admission): Unit
```

**接纳由 host 在调用 `invoke` 之前完成**，provider 收到的永远是已记账的 `AdmittedRequest`。
这样做的原因是记账一致性：槽、native 字节与完成 credit 必须由**同一个**所有者增减，
否则 provider 的一次漏记就让额度永久泄漏，而 host 无法察觉。
仅容量不足按 `Busy(0)` 结算。接纳前发生分配失败或程序错误时，host 撤销临时预留并传播原异常，不调用 `invoke`。

`publish` 核验并封存最终结果。未委托的普通请求清理完毕后由此直接公开；委托请求和终结请求的 `publish` 返回不表示 Completed，不恢复观察者。前者等 `authorityRetired`，后者等 adapter 控制退役。
公开可见性与等待者登记由 host 管理，见[异步接口第 2.6 节](../oros-io/async/interfaces.md#26-创建者观察者与作用域)及本文第 9 节。

`Admission` 是请求的完成凭据，不是资源身份。host 校验它属于该 `ProviderHost` 的绑定，再校验代际；
旧代凭据或交给另一绑定的完成记录均不结算其他请求。

**接纳后的完成责任。** 进入 `invoke` 时，provider 的托管入口负责收尾。发布命令、启动 worker、
提交给 OS 或以其他方式让请求逃逸之前，必须将完成责任单次交给已就绪的退役路径。
交接与发布命令必须有明确的先后关系：接收方先取得必要的身份、停止状态与存储引用，其他线程才可观察请求。
交接不表示已传输，也不替代停止与提交的原子仲裁。

| 失败位置 | 谁结算 | 对完成的要求 |
| --- | --- | --- |
| 交接前，尚无外部请求 | `invoke` 内的分发路径 | 清理本次暂存与通知；数据传输量确定为零。把原失败交给唯一完成出口 |
| 交接后，包括命令已入队但唤醒失败 | 已接手的退役路径 | 分发侧只把失败交给该路径，不另发完成。确认未提交或等原请求退役，按最终进度和既有仲裁规则结算 |
| `close`／`abort` 收尾中 | 预留的控制路径 | 停止排空，但仍执行必要释放；按公开异常政策选出最终异常。不能用提交前的零进度直接宣告 Closed |

接纳时须预留可写入成功值、错误状态或原异常引用的完成存储。分配失败后的清理和发布不得依赖新分配；
复用既有等待登记，传递原异常时不构造 `causes` 数组。

**终结预留。** `File` 和 `Stream` 共用宿主预留路径。引擎准备有界绑定槽表及 `stopping`／`stopped` 唤醒状态，
另备 `Closed` 后重复终结使用的、不可取消的已完成成功结果。每个绑定在提交前备好终结 `Admission`、
序号余量、close／abort 结果单元和调度／退役节点；终结任务在提交前启动，只等待提交或回滚。
普通接纳不得用掉保留的序号余量，终结按实际接纳顺序取号。`maxBindings` 同时约束已提交和装配中的预留；
回滚唤醒预备任务并在锁外等其退出，槽待清理完成才复用。
预备的终结 `Admission` 使用 host 私有的一次初始化槽：首次取得时在锁内填入序号、调用者归属与上下文，
填完才允许登记回调或向 adapter 暴露。对 provider 的读取接口仍只读，不提供 setter；不会为补填这些值新建对象或重用已暴露的凭据。

首次终结取预留单元，不调用 `CompletionStorage.prepare()`，不新建终结 `Operation`、`Admission` 或退绑定任务。
流 adapter 在提交前另备独立控制命令槽、完成存储及句柄释放和回调状态；控制操作不借普通额度。
终结任务等首次登记安装结束，再停止并等待本绑定全部普通槽、权威引用和分发帧退役，然后派送 `Close` 并收拢绑定；不能阻塞其他绑定的收尾。

首次终结的时钟登记回调不得同步等待本终结、本宿主退出，或本绑定仍可能接收该次 `Closed` 的普通请求；等待入口按[异步接口 §2.4](../oros-io/async/interfaces.md#24-operation)抛 `IllegalStateException`。查询时，请求须仍占本绑定的普通槽、宿主尚未记录决定或进入结算，并且尚未锁存停止，或仅预锁存了尚未提交给本请求 notifier 的继承停止。已向 notifier 提交停止、只等回调执行的请求不在此集合。宿主不预测 provider 的独立完成；同绑定已封存的请求仍可等待权威真正归还。登记失败和拒绝自等均不授权提前派送、归还额度或跳过释放。

首次显式终结通过参数／上下文校验后锁存意图，再安装调用者的作用域登记并处理 token／时钟。
读时钟或安装登记抛出可捕获的 `Exception`／`Error` 时，保留首个原对象、禁止排空并清理已装登记，必要释放照常进行。
若没有取得作用域登记，首次调用用预留等待状态协作等终结退役；Async 返回已完成的操作，Direct 抛同一原异常。
已取得的登记保留至终结退役；重复终结不登记新的所有者。停止投递使用登记时准备的节点，不临时分配通知快照。
结果只写入预留单元；原异常按关闭政策交付，不附加 I/O 原因。该保证不延伸到不可恢复的 SDK／进程失败。

普通 I/O 失败使用 `Error(kind)`；程序错误、分配失败和依赖状态的范围错误按 §3.5 保留原异常。
这里的收拢只涵盖绑定可捕获、可保存的失败，不承诺从宿主不可恢复的失败返回。

可捕获的异常若越过 `invoke`，host 将该 provider 判为协议故障，停止新接纳并启动其受控收尾。抛出本身不能证明没有提交：
host 不据此补发完成、回收借用或归还 credit。此前已有效发布的结果不变；未结算的请求要等可信退役与精确结果，
缺少这些证据时不得报告完成或可销毁。

### 3.3 调用上下文与接纳请求

`owner`、`stop`、`slot` 都不是 provider 自己能构造的：它们属于发起本次 I/O 的托管侧调用。
host 在调用 `AttachedProvider.invoke` 时把它们打包成 `CallContext` 传入；provider 直接使用收到的实例，
不构造、不替换、不跨请求复用，因此这两类违约在类型上就不可行。

```text
// 由 oros.io 构造并传入 provider 的操作入口；provider 不构造、不伪造、不跨请求复用
struct CallContext
    owner: ScopeIdentity
    stop: StopContext
    slot: SlotKey
    // 该资源实例的方向；由资源对象决定，provider 不可改写
    direction: Direction
    // 本次调用能否安全挂起；由 host 在进入 provider 之前判定，provider 只读
    suspendable: Bool
```

`suspendable` 由 host 判定。host 按第 7 节在接纳前拒绝不可挂起的调用，不向 provider 分发；
provider 不探测或重新判定调度器状态。

```text
enum OperationRequest
    | ReadSeq(destination: Array<Byte>, capacity: Int64)
    | ReadAt(offset: Int64, destination: Array<Byte>, capacity: Int64)
    | WriteSeq(source: ByteView)
    | WriteAt(offset: Int64, source: ByteView)
    | Seek(from: SeekFrom)
    | Position
    | Length
    | Flush
    | Close
    | ShutdownWrite
```

host 从公开调用取得载荷并选定本次前缀；资源槽、拥有者与停止状态仍在 `CallContext`。
`OperationRequest` 仅在托管 host 与托管 provider 间使用，不是 native 命令记录。

```text
// host 完成接纳后交给 provider 的完整请求；provider 只消费，不构造
struct AdmittedRequest
    admission: Admission      // publish 时原样回传的凭据
    context: CallContext      // 原样转交，不得替换
    request: OperationRequest // 带本次托管借用的动作
    nativeBytes: Int64        // host 已预留的 provider 自有 native 字节预算
```

资源由 `invoke` 的接收者唯一决定，不在 `AdmittedRequest` 加资源字段。

每个普通请求（含首次接纳的 `ShutdownWrite`）占 **1 个**完成 credit，不让 provider 自报 credit 数。
`ordinaryCompletions` 是宿主对所有绑定合计的上限，文件与流不分别计费。
控制操作（`Close`）的完成走独立预留，不计入业务 credit，见 [Native Engine](native-io.md) 第 4 节第 8 条。

| 字段 | 义务 |
| --- | --- |
| `context` | 原样取自传入的 `CallContext`；不得跨请求复用、不得替换其中的 `stop` |
| 操作种类 | 从请求分支取得同名操作标识，须属于该绑定的有效能力剖面 |
| `payloadBytes` | 用于检查上限及结算，从载荷推导：读取 `capacity`，写取 `source.size`，其他动作取零；不另传一份长度 |
| `offset`／`from` | `ReadAt`／`WriteAt` 使用非负绝对字节偏移，不移动共享游标。`Seek` 使用公开 [`SeekFrom`](../oros-io/interfaces.md#35-enum-seekfrom)，不允许用定位加恢复来模拟 At 操作 |
| `nativeBytes` | provider 只在已预留预算内分配 native 中转与本次私有状态，不把全局池与解析器内部动态分配计入其中 |

`maxPayloadBytes` 限制单次 `payloadBytes`；`maxNativeBytes` 限制此绑定所有未归还的普通请求的 `nativeBytes` 之和。
引擎配置另有一个共享的普通请求 native 字节上限，覆盖该引擎所有绑定；新绑定不会增加该上限。

文件和单向流每普通请求固定预留整个 `maxNativeBytes`。双工流为读方向固定预留 `floor(maxNativeBytes / 2)`，
写方向（含半关闭）用其余量。两个方向各最多一个普通请求；引擎 credit 及字节额度足够时允许并行。零 native 预算也受槽和 credit 限制。
native adapter 在装配前确认每个可用方向的预留容纳最大前缀及请求、完成和停止 mailbox 的私有存储；
不足是配置错误，不在装配后伪报 `Busy`。引擎级预分配设施与终结控制槽另行限界。

宿主接纳账本在同一临界区核对绑定额度和引擎额度，**两者均足够才**把本次 `nativeBytes` 计入两处。
任一额度不足均撤销本次其他临时预留，返回 `Busy(0)`，不调用 `invoke`。已入队请求须先完成 native ack；
已委托请求的两级字节额度、普通 credit 和方向槽到 `authorityRetired` 才归还，归还后才对外完成；作用域登记在公开结果提交后归还。
未入队不做 ack，未委托不做 `authorityRetired`，清理后从 `publish` 路径结算未委托的请求。
必要终结使用装配时的独立控制预留，不争用这两项普通额度。

三种结论严格分开，混用会让调用方作出错误决策：

| 情形 | 表达方式 | 调用方应做什么 |
| --- | --- | --- |
| 容量不足（槽／额度／credit） | host 不接纳且无副作用；Async 返回已完成的 `Busy(0)`，Direct 在调用内抛 `Busy(0)` | 稍后重试或降低并发 |
| 能力不支持 | 非法声明在 `attach` 前同步抛 `IllegalArgumentException`；合法外观不提供该成员，缺失方向为 `None` | 不在调用期伪报 `Busy` 或 `IllegalStateException` |
| 分配失败或程序错误 | 接纳前撤销临时预留并传播原异常；接纳后按 §3.2／§3.5 在安全退役后发布原异常 | 不当作容量不足重试 |

**数据借用。** 公开入口先校验参数与本端生命周期；空读写（含定位读写）随后直接返回 `0`，不取操作槽、不接纳、不调用 provider。
顺序沿用[公开异步接口 §5.1](../oros-io/async/interfaces.md#51-唯一入口顺序)。
流宿主只借用不超过 `maxPayloadBytes` 的非空前缀；写保留 `ByteView` 起点，读不借出后缀。较大的用户视图不因此报不支持。
已接纳的 `ReadSeq`／`ReadAt` 的 `destination` 是调用方的目的数组，`0 < capacity ≤ destination.size`；
provider 仅可写入最终有效的前缀，不得读取、覆盖或借出后缀。`WriteSeq`／`WriteAt` 的 `source` 是 host 从调用方
`ByteView` 截取的非空有界前缀视图，保留视图起点；截取不复制。
非数据动作不带调用方缓冲，`flush` 和关闭继续使用资源自有的 pending。

host 登记并保活请求携带的托管存储，直到公开结果发布；provider 获得该次请求的读目的区或只读写源的借用，不取得存储所有权。
纯托管 provider 可直接使用载荷。跨等待的 native provider 则在接纳后、原请求提交前创建自己的 native 缓冲：

- 写：把有界 `ByteView` 的内容直接复制进 native 存储，再提交。无需 `toArray()` 或额外托管副本。
- 读：按 `capacity` 准备 native 存储。只在校验记录并确认相关原请求与回调退役后，把实际有效前缀交付到该请求的 `destination`。

[Native Engine §6](native-io.md#6-请求完成与内存退役)规定原生缓冲标识与所有权交接。它们属于 provider 私有 ABI，
不得把 `ByteView`、数组对象或托管数组地址放进 native 命令、完成记录或回调状态。公开借用期不因中转而缩短。

定位和长度查询的互斥由 `SlotKey` 决定，不由 provider 猜测读写方向。

```text
class Admission
    readonly sequence: Int64   // host 侧单调递增；publish 时核验代际
    readonly owner: Int64      // 发起者作用域标识；宿主驱动的终结无调用者
```

provider 只读取宿主给出的属性，结算时原样交回 `Admission` 本身；不构造、不修改、不跨请求复用。
host 内部登记项（`RegistryEntry`）和原生句柄不从该凭据暴露。

### 3.4 停止上下文

```text
// kind 为空时没有 I/O 失败；排空许可与终结意图各自独立
struct StopState
    kind: Option<IOErrorKind>
    forbidsDrain: Bool
    termination: Option<TerminationMode>

enum TerminationMode
    | Close
    | Abort

interface StopContext
    func state(): StopState
    // 可在返回令牌前通知；回调只提交停止信号，不收尾
    func register(onStop: () -> Unit): RegistrationToken
    // 撤销未开始的通知，并协作等待已取得执行权的回调退出
    func unregister(token: RegistrationToken): Unit
```

正常 close 初始为 `Close`，可排空；预取消 close 仍为 `Close`，禁止排空并有停止原因。健康 abort 为 `Abort`、禁止排空，
初始无失败原因。宿主按公开终结政策将 `Close` 单向升级为 `Abort`，不重新派送终结请求。排空失败禁用后续排空，
不把 `Close` 改成 `Abort`。叶子文件与原始流均无待排空的用户态数据，`Close`／`Abort` 不 flush；
原始流的全关闭不隐式半关闭，只释放本端尚拥有的句柄并等待本地释放证明，不等对端。`forbidsDrain` 不授权跳过退役或必要释放。
拥有下层的组合 provider 不在本版装配接口内，不能以此规则代替公开包装器的传播政策。

`register` 的回调只在托管侧执行；向 native 传递的是有界控制信号，不是回调本身。登记和注销的竞态按第 5 节处理。

**半关闭。** `ShutdownWrite` 是可写流的普通写槽操作，`termination = None`。同方向在途时立即 `Busy(0)`；
预取消／过期在接纳前拒绝，方向仍 Open。接纳时置 `Finishing`，在公开完成提交时置 `Finished`，包括接纳后失败或取消。
仅结束写方向，不关闭读侧或整个资源。停止先于提交时可只结束本层方向，不要求对端已见 EOF；已提交则等真实退役。
`Finished` 后新写（含空写）为 `Closed(0)`，资源仍 Open 时重复半关闭成功且不分发；资源级终结优先。
全关闭与 `Finishing` 竞争时，半关闭按原权威结算，终结接管其余释放，不重复派发半关闭或关闭已释放的句柄。

### 3.5 完成记录

```text
// 业务结果：不同操作的成功值形状不同，不能用单一计数表达
enum CompletionResult
    | Unit                             // flush / shutdownWrite / close / abort
    | Count(Int64)                     // 读写字节数、seek 的新位置、length 的长度
    | Error(IOErrorKind)               // I/O 失败；复用既有分类
    | Raised(Exception)                // 保留非 IOException 原异常
    | RaisedError(Error)               // 绑定可捕获并传递的宿主 Error

struct CompletionRecord
    admission: Admission               // 原样交回宿主给出的请求凭据
    result: CompletionResult
    transferred: Int64                 // 本次边界的精确字节进度
    causes: Array<Exception>
    // 证明原请求不再访问参数与借用存储
    retired: Bool
```

以上是逻辑记录，不新增公开类型或发布入口。跨包调用沿用 §3.2 的 `ProviderHost.publish(admission, completion, retired)`；
请求身份及序号随 `Admission` 归还，不另传一份 `sequence`。流增量不改该签名或既有 `Completion` 构造。

`Error(kind)` 只表示 I/O 失败。`Raised` 与 `RaisedError` 让 host 交付原异常，
不为它添加 `IOErrorKind`、`transferred` 或 `causes` 字段；记录中的进度仍供 provider 与 host 安全结算。
Async 经 `await` 观察已接纳请求的原异常，Direct 在调用点抛出。关闭混合失败以
[异步接口 §8.3](../oros-io/async/interfaces.md#83-close-的政策)为准。

**按操作种类规定期望结果**，不匹配即协议故障：

| `OperationKind` | 成功时的 `result` | `transferred` |
| --- | --- | --- |
| 顺序读／定位读 | `Count(n)`，`0 ≤ n ≤ payloadBytes`；`Count(0)` 表示此非空请求观察到 EOF | `n`（必须相等） |
| 顺序写／定位写 | `Count(n)`，`1 ≤ n ≤ payloadBytes` | `n`（必须相等） |
| 定位 `seek` | `Count(newPosition)` | `0` |
| 位置查询 `position` | `Count(position)` | `0` |
| 长度 `length` | `Count(length)` | `0` |
| `flush` | `Unit` | 本层下交量；终端不搬运字节时为 `0` |
| `shutdownWrite`（仅流） | `Unit` | `0`，失败时也为 `0` |
| `close`／`abort` | `Unit` | `0` |
| 任意失败的请求 | `Error(kind)`、`Raised(exception)` 或 `RaisedError(error)` | 按同一操作的进度口径记录最终实际量 |

读写成功时 `Count` 与 `transferred` 必须相等。位置查询、定位、长度与资源终结的顶层 `transferred` 恒为 `0`；
`flush` 虽返回 `Unit`，但失败进度仍计本层下交量。关闭不把排空子动作的进度合入自身。

| 字段 | 义务 |
| --- | --- |
| `admission` | 必须是本绑定当前请求的原凭据。host 核对身份及代际（含 `Admission.sequence`）；不一致按协议故障处理，不结算 |
| `result` | 必须与 `OperationKind` 的期望形状匹配；失败分支的 kind 与最终进度自洽 |
| `transferred` | 本次请求的最终精确字节量；读写（含失败）须在 `0..payloadBytes` 内。不可得时按协议故障处理，不填占位值 |
| `retired` | 为 false 时 host 拒绝发布并视为 provider 违约 |
| `causes` | 按发生顺序保留本层观察到的原因；std `Error(kind)` 与流普通 I/O 失败的首因-后到模型都用它（见下方工厂与 §5.1）；成功或传递原异常时为空 |

`causes` 的进度不参与累计：`transferred` 已经是本次调用的最终精确量，把 `causes` 内的进度再加一遍会造成重复计数。
这一约束与[同步错误规范](../oros-io/interfaces.md#4-错误模型)的“进度只计一次”同源。

`causes` 有两种合规来源，不互相替代：std `Error(kind)` 的包装，以及流普通 I/O 失败的首因-后到模型
（下方工厂与 §5.1）。文件 lane 保持自己的既有表示，不因这条而改用后者。

**流普通 I/O 失败的跨包载体。** `Completion` 提供以下工厂，用于读、写及 `ShutdownWrite`：

```cangjie
public static func forIOFailure(
    kind: Int32, transferred: Int64, nativeStatus!: Int32 = 0,
    later1!: Option<(Int32, Int32, Int64)> = None,
    later2!: Option<(Int32, Int32, Int64)> = None,
    later3!: Option<(Int32, Int32, Int64)> = None
): Completion
```

`Completion` 的数字 `kind` 是 provider 状态码，不是 `IOException.kind` 的类型。用 `IOErrorKind.statusCode` 编码；`IOErrorKind.fromStatusCode` 将非零失败码分类（未识别的码为 `Other`，0 表示成功，不可作为错误分类）。观察时保留原始状态诊断与独立的 `nativeStatus`。

`kind`、`nativeStatus` 属于锁存的首因；宿主停止没有原生码时为 0。`transferred` 是退役时的最终实际量。
每个 `later` 元组为 `(kind, nativeStatus, transferred)`，按记录顺序填写，不留空洞；子原因进度不得为负或超过总量。
不通过 `wakeError` 携带后到错误，也不走 `Raised` 通道。原因内联写入预留完成单元；观察结果时才物化 `IOException.causes`，
不累计子原因的量。成功先锁存则保留成功且不附原因；全资源终结仍按 §3.4 和公开关闭政策结算。
首个流协议限每代各一次命令唤醒硬错、停止动作的真实硬错和原请求最终 I/O 错误；已用作首因的事件不重复附加。
不能在该表示下保全错误的后端不得获资格，不得截断原因。新旧 `Completion` 制品不承诺可二进制混用。

### 3.6 宿主计时

```text
// 装配方提供；仅宿主调用
interface Clock
    func now(): MonotonicInstant
    func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken

interface WakeToken
    func cancelWake(): Unit
```

host 保存原绝对 `MonotonicInstant` deadline，使用同一注入时钟读取当前时刻与安排唤醒；不属于该时钟域的 deadline 是调用参数错误，在接纳与状态变更之前拒绝。到期回调把 `TimedOut` 意图送到当前权威仲裁点；
host 在通知退役阶段注销唤醒。provider 不取得 deadline 或时钟端口，不换算或重设计时器。
首次显式终结用引擎初始化时取得的时钟域校验参数；提交终结意图后的时钟读取或登记失败按 §3.2 处理。
登记遇到已到期时不得漏唤醒；回调在时钟内部锁外执行，注销寿命见第 8 节。

### 3.7 操作种类

`OperationKind` 是下表使用的无载荷语义标识，不另声明公开操作枚举。位号从 0 起；provider 按 `OperationRequest`
分支执行。追加 `ShutdownWrite` 不重排已有文件位，文件穷举分派不得把该分支映射成任何文件动作。

| 位 | 操作 | 适用剖面 |
| --- | --- | --- |
| 0 | `ReadSeq` | 文件、只读流、双工流 |
| 1 | `ReadAt` | 文件 |
| 2 | `WriteSeq` | 文件、只写流、双工流 |
| 3 | `WriteAt` | 文件 |
| 4 | `Seek` | 文件 |
| 5 | `Position` | 文件 |
| 6 | `Length` | 文件 |
| 7 | `Flush` | 文件 |
| 8 | `Close` | 所有剖面；含 `Abort`，由控制状态区分 |
| 9 | `ShutdownWrite` | 只写流、双工流 |

`FileOperations` 仍为 `511`；三个流掩码由 [§3.1](#31-取得扩展面) 的对应项组成。顺序流读写不维护逻辑游标。

文件 adapter 在 `bindFile` 前取得真实初始位置（可非零），随后独占维护逻辑游标。顺序传输按最终实际量推进，包括失败或取消；
定位读写不推进；`Seek` 成功提交才更新。`Position` 在共享游标槽内读取当前值，不调用 `Seek` 或 `Flush`。
首版文件外观不提供 `Resizable`、`WriteShutdown` 或组合终结。

### 3.8 辅助令牌与标识

上列声明引用的其余类型都是**不透明令牌或纯记账标识**，没有可观察语义：

| 类型 | 含义 | 约束 |
| --- | --- | --- |
| `ScopeIdentity` | 结构化作用域的身份 | 只用于归属登记与收尾等待，不可用于授权判断 |
| `SlotKey` | 资源实例上的方向槽标识 | 沿用[异步接口第 5.4 节](../oros-io/async/interfaces.md#54-操作槽与方向)的槽语义，不新增槽种类 |
| `Direction` | 本次操作的读／写／控制方向 | host 指定；半关闭属写、全终结属控制。不用一个“双向”值代表双工资源的两槽 |
| `RegistrationToken`／`WakeToken` | 停止登记与时钟唤醒的注销凭据 | 各自绑定原登记；注销幂等，新登记不受旧令牌影响 |
| `Admission` | 请求身份的持有凭据 | 绑定到宿主的请求与代际；旧代凭据的 `publish` 按协议故障处理 |

这些标识不含进度、错误分类或生命周期结论；结果以 §3.5 和既有错误规范为准。
`RegistryEntry` 属于宿主的包内实现，不从扩展面暴露。

### 3.9 提交与终结仲裁

```text
// provider 实现；包装一个请求的权威状态，不能复用到其他请求
interface RequestAuthority
    func install(initialStop: Option<IOErrorKind>): Unit
    func offerStop(kind: IOErrorKind): Bool
```

普通请求在 `delegate` 前由 host 仲裁。token、deadline、显式取消和资源终结都把意图交给 host。
`delegate` 只能成功一次，且必须早于原请求入队。host 在同一临界区调用 `install` 搬入已有停止赢家并切换路由；
并发意图要么计入初始状态，要么通过 `offerStop` 同步进入新权威。安装不启动请求；切换后 host 不再独立锁存终结结果。
两个方法是预留状态上的有界操作，不分配、不挂起、不抛出、不回调宿主，也不持锁运行 OS I/O。
worker 的领许可及原生结果决定是后端私有动作，见 [Native Engine §6](native-io.md#6-请求完成与内存退役)，不经托管扩展接口。

`offerStop` 返回 true 表示本次意图在该请求的权威状态赢得第一次停止锁存；已锁存、终结已定或处于原子定位阶段时返回 false。
host 仅在收到 true 时更新 `StopContext` 的通知快照并安排回调，在临界区外交付。快照不参加仲裁；回调只推动唤醒或中断。

尚无 `AdmittedRequest` 的获取型 provider，可在 pin 和 native submit 前调用 `IOOptions.registerInheritedStop(offer, notify)`。`offer` 向原权威提出类别，可在停止公开前和父锁内执行；并发时仍以原权威第一次真实胜出为准。不能在该路径发送可能阻塞的诊断或等待 OS 通知。`notify` 在父仲裁外推动唤醒，并补偿仅支持 `StopContext` 普通通知的外部父；它不能改写先前已经封存的结果。已有效的显式父停止类别优先于仅有禁止排空的 `Closed`。单所有者在原请求退出、停止不会再接触已释放原生句柄后，才从相关锁外注销两条路径；注销等待已经进入的回调退出。它不代替 scope、token、期限或者 provider 自己的真实退役义务。

| 阶段 | 唯一决定点 |
| --- | --- |
| 已接纳，未委托即失败 | 分发入口用 `decideBeforeDelegation` 在 host 处结算候选失败与已有停止；程序错误保留原异常。只使用返回的结果发布一次 |
| 命令入队或 worker 取队 | 只移交退役责任，不等于取得提交许可 |
| 发起原请求 | 每次数据提交在同一请求权威上原子领取一次许可；停止先赢不提交，许可先赢则等本次实际结果，即使系统调用尚未进入 |
| 原子定位 | 领取 `Seek` 许可即进入原子定位阶段，所有可失败准备在此之前完成，或失败时保证游标不动。进入后由该阶段的成功或失败决定结果；中途取消不锁存成定位失败 |
| 原请求结果确定 | 在同一权威状态决定成功、失败或先赢的停止；一旦决定，不因 dispatcher 消费延迟改判。最终实际量在退役时结算 |
| 封存结果 | `publish` 接收已决定的结果，关闭旧停止路由并安全注销上游通知，不重新仲裁；委托请求仍未公开完成 |
| 公开完成 | 未委托请求由 `publish` 清理后提交；已委托请求由 `authorityRetired` 在接纳资源归还后提交 |

流的非阻塞数据调用遇 `EAGAIN` 或无进度 `EINTR` 时，原许可已用尽。再次尝试必须与 `offerStop` 在同一权威上原子仲裁；
就绪或停止快照不能代替许可。不产生新接纳、委托或代际；有正数进度、真实 EOF 或不可重试错误后不再发起数据调用。
该规则不改变文件许可规则、半关闭的单次动作或必要资源释放。

委托后的准备或提交失败也由已安装的权威状态决定结果，即使请求尚未入队；没有入队则仍由 `invoke` 分发路径清理并发布。
委托时把权威控制块计入原普通请求预留。native ack 只归还完成记录，不回收权威控制块。
`publish` 关闭停止路由并注销 token 与时钟通知，封存结果后返回；作用域回调此后只能观察已关闭的路由。
adapter 等 `publish` 返回，实际回收权威控制块及其引用，再用原 `Admission` 调用 `authorityRetired`；
不得等待该操作公开完成后才做这一步。host 验证该代已委托、封存已完成且尚未归还。
宿主在同一次结算提交中先归还两级普通字节额度、普通 credit、方向槽及公开借用，再把结果标为可观察；
对 `ShutdownWrite`，写方向在同一提交中置 `Finished`。结算不为新请求预留容量；它只保证旧请求不再占用资源。
重复、错误归属或过早的归还不能公开结果或影响新代；封存后未取得可信归还时保持未完成，不补造结果或回收。
`Close` 不参与普通请求委托：provider 必须执行必要释放并报告释放结果，host 按 §3.4 及公开关闭政策结算共享结果。

## 4. 接入时序

合规 provider 的一次热启动操作固定按此顺序，任何重排都会造成“检查后被取消”或“先排空再补停止”的缺陷：

```mermaid
flowchart TB
    accTitle: Provider 一次热启动操作的接入顺序
    accDescr: 原请求退役后提交唯一结果；委托请求先回收权威与接纳资源，再由宿主公开完成并恢复观察者。
    V["参数与状态校验"] --> AD["host 接纳：槽、额度、credit"]
    AD --> RG["stop.register：登记停止回调"]
    RG --> SB["提交原请求（native 或内存）"]
    SB --> RT["原请求退役：确定最终进度"]
    RT --> PB["host.publish：验证并封存"]
    PB -->|"已委托"| AT["回收权威；authorityRetired"]
    PB -->|"未委托"| CM["归还接纳资源；提交公开结果"]
    AT --> CM
    CM --> WK["host 恢复观察者"]
    AD -.->|"容量不足"| BS["Busy(0)：释放预留、无 I/O"]
```

| 步骤 | 义务 | 禁止 |
| --- | --- | --- |
| 装配 | 用 `bindFile` 或 `bindStream` 声明对应剖面并取得受管外观 | 未提交绑定即分发，或重复装配覆盖旧实例 |
| 接纳 | host 在 `invoke` 前按公开入口次序检查并预留槽、字节额度与完成 credit；本次预留失败则撤销 | provider 自行记账；以 `Busy(0)` 掩盖分配错误 |
| 分发 | host 把合规上下文、操作与完成凭据交给 `invoke`；入口接手结算责任 | 入口抛出后假定原请求未提交 |
| 登记 | 与停止请求原子排序，检查后登记不丢通知 | 先提交再登记，或只轮询用户 token |
| 提交 | 先委托权威状态与移交完成责任，再由 worker 领取提交许可 | 把入队、停止回调投递或状态快照当作提交许可 |
| 退役 | 证明不再访问调用方参数与借用存储，并结算最终精确进度 | 用取消确认替代原请求退役 |
| 完成 | `publish` 只提交一次结果；委托请求等 `authorityRetired` 归还后公开并调度观察者，未委托请求清理后直接公开 | 封存即恢复委托请求观察者，或让已观察完成的请求继续占槽／额度 |

## 5. 停止登记

provider 必须先准备本次通知所需的控制状态，再调用 `register`，并在原请求移交前保存返回的令牌。检查、登记和停止锁存
在同一同步协议内排序；状态快照不是提交许可，登记成功也不替代提交与停止的仲裁。

| 交错 | 必须保证 |
| --- | --- |
| 停止已锁存，再登记 | `register` 在返回前交付一次已有停止通知，不等下一次状态变化 |
| 登记后锁存或收紧停止状态 | 触发通知。同一登记的回调串行执行；可合并通知，但回调执行期间的状态变化不能丢失 |
| 注销胜过待执行通知取得执行权 | 抑制该次回调。队列中残留的内部通知只检查原登记，不得调用回调 |
| 回调已取得执行权，才注销 | 注销协作等待它退出。返回后没有该登记的回调仍在执行或能够开始 |

回调在登记锁外执行，只读取停止状态、提交本次有界控制信号并请求唤醒。它不得挂起、抛出、访问数据缓冲，
或调用 `publish`／`unregister`。退役路径在发布前完成注销，不得持有回调完成所需的锁；在注销返回前保活回调所需的状态。
并发重复注销也须等到所有该登记的回调均已退出。登记失败不留下活动登记。

上游 token、时钟和作用域通知由 host 登记；host 先建立目标再订阅，在派送前保存凭据。
普通请求接纳前汇总已到达的信号，显式取消与过期同时存在时先选显式取消；接纳后的意图按 §3.9 仲裁。
首次资源终结的登记及失败走 §3.2 的预留路径。最终结算关闭意图入口后，在不持接纳锁的情况下注销 token 与时钟；作用域登记见第 6 节。

## 6. 父子上下文与作用域

首版公共入口是 [`oros.concurrent.spawnScoped`](foundations.md#6-最小任务作用域)。独立包在作用域任务中使用 `FileViews` 或 `StreamViews`，
宿主通过 `TaskScope.current()` 取得创建者，再把该作用域的 `identity` 放进 `CallContext.owner`。外观本身不携带 owner。

普通请求在接纳提交前用 `registerRetirement` 登记；回调把作用域取消作为 `Cancelled` 意图送到当前权威点。
登记遇到退出则不接纳；登记成功后若未接纳，清理并交回凭据。首次资源终结按 §3.2 登记，不可取消的 abort 只保留等待责任。
host 在公开结果提交、借用已归还且上游通知退役后归还作用域登记。委托请求由 `authorityRetired` 路径完成此事，不等观察者运行。
没有 `Operation` 观察者也执行这些步骤。`close` 的后继观察者不重复登记首次终结的责任；首次终结无法取得作用域登记时按 §3.2 同步收拢。

| 关系 | 传递什么 | 不传递什么 |
| --- | --- | --- |
| 公开操作 → 内部子操作 | 归属标识、锁存原因类别、禁止排空状态 | 父异常实例、父进度计数 |
| 创建任务 → 操作 | 作用域退出时先请求停止再等待退役 | 观察者的取消决定 |
| close → 所拥有下层 | 同一 `IOOptions` 与**已继承的**禁止排空状态 | 恢复排空的许可 |

父停止与子提交竞争时，先提交的原请求可以晚完成；停止先锁存则不得启动该请求。仅在下层方法返回句柄后调用
`requestCancel` 不合规，必须在下层热启动之前继承。

观察者取消不改写创建者的操作结果；丢弃 `Operation` 引用不解除宿主作用域的收尾责任。

## 7. 合规执行上下文

判定由 **host** 完成，结论经 `CallContext.suspendable` 传给 provider。扩展面**不提供**让 provider 自行探测的入口：
若 provider 能在任意时刻自行查询“当前能否挂起”，它就可以绕开 host 的准入决定，两处判定必然漂移。

| 上下文 | host 的结论 | 依据 |
| --- | --- | --- |
| `spawnScoped` 建立并登记的普通 CJThread | 可挂起 | 公共作用域建立执行来源；协作等待资格仍按目标 SDK 验证 |
| foreign／exclusive | 首版拒绝 | 不靠任务身份推断调度模式 |
| 未登记的普通 CJThread 或未知上下文 | 拒绝 | 标准 `spawn` 或公开 thread 身份本身不构成授权 |

不可挂起时 host 在接纳前抛 `IllegalStateException`，不调用 `invoke`，不退化为阻塞调度工作线程。
本契约不要求修改 Runtime，也不读取私有调度字段；host 的判定同样只用公开能力。

## 8. 时钟与截止唤醒

宿主 `Clock` 必须同时提供“现在”和“按绝对时刻唤醒”，两者使用同一时钟域；只替换读时钟不足以驱动 fake clock 的等待。

- host 将到期作为停止意图交给当前权威点；它与显式取消采用同一仲裁，不用后端时钟。deadline 不保证准时返回。
- `cancelWake` 抑制未取得执行权的通知，协作等待已取得执行权的回调退出。不得从回调内注销自身或提前释放回调引用。

## 9. 完成发布与进度

`publish` 是唯一的结果入口，不是委托请求的公开完成点。以下要求同时成立：

1. **唯一性**：每个已接纳请求有且仅有一次有效的 `publish` 和一次公开结算；重复或旧代记录按协议故障处理，不误作用于新请求。缺少可信退役时不得假报完成。
2. **退役前置**：`retired=true` 证明数据已交付且 provider 不再访问借用。委托请求还须等实际权威归还和 §3.9 的宿主结算提交；封存期间 `isCompleted=false`，`await`／Direct 继续等待。
3. **可见性**：槽、额度、普通 credit、借用归还及必要方向状态变更在公开结果可见前完成。等待者通过 release／acquire 观察结果及读前缀；紧随完成的新调用不因同一个旧请求得到 `Busy(0)`，仍可因其他竞争者或容量不足被拒绝。
4. **唤醒归属**：host 在同一同步协议中检查公开完成并登记等待。封存期间，具备挂起资格的新观察者调用 `await` 仍须登记；封存不能调度已有或新登记的等待者，也不能使任何 `await` 返回封存结果。
   公开完成时交接所有已登记的等待者；此后到达的 `await` 直接读取结果。提交公开结果后归还作用域登记；不内联续体，不等待观察者运行。观察者被取消时仍看到共享结果，自己的取消在下一检查点交付。

host 核对请求身份及代际、退役标记、结果形状和进度。拒绝旧代或重复记录不会结算其他请求；
当前请求的无效记录按 §3.2 的协议故障路径收尾。provider 提交有效 `publish` 后不得再访问调用方存储；
仍在退出的 `invoke` 帧或回调所需的控制状态须活到引用实际释放。封存不解除调用方的借用限制。

精确进度始终属于当前公开调用：此前成功量加本次失败量，不递归累加 `causes`。无法确定实际量的入口不具备精确 I/O 资格；
运行中若违反该条件，走协议故障收尾，不填 `0`、不填请求长度，也不用长度或游标差值猜测。

跨等待的 native 读在 `publish` 前只复制经验证的最终前缀。`retired` 同时表示数据交付已完成、provider 不再访问调用方存储。
host 在公开完成提交时才解除公开借用；保留控制引用不授予 provider 额外的数据访问权。

## 10. 定位委托

子定位成功即决定上层成功。上层等待子 `seek` 时把仲裁委托给子调用，随后只提交自己的缓存元数据；
不得在子成功后另报取消，也不追加停止后的 `position` 查询，更不回滚已移动的游标。

`Seek` 的游标提交与成功结果按[异步接口 §3.6](../oros-io/async/interfaces.md#36-seekableposition-与-seek)统一仲裁：

| 时机 | 结果 |
| --- | --- |
| 提交前锁存停止 | 按已锁存的停止原因结算，游标不变 |
| 进入不可中断的原子定位阶段 | 中途停止只登记请求，等定位结果确定，不提前报告失败 |
| 游标已提交 | 以新位置完成；其后发现的实现缺陷按协议故障收尾，不改写该次定位为失败 |
| 定位失败 | 保证逻辑游标未改变，以原失败结算 |

不能提供此保证的原生入口不得直接用于定位。必须在提交前完成可失败的准备，使用满足原子提交的操作，
或由 provider 维护逻辑游标；不能先移动再校验、事后查询或回滚来补偿。

失败不改逻辑游标；先前已完成的 `flush` 不回滚。`Length` 与 `Seek` 一样是查询／提交类操作，
其成功值不受此前失败影响，也不参与 `transferred`。

## 11. 已发布视图

对端异常可以废弃逻辑队列，但**不能**撤销已成功发布的 `peek` 内容。在读侧自身的失效动作（正数消费、非空读、
peek、成功定位、存储变更、本端 close／abort）发生之前，原字节不得被清零、覆盖或归还复用池。

该保证不增加公开租约；实现须保留必要存储。旧 `ByteView` 能保活内存，但不保证失效后内容。

## 12. 合规检查表

一个 provider 只有在下列每一项都有可观察证据时才能声明合规：

| 检查项 | 反例（不合格） |
| --- | --- |
| 只依赖扩展面与业务 API | 读取兄弟包 `internal`、反射私有字段 |
| 一个资源一个绑定 | 未 `attach` 即接纳；重复 `attach` 覆盖旧实例；在文件和流入口重复装配同一绑定 |
| 上下文原样转交 | 自造 `CallContext`、跨请求复用、或用新的 `stop` 替换调用方的停止上下文 |
| 派发上限与容量 | 流向 adapter 传递超出 `maxPayloadBytes` 的载荷，或每个绑定各自放行而超过引擎共享额度 |
| 混合装配共用宿主 | 文件与流各自记账，或关闭单绑定即拆停另一 driver |
| 按种类声明能力 | 文件缺九位之一、流声明未知位或不支持的动作仍进入 `attach`，或用运行期容量拒绝掩盖不支持 |
| 外观与槽匹配 | 单向流公开不存在的方向；Async／Direct 各占一套槽；额度足够的双工流读写互相占槽 |
| 半关闭与全关闭分离 | `ShutdownWrite` 挤占或者复用终结槽，关闭 TCP 读侧，或在全关闭时重复释放 pipe 写端 |
| 终结走独立预留 | 首次终结临时分配结果或任务，普通额度耗尽时无法收尾，或登记失败中止必要释放 |
| 接纳失败无副作用 | 先提交 I/O 再报 Busy；接纳失败仍占用额度；或让 provider 参与记账 |
| 接纳后的完成责任 | 已发布命令却没有退役责任人；分发侧和退役侧各发一条完成；分配失败被包装为普通 I/O 错误 |
| 完成记录自洽 | 携带旧代或错绑定的 `Admission`、`retired=false` 仍发布、`result` 形状与 `OperationKind` 不符、`Count` 与 `transferred` 矛盾 |
| 热启动前接入停止 | 未订阅用户 token 或未接入所属作用域即分发；用停止通知代替权威状态 |
| 检查与登记原子排序 | 只查 token，或提交后补 `requestCancel` |
| 注销返回后无回调 | 把排队通知当作已经执行；注销返回时回调仍未退出；从回调内等待自身注销 |
| 每请求唯一完成 | 同一代请求重复结算，或旧代结果误结算新请求 |
| 退役先于可见 | 取消确认或委托记录封存即报 Completed，或已完成的请求仍占用槽、额度或普通 credit |
| 唤醒归属唯一 | provider 自行唤醒某个观察者、按观察者顺序挑先唤醒，或因某观察者已取消而跳过其余 |
| 传输量精确 | 实际量未知时填 `0`、请求长度或其他猜测值 |
| 复合失败保真 | 停止先胜后丢弃真实前缀、后到 I/O 原因或其顺序；把 `causes` 再加进顶层量 |
| 非阻塞重试重新仲裁 | `EAGAIN`／无进度 `EINTR` 后沿用已用完的许可再次提交 |
| 跨等待不 pin 托管数组 | 长期 `acquireArrayRawData` |
| 托管载荷与 native 缓冲分离 | 忽略写视图的起点；native 保留托管地址；旧代或重复记录使新目的区被写入或新缓冲被释放 |
| 时钟同域 | `MonotonicInstant` 与后端秒表直接比较 |
| 定位原子提交 | 子成功后上层改报取消 |
| 视图不被提前回收 | 对端异常即清零已发布区间 |
| 挂起能力不越权判定 | host 向不可挂起的调用分发请求，或 provider 自行探测调度器状态 |
| 进度不混用 | 把位置、长度或关闭排空子动作的字节记入顶层 `transferred`，或丢掉 `flush` 自身的失败进度 |
| `causes` 不重复计进度 | 把 `causes` 内的进度再加进 `transferred`，或在成功记录里塞 `causes` |
| `shutdown` 等真实退役 | 返回时仍有请求未公开完成或相关控制引用未归还，或提前释放其存储 |
| 定位原子提交 | 先移动游标再校验，或靠事后查询／回滚来掩盖已发生的移动 |

`P2-03` 的逐义务实现位置、断言与计划证据见[按资源种类装配的追踪表](provider-resource-kinds.md#7-义务实现断言证据)。
文件的 PR／M 证据不授予流资格；不为缺证据的交错新增 test-only 公开入口。

任一项缺失时，该绑定不得宣称符合本规范；不得用阻塞调度线程、丢弃进度或 token 轮询模拟遗漏的保证。

## 13. 规范轨迹

全部标为**待实现验证**，不是运行结果；编号与既有 NE、01–51 场景并列而不重叠。

| 编号 | 事件轨迹 | 必须观察的结果 |
| --- | --- | --- |
| PR01 | 检查未停止后、登记前到达停止 | `register` 返回前交付已有通知；本次不启动 I/O |
| PR02 | 分别固定停止先于许可（暂停下游通知）与许可先于停止 | 前者实际数据 I/O 为零；后者等待真实退役并保留最终进度；两者各结算一次 |
| PR03 | 接纳额度耗尽，同时有停止请求 | 新请求 Busy(0) 且无副作用；既有请求仍按停止退役 |
| PR04 | 已接纳后提交失败（非容量原因） | 唯一完成记录带错误；未委托者清理后由 `publish` 公开并回收预留，已委托者还须等 `authorityRetired`；不向上谎报未接纳 |
| PR05 | 完成发布后、等待者恢复前再次取消 | 不重复结算，不改写已发布结果 |
| PR06 | 分别让注销赢过排队通知、让已取得执行权的回调赢过注销；对到期唤醒复验 | 前者不执行回调；后者在回调退出前注销不返回，控制状态仍存活；注销返回后无回调，旧令牌不影响新登记 |
| PR07 | 重复或旧 generation 的完成记录到达 | 不结算新请求、不释放新存储，协议故障明确上报 |
| PR08 | 观测者取消而创建者仍在等待 | 共享操作结果不变，仅该观测者在其下一检查点收到自身取消 |
| PR09 | fake clock 到期而 native 时钟未变 | 经 `Clock.scheduleWake` 到期通知停止；不与 native 时钟读数比较 |
| PR10 | 子 seek 已提交、上层尚未恢复时取消 | 仍报定位成功并提交上层缓存状态，不追加位置查询 |
| PR11 | 对端异常与已发布 peek 视图并存 | 后续正数消费报错，但旧视图内容不被清零或覆盖 |
| PR12 | 非获准的 foreign 上下文或未安装作用域的普通任务，通过外观发起 I/O | host 在接纳前抛 `IllegalStateException`，不登记退役责任、不分发；外观来自受管任务也不改变结果 |
| PR13 | 同一委托请求在封存前登记三个观察者，取消第二个；封存后、权威归还前再登记第四个 | 封存窗口内 `isCompleted=false`，四个 `await` 都未返回，宿主未交接其恢复调度；公开完成时调度四者并交付同一结果，第二个只在自己的下一检查点收到取消 |
| PR14 | 外部包用 `bindFile` 提交不满足文件外观的能力集，再用完整能力集装配 | 前者未发布外观且未分发；后者只按已声明操作路由 |
| PR15 | `publish` 使用旧代或错绑定的 `Admission`，或 `retired=false` | host 拒绝结算并上报协议故障；既有完成与存储不受影响 |
| PR16 | 未 `attach` 即接纳；或对同一资源绑定重复 `attach` | 前者按违约拒绝；后者报错而非静默覆盖旧实例 |
| PR17 | `WriteAt` 携带绝对偏移和有界源视图，同时另一路径持有共享游标 | 写到指定偏移；共享游标全程不变 |
| PR18 | provider 声明支持定位读，但实际执行顺序读 | 装配契约违约被定位为缺陷；不得以降级方式静默通过，也不得用 `Busy` 掩盖 |
| PR19 | `seek` 成功返回新位置；`length` 成功返回长度；`close` 成功无返回值 | 三者分别以 `Count(pos)`、`Count(len)`、`Unit` 发布，`transferred` 均为 0；不把位置或长度记成传输量 |
| PR20 | 字节操作返回 `Count(n)` 但 `transferred` 与之不等 | host 拒绝结算并上报协议故障；不择一采信 |
| PR21 | 业务完成槽占满时发起 `Close` | 控制完成走独立预留，仍可发布；既有业务完成不被覆盖 |
| PR22 | 分别在已接纳请求尚未派送、已交给后端时启动引擎收尾 | 两种情况下请求都由原绑定结算；`shutdown` 前完成派送，之后不再调用该绑定的 `invoke`，最终回收等待全部发布和控制引用归还 |
| PR23 | host 完成接纳并调用 `invoke`；provider 尝试再次“接纳”或改写额度 | 无从表达：`invoke` 收到的已是 `AdmittedRequest`，记账字段不在 provider 可写范围内 |
| PR24 | 接纳被拒（容量不足） | `invoke` 完全不被调用；provider 侧无任何副作用，也不感知“曾有一次尝试” |
| PR25 | 已接纳，交接前 native 分配失败 | 未提交 I/O；清理后通过预留的完成存储发布一次原分配异常，进度为零；Async／Direct 均不见 `IOException`，槽与 credit 各回收一次 |
| PR26 | 命令已入队后唤醒失败；原请求已接受 `ab`，取消先锁存 | 退役路径结算一次 `Cancelled(2)`，保留后到的 I/O 原因；不能由 `invoke` 再发零进度完成 |
| PR27 | provider 违规让异常越过 `invoke`，已有未退役的原请求 | 停止新接纳并请求收尾；借用与 credit 保留。可信记录晚到则按原状态结算一次；没有证据时不报告完成或可销毁 |
| PR28 | 公共包装器关闭排空先发生 I/O 错误，再发生可捕获的程序错误（不经叶子文件装配） | 继续释放并进入 Closed；只发布一次原程序异常，不重做排空 |
| PR29 | 源是 `XabcdY` 的子视图 `abcd`，单次接纳上限为 2 | provider 获得视图 `ab`；只中转 2 字节一次，native 不接收托管地址或其他字节 |
| PR30 | 读 `ab` 后取消先锁存，dispatcher 尚未复制；另以旧代及重复记录验证交接 | 退役前目的区 `XXX` 未改；有效记录只复制一次得到 `abX`，再发布 `Cancelled(2)`；旧代或重复记录不写目的区、不释放任何新请求的缓冲 |
| PR31 | 用公共 `bindFile` 装配 A、B；Async 占用 A 槽时从 Direct 竞争；随后重复关闭 A；另在装配提交前注入失败 | 共享槽拒绝竞争；A 的关闭与别名状态一致，B 仍可用；失败装配的原资源由调用方释放一次 |
| PR32 | 两个绑定的请求分别满足各自额度，但首个请求未归还时两者之和超过引擎额度 | 第二个在接纳前得 `Busy(0)`，不分发、不占额度；首个退役并归还额度后，第二个可重新接纳 |
| PR33 | 分别固定预取消，以及已入队但许可尚未发放时由 token 或 fake clock 触发停止 | 预取消不分发；入队路径零数据系统调用，一次 `Cancelled(0)` 或 `TimedOut(0)`；通知安全注销 |
| PR34 | 初始游标 7，依次进行短成功 2、带进度失败 1、定位读与 `position` | 两个外观读取同一位置 10；查询本身无定位或排空，定位读不推进 |
| PR35 | 预取消 close、健康 abort、close 在无失败／已有失败时分别被 abort 升级；之后调用及观察旧结果 | 必要释放一次；close 保留首因，健康 abort 成功；Closed 后新调用成功，旧结果不变 |
| PR36 | 在公开作用域启动读并丢弃 `Operation`；创建者分别正常和异常退出，栅栏卡住原请求退役 | 先请求停止，退出等待借用归还与登记解除；保留原返回或原异常；仅取消观察者不动创建者的请求 |
| PR37 | 普通读写已决定成功，暂停 dispatcher 后注入取消 | 成功不改判；读前缀只复制一次，写不重做 |
| PR38 | 分别在 native ack 后、`publish` 封存前及封存后、`authorityRetired` 前注入通知与另一绑定的接纳 | 两段都未公开完成，原额度仍占用，超额请求不分发；封存前有效通知可安全进入旧权威，封存后不能进入。权威归还及接纳资源归还后才公开，同一调用者可继续同向 I/O |

## 14. 与既有文档的关系

| 文档 | 关系 |
| --- | --- |
| [异步接口 §2.7／2.8](../oros-io/async/interfaces.md#27-提供者与宿主接入责任) | 列出义务；本文给出满足义务的公共入口 |
| [异步接口 §5.1–5.6](../oros-io/async/interfaces.md#51-唯一入口顺序) | 规定入口次序与槽语义；provider 不得重排 |
| [Native Engine](native-io.md) | 本文的接入面约束该引擎的命令接纳与完成发布；队列算法不外溢到本文 |
| [平台资格](platform.md#3-四类接入资格) | 决定某个 provider 能否接入；本文只规定怎么接 |
| [包边界](packages.md#32-标准类型增强与可见性) | 规定可见性与依赖方向；本文不新增反向依赖 |
| [按资源种类装配](provider-resource-kinds.md) | 已签收增量的设计理由、实现迁移及 `P2-03` 验收追踪；本页是接入契约 |

本文设计完成不等于已有实现。扩展面的最终签名、稳定性承诺与最小 SDK 条件仍须在实现与验证之后确认；
在此之前，任何后端都不得以本文为依据宣称已经合规。

与第 [2](#2-三层可见性) 节的对应关系是明确的：那里的“稳定”是**设计要求**（据此设计分层与判据），
本节说明它**尚未成为承诺**（据此不得发布依赖）。两者不是互相否定的两个说法，而是同一件事的两个阶段。
