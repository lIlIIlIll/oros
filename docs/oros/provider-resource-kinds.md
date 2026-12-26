> 本页规定 R1／R2 和 `P2-03` 的义务；文末记录历史限定验证，不替代当前源码的独立验收。

# Oros Provider：按资源种类装配

服务于 [`P2-03` 原生 stream 资格](../engineering/IMPLEMENTATION_PLAN.md#p2p4沿依赖扩展)。范围是已取得的 TCP 连接及 OS pipe 端点的底层装配、收发、停止、半关闭和退役。前置 `P1-10` 已按收窄的 Linux 叶子文件范围签收；文件资源 M20 的两个 shutdown 窗口另见 `E-P2-037`，不计入本页的 TCP／OS pipe 资格；`P0-02` 公共注入面已由 `E-P0-011` 闭合。本提案拆分 [`TOOLS-STREAM`](../acceptance/TRACEABILITY.md#p2p4-范围与工作包分配)，沿用 [`NIO-HOST`／`NIO-NOTIFY`](../acceptance/TRACEABILITY.md#p1-能力族) 的宿主与通知义务，不继承文件 provider 的资源资格，也不把底层资格当成公开 `oros.net` 发布。

## 1. 规范增量

现有 `bindFile` 要求 `FileOperations = 511` 的全部九项，不能装配流。`socketpair(AF_UNIX, SOCK_STREAM)` 与 `pipe(2)` 的既有实测中，`pread`／`pwrite`／`lseek` 均报 `ESPIPE`，顺序读返回 2 字节。这是文件外观不适用的证据，不是 TCP、libuv 或取消退役的资格证据。[Native I/O §8](native-io.md#8-各资源映射) 已分列 TCP、OS pipe 和文件；[§12.1](native-io.md#121-验证范围) 的文件最小闭环明确不包含流。

本页保留已签收设计的取舍、迁移范围及验收追踪，不是第二套协议。接入契约以 [Provider §3／§12](provider.md#3-契约形状) 为准，
原生执行及资格边界见 [Native I/O §8](native-io.md#8-各资源映射) 和 [§12.8](native-io.md#128-流资格的独立证据)；
业务关闭与半关闭沿用[异步接口 §8](../oros-io/async/interfaces.md#8-flush半关闭与资源终结)。[D-001–D-007](../../DECISIONS.md#d-001复用官方工具链从公开接入面扩展) 保持有效。

R1 修订文件和流共用的公开完成时序，保留 [D-005](../../DECISIONS.md#d-005宿主掌管接纳交接后只等真实退役) 的计费与真实退役要求。R2 确定 [Linux 混合装配](native-io.md#11-linux-混合装配) 的宿主所有权。其他已签收设计不变。

## 2. 资源种类与能力

**选显式种类 `File`／`Stream`，不从位集推断。** 资源种类决定槽模型、完成结果及终结规则；位集只描述该种类实际提供哪些操作。同样的顺序读写不能据此推断共享游标、双工或 EOF 语义。代价是宿主状态多一个内部种类，装配多一张校验表。装配方法已经提供种类：`bindFile` 固定 `File`，`bindStream` 固定 `Stream`；调用方不再传第二份 kind。首版没有 `Datagram` 枚举成员，也没有通用 `bind(kind, …)`。

`CapabilitySet` 保留 `(operations, maxPayloadBytes, maxNativeBytes)`，以**资源剖面**校验最小必需操作和允许操作。下表每个流剖面的允许集即必需集；方向不是调用时才探测的可选项。

| 种类／剖面 | 必需操作 | 公开外观与槽 |
| --- | --- | --- |
| `File`（原样） | `ReadSeq`、`ReadAt`、`WriteSeq`、`WriteAt`、`Seek`、`Position`、`Length`、`Flush`、`Close` | `FileViews`；共享游标与唯一普通槽。保留现有「包含全部九位」判定，多余位不授予外观或路由。 |
| `Stream`／只读 | `ReadSeq`、`Close` | OS pipe 读端；只提供读能力，独立读槽。 |
| `Stream`／只写 | `WriteSeq`、`ShutdownWrite`、`Close` | OS pipe 写端；只提供写及半关闭能力，共用写槽。 |
| `Stream`／双工 | `ReadSeq`、`WriteSeq`、`ShutdownWrite`、`Close` | 已连接 TCP；一个读槽、一个写槽，共享一个资源终结槽。 |

`OperationKind` 在 `provider.md` §3.7 是无载荷语义标识；当前 `contracts.cj` 只有 `OperationRequest` 和整文件掩码，并无对应公开 enum。实现增量在 `OperationRequest` 末尾追加 `ShutdownWrite`，不引入第二份公开操作枚举。为外部 provider 增加三个 `CapabilitySet` 命名掩码 `StreamReadOperations`／`StreamWriteOperations`／`StreamDuplexOperations`；分别由上表构成，使用 `ReadSeq` 位 0、`WriteSeq` 位 2、`Close` 位 8 和新增 `ShutdownWrite` 位 9。`FileOperations` 仍为 511。流不声明 `Flush`、At 操作、定位、长度或未知位；`ReadSeq`／`WriteSeq` 不维护逻辑游标。

`ProviderEngine.bindStream` 先匹配完整流掩码并检查 `maxPayloadBytes > 0`、`maxNativeBytes ≥ 0`。不匹配（如带 `Seek`、只声明 `Close`、写端缺 `ShutdownWrite`）同步抛 `IllegalArgumentException`，先于绑定身份／控制槽预留和 `attach`；既不转移句柄，也不分发。合法声明再走 [Provider §3.1](provider.md#31-取得扩展面) 的单绑定、提交和回滚：已停止是 `Closed(0)`，控制槽耗尽是 `Busy(0)`，重复绑定是 `IllegalStateException`。`attach` 中的失败清理临时状态；进入 `attach` 后若宿主拒绝提交，只调用 `AttachedProvider.shutdown` 清理临时状态，不派发 `Close`，原端点仍由装配方释放。宿主核对声明，不探测真实句柄功能；虚报能力由平台资格轨迹拒绝。

## 3. 公开装配与接纳

保留 `bindFile`。以下只列新增外观签名；读、写、半关闭和资源终结成员沿用[异步接口 §3](../oros-io/async/interfaces.md#3-完整能力声明与契约) 的定义。

```cangjie
// ProviderEngine 新增成员
public func bindStream(binding: ProviderBinding, capabilities: CapabilitySet): StreamViews

public struct StreamViews {
    public let async: AsyncStream
    public let direct: DirectStream
}

public class AsyncStream <: AsyncResource {
    public let reader: Option<AsyncReader>
    public let writer: Option<AsyncStreamWriter>
}

public class DirectStream <: DirectResource {
    public let reader: Option<DirectReader>
    public let writer: Option<DirectStreamWriter>
}

public interface AsyncStreamWriter <: AsyncWriter & AsyncWriteShutdown
public interface DirectStreamWriter <: DirectWriter & DirectWriteShutdown
```

两个外观和取出的方向能力共用一个绑定；只有资源外观暴露 `close`／`abort`／`isClosed`。不存在的方向由 `None` 表示，取出的方向能力没有定位、长度等成员，不返回一个运行时才拒绝读写的空实现。四个基础读写接口按既有规范在 `oros.io` 补齐；不再定义 `AsyncResource`／`DirectResource`、`AsyncWriteShutdown`／`DirectWriteShutdown` 或共享字节、取消、时钟和操作类型。`StreamViews` 是 Oros 受管能力的组合，不是 `std.net.TcpSocket`、`std.io` 或内存管道的平行实现，符合 D-001／D-002。

| 情形 | 发生位置和公开结果 |
| --- | --- |
| 错误能力声明／不支持的操作 | 声明在装配期同步失败；合法外观上不支持的成员不存在。两者都不到 `invoke`，不在普通调用中报 `Busy` 或 `IllegalStateException`。 |
| 真实容量不足（槽、普通 credit、字节额度） | 宿主接纳前拒绝、无 `invoke`；Async 返回已完成的 `Busy(0)`，Direct 在调用内抛 `Busy(0)`。 |
| 分配失败或程序错误 | 未接纳时撤销临时预留并传播原异常；已接纳、未交接时清理后经预留存储发布原异常；已交接只能由原退役路径结算。未获准的调用上下文仍在接纳前抛 `IllegalStateException`，它不表示能力缺项。 |

两前端进入同一宿主接纳、分发和结算路径；Async 热启动，Direct 在原任务协作等待共同结果，不要求新建公开 `Operation`。按[异步接口 §5.1、§5.4](../oros-io/async/interfaces.md#51-唯一入口顺序)保留参数／上下文、生命周期、空请求、槽、停止、后端的入口次序。空读写在健康方向立即返回 0；非空数据调用由宿主截取至 `maxPayloadBytes`，不复制，读目的区后缀不借出。超界的**派发载荷**不允许，原用户视图较大本身不等于拒绝；整段工具另行接纳下一前缀。

非空数据请求和首次接纳的 `shutdownWrite` 各占一个槽及一个普通完成 credit。单向绑定每请求预留整个 `maxNativeBytes`；双工为读预留 `floor(maxNativeBytes / 2)`，写使用余量。两级账本由宿主同锁扣还；方向槽均空闲且引擎额度足够时可并行。native adapter 装配前须核对固定预留能容纳最大前缀及请求、完成和停止状态；不足是配置错误，不伪报 `Busy`。零 native 预算只用于不需这类存储的实现；内核缓冲、线程栈和第三方库内部内存不计入该预留。终结控制预留不借普通 credit。

### 3.1 R2：Linux 混合装配

`LinuxEngine` 和 `LinuxStreamEngine` 的独立入口各拥有自己的宿主；需要共享额度时使用 `LinuxCombined`。
采用 `oros_linux` 组合入口，拥有唯一宿主并装配包内文件 driver 和流 driver。两者分别用同一 `ProviderEngine` 的 `bindFile`／`bindStream`，
保留各自的执行器、队列和通知。独立入口可保留；不引入通用依赖注入接口，也不把流塞进文件 worker。

两侧就绪后才发布组合引擎；部分初始化失败由组合入口逆序回滚，等待已启动线程退出。单绑定关闭不影响另一侧；通知硬故障先停共享接纳，再由组合入口统一收尾。
两侧 dispatcher 在宿主收尾期间持续 drain。`ProviderEngine.shutdown` 返回后，组合入口负责两侧最终 native 退出；组合 `shutdown` 只在两侧 join 确认已消费且最终引用归还后放行。
验收从该入口装配真实文件和 TCP／OS pipe；独立宿主、托管替身或单 lane 探针不算混合证据。

## 4. 停止、半关闭与释放

资源状态和写方向状态互相独立，沿用[异步接口 §8](../oros-io/async/interfaces.md#8-flush半关闭与资源终结)：资源为 `Open → Closing/Aborting → Closed`；可写方向为 `Open → Finishing → Finished`。业务 EOF 是对端正常结束被读请求观察到，不把本端置为 `Closed`。

- **请求停止。** token、deadline、显式取消、作用域退出和资源终结走同一请求权威。停止先赢则不发起数据调用，许可先赢则按首次锁存类别与最终实际量结算，成功已决定则晚停止不改判。通知只唤醒。读侧撤销本次读关注或在 loop 上调用 `read_stop`；写侧撤销未提交的尝试，或按平台契约请求取消已提交的写。两者共用停止协议，不共用 native 动作，单方向取消不得关闭双工句柄，也不得取消另一方向。取消不可用或失败时等待原系统操作或回调真实退役。
- **半关闭。** `ShutdownWrite` 是普通写槽操作，`StopState.termination = None`；不新增 `TerminationMode`，不占全资源终结槽。写槽忙则立即 `Busy(0)`，接纳前预取消／过期不进入 `Finishing`。接纳时进入 `Finishing`；在宿主提交公开结果时转 `Finished`，成功、失败和接纳后取消均如此。叶子流无用户态待排空队列，先前写已退役，不重放已接受前缀。TCP 用 `shutdown(SHUT_WR)` 或已证明等价的操作；OS pipe 写端释放该绑定拥有的写端，不关闭另一端，只有最后一个写端关闭且缓冲读尽才 EOF。停止先于提交时可只结束本层方向，不保证对端见 EOF；若已提交则等真实退役并记录是否已消费句柄所有权，全关闭不得重复释放。成功返回 `Unit`，顶层进度为 0。`Finished` 后新写（含空写）为 `Closed(0)`，资源仍 Open 时重复半关闭不分发；双工读侧及 `isClosed=false` 不变。
- **全关闭。** `TerminationMode.Close`／`Abort` 仅用于整个资源，仍派送 `OperationRequest.Close`。宿主停止两方向新接纳，向活动请求送 `Closed` 意图，等两个普通槽及分发帧退役，再使用独立控制预留派送终结。`forbidsDrain` 约束额外排空，不表示数据已退役，也不允许跳过释放。原始 TCP／OS pipe 都没有本层 pending，正常 `Close` 不 flush、不隐式调用 `shutdown(SHUT_WR)`、不等待对端 EOF 或确认；关闭本端拥有且尚未释放的句柄，等待本地真实关闭证明。`Abort` 禁排空，但仍走必要释放；不承诺 TCP 复位或撤回已经接受的数据。`Close` 中遇到取消、过期或升级，沿用首次原因及 `causes` 政策，释放一次且顶层进度为 0。若全关闭赶上 `Finishing`，半关闭请求按原权威结算，资源终结接管余下释放，不重复发半关闭请求。装配仅接受专有端点，借用或共享句柄不进入本剖面。

### 4.1 装配时预留终结路径

| 预留方 | 绑定提交前准备的状态 | 终结时如何使用 |
| --- | --- | --- |
| 宿主／每引擎 | 有界绑定槽表，`stopping`／`stopped` 谓词和唤醒状态，一份不带取消动作的已完成成功结果 | `shutdown` 同锁停接纳并标记已提交的槽；不构造活动请求清单或绑定快照。晚提交由同一把锁拒绝，已进入装配的槽保留到回滚完成。`Closed` 后的新 close／abort 使用预留的成功结果，不重放旧异常。 |
| 宿主／每绑定 | 一个终结 `Admission`（含停止及发布状态）、close 与 abort 的结果单元、终结序号余量、调度及退役所需的工作节点；终结任务在提交前启动，等待绑定提交或回滚 | 首次终结原子取得该单元，填入下一个序号及调用者归属、挂起许可和终结意图；不调用 `CompletionStorage.prepare()`，不新建 `Operation` 或 `Admission`，不在发布后临时 `spawn` 退绑定任务。终结任务在自己的普通槽和分发帧退役后派发 `Close`，再收拢本绑定；等待晚完成不阻塞其他绑定。 |
| 流 adapter／每原生端点与引擎 | 端点的终结控制项、独立命令位置与完成记录、句柄释放及回调状态；引擎另留 quiescent 屏障与最终退出确认存储 | 用预留控制项关闭剩余句柄并记录真实释放结果，不从普通额度借空间，不因准备记录失败再等待一个不会到达的回调。 |

任何预留失败都在提交前撤销临时状态，保留原失败，不发布外观。回滚在宿主锁内唤醒未提交的终结任务，锁外等待其退出，再按 §2 清理已取得的临时 adapter 状态；不派发 `Close`。以 `maxBindings` 限制已提交和装配中的终结单元与任务总量，槽未退役不复用。普通接纳不得消耗给尚未开始的终结保留的序号余量；终结仍按实际接纳次序取号，不在装配时发号。不向业务层开放分配或调度注入点。
预备凭据的序号、归属和上下文用 host 私有的一次初始化槽，在首次终结派送前填入；对 provider 仍只读，不暴露 setter。

首次显式终结通过参数及上下文校验后，先锁存终结意图，再安装作用域登记，随后处理 token 和时钟。引擎在初始化时取得稳定时钟域；校验域不调用外部 `Clock.now()`。若读时钟或安装任何登记抛出可捕获的 `Exception`／`Error`，保留首个原对象并禁排空。终结任务等待安装退出并清理已安装部分，随后照常请求停止、等原请求退役并释放句柄。若未能建立作用域登记，首次调用本身在有效的可挂起上下文用预留等待状态等终结退役，Async 返回已完成结果、Direct 抛同一原异常；不能留下未登记的后台清理。若已有登记则保留至终结退役，Async 可先返回原 `Operation`。发布只写预留结果，原异常按异步 §8.3 不另附 I/O `causes`。重复终结只观察首次结果，不登记新的所有者。

文件与流共同遵循 [Provider §3 的时钟回调等待边界](provider.md)：在首次终结登记内部，可能还需本次 `Closed` 的同绑定未决请求不能同步等待；另一绑定和已经封存的结果不因共享宿主而受限。这不改变任一 lane 自己的原请求、失败原因或实际退役顺序。

必要的停止投递与退役不能依赖临时分配：通知登记时备好投递节点，在锁内只标记预留节点，锁外通知，注销等待已进入回调退出；不得在收尾时为快照复制新的数组。

`ProviderEngine.shutdown` 只走上述宿主预留路径：同锁启动所有尚未开始的绑定终结，进行中的 close／abort 延续原路径。故障 dispatcher 只发同一停止信号，不自行等待；引擎驱动的 abort 不登记调用者作用域。最后一个绑定脱离、在途装配清空及宿主相关引用归还后，宿主设 `stopped`，只结束 `ProviderEngine.shutdown`。组合入口另有退出完成谓词，按 [Native I/O §1.1](native-io.md#11-linux-混合装配) 等两侧真实 join 确认和最终控制引用归还后，才放行等待组合 `shutdown` 的调用者。

文件绑定也采用同一宿主预留路径，避免单个文件发生可捕获的托管分配故障时截断流收尾；文件 adapter 保持原生释放及分配失败清理。不承诺从不可恢复的 SDK／进程故障返回。

### 4.2 非阻塞提交许可

**首个平台切片。** [INFERENCE] 选 Linux x86_64 的独占非阻塞描述符；`poll` 只等待已接纳方向及独立控制唤醒。步骤与 [Provider §3.9](provider.md#39-提交与终结仲裁) 的单次委托共用同一个请求权威：

1. 每次**数据**系统调用前，后端私有的 `tryClaimAttempt` 与 `offerStop` 在同一个权威上原子竞争。一次许可只授权一次尝试；`poll` 就绪、通知或读停止快照都不是许可。锁在系统调用前释放。该次许可先得时，原调用可以在随后停止锁存后才进入内核，仍须等它实际返回。
2. `EAGAIN`／无进度 `EINTR` 使该次许可失效，不锁存成功或失败。若仍需重试，回到等就绪或再次领取许可；这不是新接纳、新委托或新请求代际。若停止先于下一次领取，该次调用不得启动，即使就绪消息已到。
3. 正数前缀、真正的 EOF 或不可重试错误得到候选结果，在原权威上决定最终类别并保存实际量；禁止为了填满请求另发数据调用。停止撤销空闲就绪等待，不等对端继续读。关闭不采用阻塞 linger；TCP／pipe 各自须证明对端断开返回 I/O 结果，而非由 `SIGPIPE` 终止进程。不把文件的阻塞 worker 路径套给流。

这补充的是同一非阻塞原请求内的再次提交许可；不改变文件许可规则、半关闭单次提交或全资源必要释放的仲裁。

[INFERENCE] libuv 是独立候选，不假定 `uv_cancel` 能取消 stream write。若 backend 只能先启动整句柄关闭才能使阻塞于背压的写退役，而宿主又先等该请求退役才派送 `Close`，该 backend 在本协议下**不合格**；不能改为等待对端主动腾出空间。引擎收尾须分别证明本端请求、句柄和线程退役；不能用对端关闭作为前置。

## 5. 进度、EOF 与退役

**读。** 非空请求最多激活本资源当前唯一读方向；无读请求不注册业务读、不给下次读预取数据或私设队列。libuv 的 `nread=0` 是暂未交付字节，既不完成操作，也不写目的区；`UV_EOF` 才是该路径上的正常读终态。POSIX 后端则把非空 `read` 的真实返回 0 当 EOF，把 `EAGAIN` 当暂未就绪。正数前缀即结束这一次读，不等凑满。EOF 成功复用既有 `Count(0)`，对应当前 `Completion(0, transferred: 0, value: 0)` 的形状；不新增完成状态，`UnexpectedEof` 仍由 `readExact` 等整段工具产生。实际看见 EOF 时可锁存业务读终态，但不覆盖已经胜出的停止；后续非空读仍遵守本端生命周期、槽、预停止的入口次序。通知连接的 EOF 不进入业务读状态。

**写。** 精确进度是原请求在本传输边界实际接受的前缀，不是中转复制量、TCP 对端收取量或持久化证明。POSIX 路线记录每次实际系统调用结果；对使用 `uv_write` 的候选，提交返回 0 只表示接纳，**每个写回调**（成功、失败或取消）必须当场读取 `uv_write_nwritten`，把量和原生 status 写入同代完成记录，不在回调外补读、不查私有字段、不以队列长度差值推算。取消先胜而原请求晚报 2 字节时，公开 `Cancelled(2)`，不重写前缀；在非空写上，确认已接受 0 字节的零成功走 `WriteZero`，不发布为成功。缺 accessor 且无等价精确入口，启用前拒绝该后端并报告「无法取得进度」，不交付写外观。运行中若失去可信计数，停接纳并走协议故障收尾；不发伪造的 `IOException.transferred`，不以未知量为零释放依赖可信结算的借用或额度。

### 5.1 首因与后到错误

扩展既有 `Completion`，不改 `ProviderHost.publish`、`Completion` 现有构造签名或 `IOException` 的归属。新增失败工厂；元组依次为 `(kind, nativeStatus, transferred)`，从第一项到第三项按实际记录顺序填写，不留空洞。

```cangjie
// Completion 新增成员
public static func forIOFailure(
    kind: Int32, transferred: Int64, nativeStatus!: Int32 = 0,
    later1!: Option<(Int32, Int32, Int64)> = None,
    later2!: Option<(Int32, Int32, Int64)> = None,
    later3!: Option<(Int32, Int32, Int64)> = None
): Completion
```

该工厂用于流普通请求的 I/O 失败，包括 `ShutdownWrite`。`kind` 为权威锁存的首因，`nativeStatus` 为**该首因**的原生码（宿主取消等无原生码时为 0），`transferred` 为原请求退役时的最终精确量。native 记录用固定宽度字段分别保存首因、最终量与按序的后到原因；不把后到错误塞进 `wakeError`，也不把 I/O 失败冒充 `raised`。首个流后端每代请求最多保留一次已发布命令的唤醒硬错、一次停止动作的真实 I/O 硬错和一次原请求的最终 I/O 错误。重复通知合并，`EAGAIN`／可重试 `EINTR` 和表示「未取消」的回执不作为 I/O 原因。若后续 adapter 不能用该上限保真，须先扩展载体才能获资格，不得截断。

记录由原请求的唯一退役路径封存。命令唤醒的有界提交结果须在本代完成记录可见前交给该路径；停止动作同样须完成或确认不再执行。各来源在同一请求的同步协议内记录顺序，消费方不拿到还可能改写的原因列表。若首因就是某一来源的硬错，该事件不再列入 `later`。已决定的成功不等迟来通知来改判。

dispatcher 在复制或 ack 前核验原生记录的身份、退役、结果、原因数量及编码和计数范围；将值内联写入已预留的完成单元，分发、清理和发布不构造异常对象或数组。宿主 `publish` 也校验跨包记录：原因槽不得留空洞，子原因的量不得超过本次总量，原对象通道或成功记录不得携带原因。观察时复用 `IOException`：顶层 `kind`、`nativeStatus`、`transferred` 分别取上述三个值，`causes` 按记录顺序物化后到原因。子原因只标其实际进度（如唤醒错误为 0），不加到顶层。成功先锁存时仍发布成功且 `causes` 为空；原 `Exception`／`Error` 用既有原对象通道。全资源 close／abort 继续使用既有关闭异常政策，不经此工厂合并。

例：原请求已接受 `ab`，取消在最终结果锁存前胜出，之后记录到命令唤醒 `EIO`。唯一公开结果为 `Cancelled(2)`，顶层原生码为 0，`causes` 含 `Other`／`EIO`、进度 0；重观测不会提交第二次写。这是 [Provider PR26](provider.md#13-规范轨迹) 的目标断言，不声称已复现该原生交错。

### 5.2 交付与退役

**退役。** `read_stop` 返回、取消已确认、关闭函数返回都不是证明。native 按请求身份和代际保持缓冲直到没有未决 I/O、已提交读或回调引用；读 stop 之后须核对已消费量以及可交付的同一前缀，不能把已消费的正数丢弃。POSIX 需要证明最后一次系统调用返回且就绪队列不能再访问该代；libuv 需要证明实际回调退出并解除该代后续访问，写记录在 accessor 已读取且回调退出后才可交接。对已入队并委托的请求，顺序为：

1. 原请求及数据回调退役，生成唯一的可信 native 完成记录。dispatcher 核对 epoch、身份、方向、代际、退役标记及 `0 ≤ k ≤ requestBytes`，只消费一次；读仅复制前缀 `k`，后缀不变，哪怕最终报取消或失败。native 不保留托管地址，写复制一次入 native，读复制一次出 native。
2. 归还数据存储引用、注销 provider 停止通知并等待已进入的通知退出，完成记录 `ack`。ack 只还记录，不能复用请求权威控制块，也不返还宿主普通 credit、槽或字节额度。
3. `publish` 验证并封存唯一结果，关闭旧停止路由并收拢 token／时钟通知。不解除公开借用，不恢复观察者；`isCompleted=false`，`await`／Direct 继续等待。
4. adapter 实际归还权威控制块后调用 `authorityRetired`。宿主先归还两级字节额度、普通 credit、方向槽和公开借用，再在同一结算提交中公开结果；公开提交后归还作用域登记，不等观察者运行。文件和流共用此时序。未入队无 native ack；未委托则清理完成后由 `publish` 直接公开。

同一任务在 `await`／Direct 返回或抛出后立即续发同向操作，不会因旧请求得到 `Busy(0)`；其他竞争者、容量不足或关闭仍可导致相应拒绝。整段工具不为旧请求做等待或重试。两个 host 方法签名不变；adapter 不能等公开完成才归还权威。

`ProviderEngine.shutdown` 停止新绑定和数据接纳，收拢已进入的装配，已接纳请求仍交由原绑定结算。绑定关闭、所有 `invoke` 返回、公开完成和控制引用归还后，宿主才算收尾完成。native 集成方保持 dispatcher drain，观察本地关闭证明、`native-quiescent` 及真实 join 确认后才报告可销毁；业务对端可以保持打开。通知断连同步停接纳，按[故障 drain 协议](native-io.md#5-loopback-通知协议)收尾，不丢原请求。

## 6. 文件路径与迁移

| 位置 | 后续实现改动与不变量 |
| --- | --- |
| [`contracts.cj`](../../src/core/src/io/contracts.cj) | `OperationRequest` 仅追加 `ShutdownWrite`，不改变旧分支或其载荷；新增流掩码和 §3 新声明。`Completion` 增加 §5.1 的公开失败工厂和内联原因表示，既有构造、字段与文件观察结果不变。`Admission` 的序号和归属由宿主私有初始化，对 provider 的读取方式不变；`CapabilitySet` 构造、`AdmittedRequest`／`ProviderBinding`／`AttachedProvider`／`ProviderHost`、`StopState`／`TerminationMode`、`EngineLimits` 不改公开签名。既有消费者若穷举 `OperationRequest`，重编时须显式处理新增分支；文件 adapter 应视其为不可能收到的协议违约。新旧制品不承诺二进制混用。 |
| [`engine.cj`](../../src/core/src/io/engine.cj) | 文件和流共用 `publish` 封存与 `authorityRetired` 公开结算；公开结果前归还接纳资源，`ShutdownWrite` 在同一提交中置 `Finished`。文件保持单槽、定位、进度、额度和错误分类；文件首次终结预留仍按 §4.1。`FileViews`／`AsyncFile`／`DirectFile` 签名不变。 |
| [`linux.cj`](../../src/platforms/linux/src/linux.cj) 与 [`stream.cj`](../../src/platforms/linux/src/stream.cj) | 组合入口统一拥有宿主和两个 driver；保留各自 native 执行模型、数据路径与 ABI。旧独立入口保留；文件穷举分派不把 `ShutdownWrite` 映射成文件动作。 |
| 文件回归 | 保留既有 69 场景。`credit-after-ack`、`nm-m36-byte-peak` 及 M36 改为区分封存与公开完成；连续短传输在同一作用域内直接续发，不等 `spawnScoped` 退出。迁移 [`three-observers`](../../tests/consumer/src/scope_matrix.cj#L59) 及 M11：用既有 `BeforeDrain`／`AfterPublish` 两段栅栏，保留原三观察者与取消断言，再加仅在封存后发起的第四个 `await`。`scripts/matrix.py` 分别验 M11 的登记、恢复与结果顺序以及 M36 的额度轨迹。历史结果仍绑定旧源码，M20 缺口不变。 |

## 7. 义务、实现、断言、证据

以下归 `P2-03`，表中实现与断言是验收定位；既有证据见 §11，R1／R2 已在 Linux POSIX 流资格中实测。证据绑定同一源码、SDK、平台、架构、后端与容量配置。计划组：`H`＝`E-P2-03-HOST`，`T`＝`E-P2-03-TCP`，`P`＝`E-P2-03-OSPIPE`，`D`＝`E-P2-03-DAILY`，`K`＝`E-P2-03-PACK`，`X`＝`E-P2-03-MIXED`。`T`／`P` 分资源、平台与后端取证；`X` 走生产组合入口。

运行场景放 [`tests/consumer/src`](../../tests/consumer/src)，接入消费包分派和 `scripts/validate.sh`；负编译夹具进 `tests/consumer/negative/`。场景名对应原始 `<场景>.log`。`D` 用指定 Daily 执行 `bash scripts/validate.sh <new-evidence-dir>`，`K` 用 `bash scripts/validate_packaging.sh <new-evidence-dir>`。`H`／`T`／`P`／`X` 在 Daily 入口分别记宿主、TCP、OS pipe 和混合轨迹；额外平台或 libuv 单独保留外部构建与探针日志。留存命令、夹具配置、原始事件和返回码；混合轨迹不进入文件 M1–M36。

| 义务 ID／规范来源 | 实现位置及分支 | 场景与断言 | 证据组／事件 |
| --- | --- | --- | --- |
| `SR-BIND` · Provider §3.1／PR14 | `engine.cj` `bindStream` 掩码校验、绑定事务 | `stream-bind`：三类合法掩码各 attach 一次；额外 `Seek`、未知位、只写缺半关闭、负额度均 `IllegalArgumentException`，attach／invoke／占终结槽均为零，随后合法绑定成功 | H：`invalid-before-attach`、三个 `profile-committed` |
| `SR-OWNER` · Provider §3.1／PR16、PR31 | `engine.cj` 共用绑定守卫与提交回滚；`stream.cj`／`ol_stream.c` 管理未提交 fd | `stream-bind`：同一对象经 `bindStream` 提交后，同入口及跨 `bindFile` 均拒绝且 attach 仍为 1。`stream-mixed-bind-rollback`：真实 TCP 和 OS pipe 在实际 attach 后输给 shutdown，调用方取回原 flags 和未读字节，同一 fd 可重接管 | `E-P2-058`；矩阵分开门控守卫与回滚。 |
| `SR-SURFACE` · Provider §2／§12、D-001／D-002 | `contracts.cj` 的共享接口与 `engine.cj` 的 `StreamViews` | `stream-bind` 断言 Async／Direct 各自的只读、只写和双工投影；`stream-surface-negative` 逐一拒绝两个资源外观的 `seek`、`length`、`readAt`、`writeAt`、`flush`；`budget-negative` 拒绝伪造 `AdmittedRequest` | `E-P2-038`；矩阵独立门控方向和逐成员诊断 |
| `SR-CONTEXT` · Provider §3.3／§7、Async §5.1 | `engine.cj` `start` 入口／`dispatch` | `stream-admission`：未获准上下文同步抛 `IllegalStateException` 且零分发；已停接纳后连空读和新绑定也失败为 `Closed(0)`；健康空读写不分发 | H：`no-scope invoke=0`、`empty-open`、`empty-closed` |
| `SR-SLOT` · Provider §3.3、Async §5.4 | `engine.cj` 普通槽选择、`returnBudget` | `stream-admission`：双工两个方向各接纳一次；Async 占读槽时 Direct 第二读 `Busy(0)`，无二次分发；写与半关闭同样争同一槽 | H：`read=1 write=1`、`same-direction invoke-delta=0` |
| `SR-BUDGET` · Provider §3.3／PR32、Native §4 | `engine.cj` 绑定／引擎同锁计费；独立 `Close` 预留 | `stream-admission`：两份 credit 但共享字节只够一项时，第二绑定只因引擎字节额度 `Busy(0)` 且无分发；普通完成容量为 1 的独立轮次，控制终结仍完成且不覆盖原记录。真实混合另见 `SR-MIXED` | H／T／P：拒绝归因、预留峰值、独立控制计数 |
| `SR-ALLOC` · Provider §3.2／PR25 | `engine.cj` 接纳储备；`src/platforms/linux/src/stream.cj` 委托前失败销毁并结算 | `stream-allocation`：真实 TCP 上的 native 存储失败与分开注入的托管 `Error` 保持原对象；已取得的 native 请求销毁后才交付结果，两条失败代际均无 submit／ack，随后同一读槽和唯一 credit 成功交付 `aX` | `E-P2-042`，矩阵 `SR-ALLOC`；未模拟进程级不可恢复的堆耗尽。 |
| `SR-STOP` · Provider §3.9／PR02、PR37、Native §7 | `engine.cj` `requestStop`／`delegate`、`ol_stream.c` 许可仲裁 | `stream-permit-tcp`／`stream-permit-pipe`：Async 在首次许可前取消，零 syscall、`Cancelled(0)`，原 peer 字节由下一代接收；另一个 Direct 读在 native ack 后、公开前取消仍成功 | `E-P2-049`，两种真实资源及分方向顺序见 `SR-STOP`；写侧已许可后停止见 `SR-WRITE`。 |
| `SR-RETRY` · Provider §3.9、Native §6–7、本文 §4.2 | `ol_stream.c` 许可仲裁；`EAGAIN`／`EINTR` 使旧许可失效 | `stream-permit-tcp`／`stream-permit-pipe`：真实 read EAGAIN，停止先胜只有一次调用，下一次许可先胜则恰两次并得 `Cancelled(1)`。`stream-write-retries`：真实满 OS pipe 上固定同样两种胜序，取消无前缀或对端仅得 `b`。`stream-read-interrupt`／`stream-write-retries` 在 syscall 接缝注入零进度 EINTR，证明重取许可后才调用、取消先胜时保留未消费字节 | `E-P2-049`／`E-P2-055`；EINTR 是针对边界注入，非真实信号触发。 |
| `SR-CLOCK` · Provider §5／§8、Native NE10 | `engine.cj` `checkDeadline`／`register`／`cancelSources`，`stream.cj` 单一委托权威 | `stream-clock-tcp`／`stream-clock-pipe`：正读栅栏确认已消费 `ab`，推进宿主 `ManualClock`，先保持 pending 和原目的区，后结算 `TimedOut(2)`／`abX`。异域 deadline 在两个外观均零分发；正常读注销尚未触发的 alarm，推进旧 deadline 时下一代仍 pending，收到 `d` 后成功 | `E-P2-038`；矩阵分别门控登记、到期、注销、无旧触发和下一代结果 |
| `SR-STREAM-ISOLATION` · Provider §3.1／§3.2、Native §8 | `ol_stream.c` 启动预留 bounded poll 快照，轮询所有在途方向；未就绪等待不占其他请求的许可 | `stream-independent-reads`：真实 TCP 先接纳且等待数据，后来提交的 OS pipe 先读到 `bX` 并释放绑定，首代仍 pending／`XX`；TCP 后独立读 `aX` | `E-P2-055`；旧源码在同一场景等待管道退役超时。 |
| `SR-EOF` · Native §3／§8、Provider §3.5、Async §3.3 | `ol_stream.c` 撤销无进度尝试许可／真实 EOF、`stream.cj` 交付 | `stream-read-eof`／`stream-read-eof-pipe`：真正 EAGAIN 后检查同代仍 pending 且目的区 `XXX`；对端写 `ab` 后该代精确交付 `abX`，对端关闭后下一次非空读返回 0 且不修改目的区 | `E-P2-044`；矩阵核对内核资源种类、fd、代际、EAGAIN→pending→读取→ack 顺序。未覆盖 `readExact` 与 libuv。 |
| `SR-NOPREFETCH` · Native §3／§4 | `ol_stream.c` 读关注仅随本代请求启停 | `stream-lane`：对端分别写入 `ab`／`cd` 后各等待 native idle poll 轮次，再提交 key=100／101、size=2 的读请求；每个无请求区间的读登记与业务 read syscall 差为 0，首代只交付 `ab`，次代才交付 `cd` | 矩阵 `SR-NOPREFETCH` 精确门控 `idle-rounds`、`no-request-polls=0`、`no-request-reads=0`、两代 key／长度／实量与对应 poll 登记；`E-P2-022` |
| `SR-WRITE` · Native §3／NE05、D-004、D-005 | `ol_stream.c` 正实量采集与停止／结算原子仲裁；test-only 真实 TCP 写后栅栏 | 矩阵 `SR-WRITE` 门控 `stream-write-progress` 的完整 3 字节接受量／对端前缀，`stream-write-stop-partial` 的 TCP 双哨兵子视图、真实 `0 < k < n` 发送、停止胜出 `Cancelled(k)` 与对端恰好 `k` 字节后 EOF，`stream-write-zero` 的 test-only 非空写零结果→`WriteZero(0)`／后续写复用，以及 `stream-write-backpressure-error` 的真实 TCP 发送队列填满、`EAGAIN` 时操作仍未完成、RST 后 `Other`／零进度／实际 native errno（本轮 `ECONNRESET=104`），再加 `pipe-lane` 的真实 `n > PIPE_BUF` 短写／同前缀 | H／T／P：完整写、TCP 子视图／部分写交错、零写分类、背压后终态错误和 Linux pipe 短写分别由各自事件门控；不据此外推所有停止交错 |
| `SR-LATE-CAUSE` · Provider §3.5／PR26、Async §5.2 | `ol_stream.c` 同代封存分类、正 errno、独立量；`stream.cj` ack 前校验 | `stream-cause-partial`：一次真实 TCP 短发和实际断开的命令通道，Async 两次见 `Cancelled(k)`、首因原生码 0、单子原因 EBADF(0)，对端得恰好相同前缀。`stream-cause-reset`：Direct 停止首因 `Cancelled(0)`，后到 EBADF(0)、真实 ECONNRESET(0) 按序。`notify-lane`：无停止时真实 EPIPE 是首因，EBADF 在后 | `E-P2-054`；探针核对代际只提交一次，文件 lane 的 `wakeError` 观察值保持不变。 |
| `SR-UNKNOWN` · Provider §3.5／§9、Native §3 | `stream.cj` 按身份核对当前记录及合法进度；协议故障停止接纳、保留不可信权威，预启动任务收尾其他可信请求 | `stream-unknown-progress`：真实 TCP 读消耗 2 字节，测试层只隐去同代量；空读、新绑定被拒，另一可信代际 `Closed(0)` 并释放其 fd。坏代无 ack／复制／公开，等待 shutdown 已进入且另过 250 ms 仍保持 1 credit／4096 bytes、`XXX` 与 fd | `E-P2-047`／`E-P2-051`；8 秒是 watchdog 上限，不是保持量证据的采样间隔。未启用的替代后端仍须单独证明能取得精确量。 |
| `SR-READ-RETIRE` · Native §3／§6／I3、PR30 | `ol_stream.c` 原 syscall 退役；`stream.cj` ack 前仅复制经验证前缀 | `stream-read-stop`：真实 TCP／OS pipe 在 native 已消费 2、尚未退役时目的区 `XXX`；ack 栅栏内 `abX` 已交付、操作仍 pending；最终 `Cancelled(2)`，下一代读 `c`；TCP 反向写 `z`，pipe 另端写 `d` | `E-P2-057`；`E-P2-037` 单独验证宿主权威归还／公开时序。 |
| `SR-COPY` · Native §6／I1–I4、Provider §9 | `stream.cj` 唯一记录校验与复制、ack、seal、权威归还 | `stream-copy-records`：真实 TCP，旧 key／同 key 异指针／原指针重放不误触目标区；每代事件要求 `enqueue → record → copy → ack → seal → authorityRetired → public`，写前缀及两个哨兵精确；同一复制循环记录真实长度与迭代 | `E-P2-057`；零量不取缓冲；不把旧代重放证据外推到其他后端。 |
| `SR-AUTHORITY` · Provider §3.9／§6／PR38 | `engine.cj` `publish`／`authorityRetired`、`stream.cj` 原权威回收 | `stream-dropped-tcp`／`stream-dropped-pipe`：丢弃 Async 读句柄，正常和异常 scope 均开始 drain；native 已消费 2 但未退役时为 `XXX`，seal 后为 `abX`，两阶段均不返回且额度不动，归还后方返回原值／原异常。`stream-observers` 另断言 seal 后两次停止均不进入 native | `E-P2-054`；`E-P2-037` 单独证明 authority return 后、旧结果尚未公开时可重占同方向。 |
| `SR-OBSERVERS` · Provider §9／PR13、Native M11 | `Operation.await` 谓词与 stream `publish`／`authorityRetired` | `stream-observers`：真实 TCP，三任务在 seal 前已执行到 `await` 阻塞，第二个取消后仍阻塞；封存后第四个也阻塞。在栅栏内检查所有任务未返回、额度保留和前缀已交付；归还后均读 2，只有第二个的下一检查点为 `Cancelled(0)`，续读 `d` | `E-P2-054`；矩阵要求原代、封存、续读和最终结果有序且原代无迟到 native stop。文件观察者仍按 M11 单独取证。 |
| `SR-COMPLETE-ADMIT` · Provider §9、Async §2.4、Native M36 | `engine.cj` 资源归还与公开结果共同提交，文件和流共用 | `stream-successors`：Async 与 Direct 各以同一 task、单 credit／单方向预算执行两次实际 TCP 短读，带量取消后立即发下一次；OS pipe 每次 8192 只接纳 4096，两个成功及带量取消后紧接着发下一次，peer 收到每代独立的前缀，无 scope 退出或重试 | `E-P2-050`，限所测 TCP 读与 OS pipe 写；归还早于公开结果的独立窗口另见 `E-P2-037`。 |
| `SR-MIXED` · Native §1.1／§12.8、Provider §3.1／PR32 | `LinuxCombined` 将真实文件／流 driver 装配到同一 `ProviderEngine` | `stream-mixed-bytes`／`stream-mixed-slack`：真实文件分别和 TCP／OS pipe 混装，双向交换先占者；仅字节不足时 live 与 sealed 两窗均 `Busy(0)`、零分发，释放后重发；宽松额度对照先结束另一侧。`stream-mixed-isolation` 测关闭任一侧后另一侧仍能完成 I/O，原 driver 可接管替代资源；`stream-mixed-init` 注入第二 driver 启动失败，两侧逆序真实清理、保留原异常并可新建引擎 | `E-P2-041`／`E-P2-042`，矩阵 `SR-MIXED-BYTES`／`SR-MIXED-ISOLATION`／`SR-MIXED-INIT`。 |
| `SR-MIXED-CREDIT` · Native §1.1／§12.8、Provider §3.3 | 同一 `ProviderEngine` 的 `ordinaryCompletions` 检查、扣还及公开完成 | `stream-mixed-credit`：两绑定已提交、字节足够、`ordinaryCompletions=1`；TCP／OS pipe 分别交换先占方，live 与 sealed 各拒绝一次，零 `invoke`／native 命令；先占方公开完成后重发成功 | `E-P2-041`／`E-P2-042`，矩阵 `SR-MIXED-CREDIT`。 |
| `SR-MIXED-BIND` · Native §1.1／§12.8、Provider §3.1／§3.2 | `engine.cj` 全局 `maxBindings` 预留；流 driver 接管与回滚 | `stream-mixed-bind`：`maxBindings=1`、文件占槽而无普通请求；流端点 `Busy(0)`，拒绝窗内无 attach、invoke、native 准备或释放。用原 fd 在调用方传输，文件脱离后以同一 fd 接管、读取和释放 | `E-P2-041`／`E-P2-042`，矩阵 `SR-MIXED-BIND`，核对拒绝前后及同 fd 原生轨迹。 |
| `SR-MIXED-EXIT` · Native §1.1／§9／§12.8、Provider §3.1 | `engine.cj` 宿主 `stopped`；`LinuxCombined` 独立退出谓词、两侧 join／释放 | `stream-mixed-exit`：两个 driver 各有一条真实读，两次组合 shutdown 均已进入；分别扣住文件 stop、文件 join 后释放及流可销毁阶段，二者均未返回；两个读以 `Closed(0)` 退役，两个原生对象真实销毁后两次调用才返回 | `E-P2-041`／`E-P2-042`，矩阵 `SR-MIXED-EXIT`。 |
| `SR-MIXED-NOTIFY-FILE` · Native §1.1／§5／§12.8 | `linux.cj` 文件通知故障转交 `LinuxCombined` 预启动收尾者 | `stream-mixed-file-wake`：文件＋真实 TCP／OS pipe 原读均在途，文件通知断连停接纳后两代 `Closed(0)`、两侧真实析构，未调用公共 shutdown 即 `isStopped=true` | `E-P2-057`；stream 完成通知方向单独取证。 |
| `SR-HALF` · Async §3.10／§8.1–8.2、Native §8 | `engine.cj` 写方向转换；`ol_stream.c` 本地半关闭 | 矩阵 `SR-HALF` 同时要求 managed `stream-half-close`（AF_UNIX socketpair）、`tcp-lane`（真实 TCP 上 `SHUT_WR` 后对端 EOF、反向写仍成功）和 `pipe-lane`（释放写端后 EOF）各自的断言日志；这三项不能互相代替。预取消／Busy 由下方独立 `SR-HALF-STOP` 行门控，不计入本行 pass 声明 | T／P：平台断言按各自场景日志绑定；不据 AF_UNIX 单项推及 TCP 或 OS pipe |
| `SR-HALF-STOP` · Async §8.2／§5.2 | `engine.cj` 写方向接纳、`returnBudget` 提交 `FinishedWrite`；`ol_stream.c` 原生许可与释放 | `stream-half-stop`：TCP 预取消／写槽忙不发 `SHUT_WR`；正常半关闭发 FIN、fd 打开。`stream-half-failure`：真实 OS pipe 释放写 fd 后 EIO，非空或空写 `Closed(0)`，重复半关闭零分发，全关闭不关读端。`stream-half-compete`：已接纳后取消先赢许可，真实 TCP 无 `SHUT_WR`、写已结束、可反向读；全关闭带 `Closed(0)` 结束竞争的半关闭并等退役 | `E-P2-021`／`E-P2-052`／`E-P2-054`。 |
| `SR-CLOSE` · Provider §3.1／§3.4、Async §8.3–8.5、D-007 | `engine.cj` `terminal`／`upgradeTerminal`；`ol_stream.c` 终结 | `stream-close-errors`：健康、预取消、已过期各一次真实释放，注入 EIO 保留首因、原因顺序及零进度，重复不分发且不碰复用 fd。`stream-half-compete`：close 升级 abort，原 close 为 Cancelled+EIO，abort 和其后的 close 观察同一次释放 EIO；全程无 `SHUT_WR` | `E-P2-052`／`E-P2-054`。 |
| `SR-CLOSE-RESERVE` · Provider §3.2、Native §4 第 8 条、D-007、本文 §4.1 | `engine.cj` `prepareTerminal`／`assemble`／`newTerminalSequence`／`terminalWorkerMain`／`rollbackTerminalWorker`／`shutdown`；`contracts.cj` `StopNotifier` | `stream-close-reserve`：未来 deadline 的 `Clock.scheduleWake` 抛特定原对象；Async close 仍退役资源并报告同一异常，fd 复用后重复 close 不再次释放。`core-lifecycle-tests` 的 `terminalResultReservationsFailBeforeAttach` 在第 2／3 次储备拒绝时断言原异常身份、`attachCount=0` 与调用方资源所有权；`mixedFileStreamShutdownUsesReservedResults` 断言 mixed shutdown 不新增储备；`reservedOperationSurvivesFutureReservationRefusal` 证明既有 Operation 仍可观察，后续拒绝不派发。`probe-surface` 负编译拒绝外部消费者命名 `CompletionStorage` 或传入 `storage:`。`stream-terminal-registration-failure`、`stream-terminal-scope-registration-failure` 与 `stream-terminal-worker-rollback` 分别覆盖登记异常／禁止 drain、scope 登记失败清理与 worker attach 回滚。真实 Linux mixed-exit 覆盖混合资源正常收尾，不声称真实 LinuxCombined 储备拒绝 | 历史 `E-P2-025`–`E-P2-032`、`E-P2-036`；当前 `E-P0-011` 与矩阵 `SR-CLOSE-RESERVE`。 |
| `SR-CLOSE-RESERVE`（流驱动） · 本文 §4.1 | `stream.cj` `attach` 准备 `StreamClose`；终结复用宿主序号、预留托管节点及 `ol_stream_from_fd` 预留的 native 记录 | `pipe-lane` 在实际分配拒绝期间用一次性记录全关闭已半关闭的管道，复用 fd 不被关闭；同一阻塞 pipe 的终结储备拒绝后仍归调用方，重试 provisional detach 恢复原 flags；`stream-pipe-reserved-close` 复证公共 Async／Direct | `E-P2-043`／`046`／`051` 与独立评审；只覆盖所测 native 储备、转移及回滚。 |
| `SR-NOTIFY` · Native §4–5／NE01–NE02、NE06 | `ol_stream.c` 命令唤醒、`stream.cj` 停接纳和预启动收尾 | `notify-lane` 的命令通道合并、真实两次 `EAGAIN`，三代各交付一次；`stream-notify-disconnect` 命令断开时先停接纳再消费已排队真实 TCP 结果，pipe 原读 `Closed(0)` 而非业务 EOF | `E-P2-048`／`E-P2-055`；不同于下行的完成 socket。 |
| `SR-COMPLETION-BRIDGE`／`SR-MIXED-NOTIFY-STREAM` · Native §5、NE06、NE12 | `notification.cj` 用公开 `TcpSocket` 协作等待；`ol_stream.c` loopback 认证、合并与原子 disarm | `notify-lane` 拒错令牌、监听退役、两条完成合并且空取后重新 arm；`stream-mixed-stream-wake` 断开完成 socket，使真实文件及 TCP／OS pipe 原读各 `Closed(0)`、两侧原生对象均析构 | `E-P2-058`；另门控完成 socket 实际 `send` EAGAIN 后保留两条原记录、认证中途和 post-ack 关闭、post-ack 的命令硬错传到已认证连接。 |
| `SR-EXHAUSTED-SHUTDOWN` · Native NE15 | `ol_stream.c` 停止胜出唤醒阻塞 poll，`engine.cj` 与 `stream.cj` 保留终结储备 | `stream-exhausted-shutdown`：实际满 pipe 无对端活动的停请求先验证 wake；唯一 credit 被另一条真实 EAGAIN 写占用，取消、close 与两次 shutdown 同时等待；原代 ack 后只释放一次，peer 得 seed 后 EOF | `E-P2-058`；另核对待决、已归还账本与真实销毁。 |
| `SR-SIGPIPE` · Native §4.2／§8 | `ol_stream.c` poll worker 生命周期内屏蔽 SIGPIPE，保留进程 disposition | `pipe-lane`：默认且初始未屏蔽，真实断读端写得到 `EPIPE(0)`，直至关闭、join 与销毁均存活 | `E-P2-057`；旧实现退出时解除屏蔽被信号终止。 |
| `SR-EXIT` · Provider §3.1／PR22、Native §9／I7 | `stream.cj` 关闭 dispatcher 后只协作等待；`ol_stream.c` 原生管理线程 join 并保持独立确认，托管 ack 后原生归还该块 | `exit-lane` 在 posted 未消费时拒绝确认，分段观测 `QUIESCENT`／`JOINED`／`DESTROYABLE`；`stream-exit-standalone` 在原生 manager 固定栅栏内确认托管方仍可推进，随后 `join → ack → control retired → destroy → return`，业务对端保留 | 文件和组合关闭另按各自证据；不以通知 EOF 或托管任务退出代替 join。 |
| `SR-FILE` · Provider §3.1／§3.9、Native §12 | `engine.cj` File 分支；`linux.cj` 文件 adapter | 保留 `capabilities`、`shared-slot`、游标、精确量、控制额度等原断言；迁移 §6 点名的完成时序判据并跑全部文件回归。M20 仍按实际覆盖判定 | D：同源码 `scenarios.tsv`、`matrix.tsv` 和文件日志；历史 69 项不证明 R1 |
| `SR-PACK` · Provider §12、Native §11、Acceptance §2、D-001／D-002 | `oros.io` 公共制品与现有 `oros_linux` 提供方 | `scripts/validate_packaging.sh`：独立项目用公开 `LinuxCombined` 同时绑定文件与 OS pipe；纯 bytes／内存 I/O 不带 provider；已选配、缺 archive 拒绝及测试面隔离分别验证 | `E-P2-058`：指定 Daily／Linux x86_64 正常静态 archive。纯库 combined 见 `E-P0-012`；不外推到 native provider combined。 |

## 8. 独立评审检查清单

- 若从位集反推资源种类，或把流伪装成完整文件外观，则不合格。
- 若流声明 `Seek`、未知位或缺必需操作时进入 `attach`，或缺能力在调用时被伪报为 `Busy(0)`，则不合格。
- 若单向管道对外给出不存在的读写方向，或流类型暴露定位、长度、At 成员，则不合格。
- 若 Async 与 Direct 各自拥有一份槽，或在额度充分时双工读写互相占槽，则不合格。
- 若普通额度挤占终结控制，或把捕获的分配失败转换为容量拒绝，则不合格。
- 若首次终结或引擎收尾仍依赖现时分配终结状态，或登记失败后直接抛出而未释放拥有的句柄，则不合格。
- 若 `EAGAIN`／无进度 `EINTR` 后不用原权威原子领取新许可就再次提交，则不合格。
- 若 `nread=0` 就发布 EOF、无读请求仍读取下一前缀，或把通知断连当作业务 EOF，则不合格。
- 若 `uv_write` 提交成功用作进度、回调外取 accessor、或缺精确量时猜测 0／长度／队列差值，则不合格。
- 若把后到原生错误当成首因、丢掉 `causes` 或把子原因的字节再加到顶层进度，则不合格。
- 若以不超过 `PIPE_BUF` 的非阻塞请求证明 Linux pipe 部分写，或在单向 pipe 读绑定上要求反向写，则不合格。
- 若 `read_stop` 或取消确认即归还借用，漏报已消费量，或在退役前复制，则不合格。
- 若 ack 或封存即返还委托请求额度，公开完成后仍因同一旧请求得到 Busy，或作用域在公开结算前退出，则不合格。
- 若封存期间已有等待者被调度恢复，或封存后新来的 `await` 不登记便读到结果，则不合格。
- 若混合验收只耗尽字节，不分别验证共享普通 credit 和绑定槽，或用独立宿主或替身代替实际混合装配，则不合格。
- 若半关闭设置了 `TerminationMode.Close`、使 TCP 读方向失效，或失败仍承诺对端 EOF，则不合格。
- 若正常全关闭暗中 flush／半关闭、等待对端动作，或把预取消当作省略必要释放的理由，则不合格。
- 若把业务队列暂空、close callback 或宿主 `shutdown` 返回当成 native 已 join，或任一组合 `shutdown` 在两侧确认及最终引用归还前返回，则不合格。
- 若以文件、`socketpair` 的顺序读或一个平台的 TCP 结果替代另一资源／平台资格，或只凭汇总通过判定覆盖，则不合格。
- 若以新增公开注入点固定交错，或用 sleep 决定胜负，则不合格。

## 9. 明确不做

| 能力 | 归属与本案边界 |
| --- | --- |
| UDP 的报文边界、空报文、截断 | `P3-01`／`oros.net`；不加 `Datagram` 或 `bindDatagram`，不套流 EOF 或精确前缀语义。 |
| TTY 及重定向选择 | `P2-05` 的可选 `TOOLS-TERM`；由 `oros.term` 按真实种类选后端，TTY 模式与装配不在本案。 |
| DNS、公开 TCP connect／listen／accept、HTTP | `P3-01`；本案不定义查询、建连、监听、地址或 socket 选项 API。DNS 不占流槽。 |
| 子进程标准流与回收 | `P2-04`；将来显式选配已获资格的 OS pipe adapter，标准流如何取得与移交、限额、exit／EOF／close／reap 的关系不在本案，也不引入 `process → oros.net`。 |
| 内存有界管道、包装器、自有 pending 与借用的下层 | 沿用 `P1-04` 和异步接口；本案不共用内存管道容量／关闭策略，不增加组合 provider、缓冲包装器或半关闭之外的方向 API。 |

## 10. 未验证

- 未启用 libuv；它的 `nread=0`、回调内 accessor、部分失败和不依赖 peer 的取消／退役不能复用 POSIX 证据。
- `E-P2-059` 分别验证了命令提示、完成 socket 的真实背压和两种混合断连，不以一侧轨迹替代另一侧。
- `E-P2-037` 的 core 栅栏和 `E-P0-011` 的注入面负编译只证明各自时序与可见性；真实资源和 native 分配拒绝分别由 `E-P2-042`、`E-P2-054`／`055` 核对。
- `P2-03` 的 Linux x86_64 POSIX 技术资格已独立签收（`E-P2-059`）；未核准 native combined、其他平台或库发布许可，见 [SUPPORT.md](../../SUPPORT.md)。

## 11. 实施状态

宿主装配与方向投影由 `E-P2-003` 取证；`E-P2-004` 的 AF_UNIX 原生探针是历史基础，不代表真实 TCP 或 OS pipe。后续证据按 §7 的资源、义务与同源码验证范围判定。

| 义务 | 状态 | 证据 |
| --- | --- | --- |
| `SR-BIND`（三种剖面精确匹配、非法声明在 `attach` 前拒绝） | 已实现 | `E-P2-003`，`stream-bind` |
| `SR-OWNER`（一个绑定一个资源，跨入口共用守卫） | 跨入口及真实装配回滚均取证 | `E-P2-058`，`stream-bind`／`stream-mixed-bind-rollback` |
| `SR-SURFACE`（剖面决定方向存在性；无定位／长度／At／flush） | 已实现 | `E-P2-003`，`stream-bind` |
| `SR-STOP`／`SR-RETRY` 的 native 侧（许可仲裁、`EAGAIN` 不决定） | 已实现，经 C 探针取证 | `E-P2-004`，`stream-lane` |
| `SR-EOF`／`SR-WRITE` 的 native 侧（真实 EOF、实量、零写失败） | 已实现，经 C 探针取证 | `E-P2-004`，`stream-lane` |
| `SR-HALF`／`SR-CLOSE` 的 native 侧（半关闭只结束写方向、关闭释放一次） | 已实现，经 C 探针取证 | `E-P2-004`，`stream-lane` |
| `SR-CONTEXT`／`SR-SLOT`／`SR-BUDGET`／`SR-ALLOC` | 按断言范围验证；仍缺其他故障窗口 | `E-P2-042`：宿主上下文、方向槽、bytes 与 credit 分别拒绝、独立控制关闭；TCP 委托前两种失败保留原对象并可复用。`SR-BUDGET-NATIVE` 另以 TCP／OS pipe 核对实际分配参数和按方向计费。 |
| R1：`SR-AUTHORITY`／`SR-COMPLETE-ADMIT` | 已实现并取证 | `E-P2-006`：宿主 `publish` 只封存，`authorityRetired` 先归还再公开完成；`m11-seal`（封存窗口不可观测、封存后登记的观察者同样等待）与 `m36-reissue`（同任务续发不被 `Busy` 拒绝）。变异回「publish 即 published」→ 38 个场景 `fail:124` |
| R2：`SR-MIXED*` | 已验证真实文件＋TCP 与文件＋OS pipe | `E-P2-041`／`E-P2-042`；范围见 §7，不外推到其他资源或平台。 |
| `SR-FILE`（历史文件场景） | 已按 R1 复验 | `E-P2-006` 同轮 78 场景全 `pass`，含修订后的 `m11-seal` 与 `m36-reissue` |
| 真实 TCP 连接 | 已实现并取证 | `E-P2-008`，`tcp-lane`：127.0.0.1 上真实 listen／connect／accept；双向传输、半关闭跨线、RST 后不以 `SIGPIPE` 终止 |
| OS pipe 端到端 | 已实现并取证 | `E-P2-009`，`pipe-lane`：只写／只读剖面、`PIPE_BUF` 之上的真实部分写、半关闭释放本端写端、EOF 只在最后一个写端关闭后出现 |
| 通知硬故障下的流收尾 | 已实现并取证（**修出缺陷**）| `E-P2-010`，`notify-lane`：唤醒通道原先用裸 `write` 且运行在调用方线程，读端关闭时 `SIGPIPE` 终止进程；改为 `socketpair` + `send(MSG_NOSIGNAL)`，故障锁存不致命，记录仍逐条完成 |
| RST 后读的分类 | 契约已定义并取证 | `E-P2-011`：`native-io.md` §3.9 分开有序关闭、有数据重置、无数据重置三类；`tcp-lane` 断言无数据 → `104/0`，有数据 → 先 `0/2` 再 `104/0`。此前的「未固定」源于夹具在已 FIN 的连接上测 RST |
| 后到原因的交付（`SR-LATE-CAUSE`） | 流 lane 已实现并取证；文件 lane 保持原表示 | `E-P2-054` 的真实短写／reset 及 `notify-lane` 固定同代分类、errno 和进度，复制与 ack 前校验；文件 `M24` 仍断言 `nativeStatus == 5` 且无 `causes`。 |
| native 退出事件序列（`SR-EXIT`） | 已实现并取证 | `E-P2-013`，`exit-lane`：退出拆为 `QUIESCENT`／`JOINED`／`DESTROYABLE`／释放四段并可分别读取；屏障要求记录已被 **ack**；未取得可销毁确认前 `release` 返回 `EBUSY` |

`Completion.forIOFailure` 用三个内联槽保留**普通流请求**的后到原因，只在公开观察时物化异常集合。流的全关闭沿用终结的停止／释放政策，不走该工厂；文件路径仍保存 `wakeError`，`nm-m24-wake-failure` 的顶层 `nativeStatus == 5` 且 `causes` 为空。

`stream-lane`（`E-P2-004`）在 `socketpair(AF_UNIX, SOCK_STREAM)` 上驱动导出的 C ABI，证明读写的许可仲裁、真实 EOF、精确量、半关闭范围与关闭释放。它**不**证明：托管适配器接入、真实 TCP 连接、OS pipe 端到端、宿主额度与 slot 的运行交错、通知桥在流场景下的合并与断连。

`exit-lane` 固定原记录尚未消费、已静止未 join、join 未 ack 和可销毁的不同窗口；正式消费还需通过对应归档与选配门槛（`E-P2-059`）。
