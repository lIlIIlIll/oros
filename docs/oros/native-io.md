# Oros Native I/O Engine 协议

> 设计规范（冻结输入）。本文是 Native Engine 协议的**唯一详细来源**，不新增公开签名。`P2-03` 的 Linux POSIX 流资格及 R1／R2 已按历史证据签收；本页保留判据，不代替当前源码的重新验收。公开装配入口见 [API 手册](api.md)。
> 第 12.1–12.7 节限定 Linux 叶子文件，流与混合资格单独取证。

入口：[全库设计](design.md)、[包边界](packages.md)、[平台依据](platform.md)、[共享基础契约](foundations.md)、
[同步 I/O 设计](../oros-io/design.md)与[异步 I/O 设计](../oros-io/async/design.md)。

## 1. 定位与依赖

Native Engine 是 Async／Direct 两个前端的**可选**平台驱动，不是官方 Runtime 的替身，也不替换调度器、GC 或标准 `net`／`fs` 实现。
它只承担一件事：把“在某个 OS 上等待”变成可以在普通仓颉任务中协作等待的完成通知，并保证精确进度与原请求退役。

沿用既有契约，本页不重新定义：

- ByteView 归 [oros.bytes](foundations.md#2-byteview)，取消令牌与源归 `oros.concurrent`，MonotonicInstant 归 [oros.time](foundations.md#5-monotonicinstant)。
- IOOptions、Operation、IOErrorKind、IOException、CopyException 归 `oros.io`；入口次序、原因锁存、借用期与错误分类以[异步接口第 5 节](../oros-io/async/interfaces.md#5-入口停止并发与内存使用期)为准。
- 同方向冲突 Busy(0)、不隐式排队；Completed／Direct 返回晚于原请求退役；读前缀恰复制一次；通知安全收拢。
- deadline 是停止工作的界限，不保证准时返回。

引擎层不新增 `OperationContext`、公开 `DirectBuffer`、读写重载或第二套任务框架。native buffer 是实现层存储，
普通 I/O 的调用方不需要管理裸指针；Direct 直接使用内部等待状态，不强制先创建公开 Operation。

独立 provider 持有选定 native 引擎的引用。集成方经 [Provider 装配面](provider.md#31-取得扩展面) 的 `bindFile` 或 `bindStream` 取得受管外观。
`ProviderEngine` 由 `oros.io` 实现，拥有宿主账本及绑定；native 引擎持有相应的 loop 或 worker、队列和通知桥。

### 1.1 Linux 混合装配

Linux 组合入口拥有唯一 `ProviderEngine`、文件 driver 和流 driver。两个 driver 在包内由组合入口装配，使用同一个宿主实例，
分别经 `bindFile`／`bindStream` 提交已取得的端点；都不在组合模式另建宿主。宿主是 `EngineLimits` 下普通字节、credit 与绑定数的唯一所有者。
文件 driver 保留有界 worker，流 driver 保留非阻塞 loop；各自的队列、记录、停止及关闭控制预留必须能兑现宿主已接纳的请求。
单独使用文件或流的入口仍可独占自己的宿主；两个独立实例不能被当作混合装配。

| 阶段 | 责任与边界 |
| --- | --- |
| 初始化 | 组合入口准备共享宿主、两个 driver 的通知／调度和独立退役路径，均就绪才发布可用引擎。任一步失败，由组合入口逆序收拢已初始化部分，等已启动的线程真实退出并保留原错误；不发布半可用引擎。 |
| 资源与 driver 所有权 | 单绑定 `close`／`abort` 只结束该绑定；`AttachedProvider.shutdown` 不关闭共享宿主或任一 driver。组合模式没有调用方可单独拆停 driver 的入口。单个绑定装配失败仍按 Provider §3.1 回滚，不关另一 driver。 |
| 故障 | 任一 driver 的通知设施硬故障，先同步停共享宿主接纳，再信号通知组合入口的收尾执行者；两侧 dispatcher 仍交付原请求，损坏一侧走故障 drain，不把一侧业务 EOF 当成组合故障。 |
| 整体退出 | 组合入口只发起一次 `ProviderEngine.shutdown`，两侧 dispatcher 继续交付完成。宿主 `stopped` 只确认绑定与装配已收拢，是最终 native 收尾的前置条件。组合入口按 §9 交接两侧屏障、消费并确认各自真实 join、归还最终控制引用后，才置独立的组合退出完成谓词并放行全部组合 `shutdown` 调用者。 |

共享的是宿主账本和生命周期，不要求共享 native 线程、执行模型或通知桥。真实混合装配的验收见 [§12.8](#128-流资格的独立证据)。

## 2. 分层与包边界

| 层 | 只允许做 | 明确禁止 |
| --- | --- | --- |
| Managed | 现有 I/O 契约、资源槽、拥有者归属、取消与 deadline、完成发布；普通 CJThread dispatcher 经公开 std.net 等待通知，经公开同步原语恢复等待者 | 在 FFI 入口等待 I/O 或执行用户回调；用轮询标志代替通知 |
| Bridge | 版本化 POD、带 generation 的 request／handle／buffer ID、接纳配额、命令与完成队列、所有权交接 | 跨边界携带托管对象、数组地址或仓颉闭包 |
| Native | 独立 OS loop 线程、libuv／系统设施、native buffer、原请求与原生资源退役 | libuv handle 离开所属 loop；native 线程访问私有 Runtime、Scheduler、Mutator 或 GC |

可选提供者包为 `oros.io.native`，直接依赖 io、bytes、time、concurrent。fs／net／process／term 的相应后端可以**显式选择**它；
io 与基础包不反向依赖它。单纯 import 纯库既不创建 engine、也不创建线程、也不加载 libuv。

provider 跨包只使用明确的公共接入契约；`internal` 目录名不赋予兄弟包可见性。C ABI 与 libuv 类型封装在 provider 内，不向应用暴露。
既有未定的 provider 钩子签名不在本页虚构，也不能据此声称后端已经可以编译接入。

loopback 引导只依赖 std.net，不依赖正在被实现的 oros.net：引擎的通知通道不能等待它自己的上层包。
终端包仍叫 `oros.term`，OS pipe 与现有纯内存有界管道是不同资源，不共用关闭链。

## 3. 参考后端资格

首个参考版本固定为 libuv **v1.53.0**，首个验证配置为 Linux。这不是“已支持平台”或“最低仓颉 SDK”的声明；
其他平台沿用相同架构与契约，按能力独立接纳，不从 Linux 证据推导 Windows／macOS／OHOS 已通过。

```mermaid
flowchart TB
    accTitle: Native Engine 三层结构与所有权关系
    accDescr: 前端经共享语义与 registry 提交命令，native loop 驱动 OS 并在完成队列发布结果，dispatcher 经 loopback 通知消费结果并回写 registry。
    subgraph M["managed"]
        FE["Async／Direct 前端"]
        REG["共享语义与 registry"]
        DISP["dispatcher（普通 CJThread）"]
    end
    subgraph B["bridge"]
        CMD["命令队列（有界）"]
        DONE["完成队列（有界 credit）"]
        NOTE["loopback 通知"]
    end
    subgraph N["native"]
        LOOP["native OS loop"]
        BUF["native buffer"]
        OS["OS／有界 worker"]
    end
    FE --> REG
    REG --> CMD
    CMD --> LOOP
    LOOP --> BUF
    BUF --> DONE
    LOOP --> DONE
    DONE --> NOTE
    NOTE --> DISP
    DISP --> DONE
    DISP --> REG
    LOOP --> OS
    OS --> LOOP
```

实线只是“调用或所有权流向”，不表示同步 RPC：命令与结果都经队列，任何箭头都不允许在 loop 回调中执行仓颉代码。

| 能力 | 参考路线 | 不得省略的边界 |
| --- | --- | --- |
| TCP 与 OS pipe 写 | Linux 首个待验证切片用独占非阻塞描述符；libuv 为独立候选。每次只提交已接纳的有界前缀 | Linux 记录系统调用的实际接受量。采用 `uv_write` 时，每个写回调无论成功、失败还是取消，都须当场读取 `uv_write_nwritten` 并写入完成记录；提交返回 0 只表示接纳。不用队列长度差值或私有字段推算；缺 accessor 且无等价精确入口时，拒绝启用并报告「无法取得进度」 |
| TCP 与 OS pipe 读 | 只为当前唯一读请求启用有界读，交付首个正数前缀，不预取下一次请求 | POSIX 非空 `read` 的真实返回 0 是正常 EOF；`EAGAIN` 只表示暂未就绪。libuv 的 `nread=0` 不发布，`UV_EOF` 才是正常 EOF；每个平台须证明取消或 `read_stop` 后的真实缓冲退役与消费量。**异常断开与 EOF 分开：** 见下表 |
| 文件数据与定位 I/O | provider 自有隔离且**有界**的 native 工作池；Linux 上每项执行受控的 read／write／pread／pwrite 并保留实际结果 | 不用 `uv_fs_write` 的聚合短成功掩盖已观察错误；不把 readAt／writeAt 实现成改共享游标再恢复；EINTR 重试仅限尚未传输且尚未停止；正数短结果交上层，不在 worker 里自动写完全部用户源 |
| 文件元数据 | 同一受控 worker 路线，按 API 保留错误与资源拥有关系 | 不把全部 uv_fs 能力一揽子认证，也不默认开启 io_uring 或映射文件优化 |
| DNS | 在私有有界 native 工作池内调用系统解析器 | 系统解析器与 c-ares 在 hosts、搜索域等语义上不同；`uv_getaddrinfo` 只作为替换候选，且须声明其全局池依赖，不能声称多开 loop 就隔离了它 |
| 进程 | libuv process 事件加独立标准流资源 | exit 结果、stdout／stderr EOF、流释放分别记录；后代仍持有管道时，进程 exit 不等于管道 EOF；终止子进程的政策属于 oros.process，不由引擎的普通 cancel 暗中决定 |
| UDP | 保留报文边界的独立资源适配 | 不强套字节流 Writer，不把截断或空报文套成流 EOF；具体接口仍归 net 设计 |
| TTY 与重定向 | `oros.term` 按真实资源种类选择 TTY、pipe 或文件 provider | 不从“TTY API 存在”推导所有平台的控制台等待都不阻塞；未证明的模式不能静默进入 loop 或 CJThread 阻塞 |
| watcher 与 timer | 单独的可选能力 | watcher 事件队列有独立预算与溢出语义，不挤占最终完成槽；timer 不重新解释其他时钟域的绝对 deadline |

### 3.9 传输终止的分类：EOF、重置与错误

流读到零时只有三种可能，三者的公开结果不同，不能合并成「EOF」：

| 情形 | 本端观察 | 公开结果 | 后续读 |
| --- | --- | --- | --- |
| 有序关闭（`FIN`，或最后一个 OS pipe 写端关闭） | 已排队数据读尽后 `read` 返回 `0` | `Completion(0)`，`transferred = 0` | 仍返回 `0`：该方向已到终点 |
| 异常重置（`RST`）且**有**已排队数据 | 先返回正数前缀，再返回 `-1 ECONNRESET` | 第一次：`Completion(0)`，`transferred = k > 0`；第二次：`Completion(ECONNRESET)`，`transferred = 0` | 不再返回 `0`；重置已报告 |
| 异常重置（`RST`）且**无**已排队数据 | 首次即 `-1 ECONNRESET` | `Completion(ECONNRESET)`，`transferred = 0` | 其后的 `read` 返回 `0`，但那是内核丢弃后的空洞，**不表示有序关闭** |

Linux x86_64 实测（`SO_LINGER{1,0}` 制造 `RST`）：

```
RST 前有 'ab'：read1 → 2, read2 → -1 ECONNRESET
RST 前无数据：read1 → -1 ECONNRESET, read2 → 0
```

因此：

- **重置是 I/O 失败，不是 EOF。** 它保留 `nativeStatus = ECONNRESET`，不使用 `0` 或请求长度填充进度。
- **已排队前缀仍然交付。** 先交付 `k` 字节再报错的顺序是内核语义，provider 不得为了「统一成错误」而丢弃已消费前缀，也不得为了「统一成 EOF」而吞掉重置。
- **有序关闭后的 `read = 0` 才是业务 EOF。** 它不改变本端资源状态，不作为通知桥或引擎退出信号（§9）。
- **`readExact` 等整段工具**在需要 `n` 字节而收到 `0` 时报 `UnexpectedEof`；这是工具层的判断，不是 provider 的完成状态。
- 其他不可重试错误（如 `ETIMEDOUT`、`ECONNREFUSED`）按同一规则处理：作为 I/O 失败交付，进度取实际量。

**版本事实。** v1.53.0 的 Unix stream 在每次写更新时累加实际量（`src/unix/stream.c` 的 `uv__write_req_update`），
Windows TCP／pipe 完成路径也在回调前累加完成字节；`uv_write_nwritten` 是该版本的公开 accessor，
其头文件注释限定“仅在写回调内有效”。因此“`uv_write` 只有 status、任何版本都无法报告进度”的旧结论不成立。
本设计只调用公开 accessor，不读取 `write_extra` 等私有字段。

Linux 流以非阻塞就绪等待和独立控制唤醒为设计目标，数据尝试按 §6 仲裁。不得以阻塞 linger、等待对端腾出空间或关闭整个双工句柄来实现单方向停止。
若 libuv 路线只能先关闭整句柄才使背压中的原写退役，与 [Provider 的先退役后派送全关闭](provider.md#32-入口) 不相容，不得获资格。
TCP 和 OS pipe 都须证明对端断开返回 I/O 结果，不能由 `SIGPIPE` 终止进程。

**不可当作证据的 API。** `uv_async_send` 会合并唤醒，完成与命令队列必须是真实状态，不能靠通知次数计数；
`uv_close()` 的调用返回与 `uv_stop` 都不是“全部请求、回调与线程已退役”的证据：前者返回类型为 `void`，
关闭只在 close callback 到达时才真正完成；`uv_cancel` 成功后仍须等原回调。

**池的边界。** 私有 worker 按启用能力延迟创建，容量是有界策略，不承诺线程数量或吞吐。libuv 自有工作池跨 loop 共享、
默认容量很小，第三方使用它会影响这些共享资源，因此不计入“本引擎独占并可销毁的 worker”。
不调用进程级 `uv_library_shutdown` 来清理单个引擎。

## 4. 接纳与双向队列

未接纳时撤销临时预留，不产生完成。host 已接纳但尚未将命令交给 native 的失败，由托管入口按照
[Provider 接入 §3.2](provider.md#32-入口)清理并结算，不等待不存在的 native 回调。
命令一旦发布，完成责任已交给退役路径；即使唤醒失败也不能撤销接纳、补发零进度完成或直接回收。

1. 保持现有参数、资源状态、空请求、操作槽、取消与 deadline 的入口次序。空读写（含定位读写）在接纳前由公开入口结束，
   不生成 native 数据命令，不占用完成 credit。拥有者与停止上下文登记必须先于 I/O 派送；首次终结的登记失败按 Provider §3.2 收拢。
   已接纳的非空读仍可在 EOF 时成功完成，`count = 0`。
2. 接纳前预留 registry 项、命令位置、native 字节预算与一个最终完成 credit。没有容量则 Busy(0)、无数据 I/O、释放本次预留；
   真实分配失败按语言与 FFI 原有规则传播，不伪装成容量 Busy。
   宿主接纳账本同时扣本绑定和引擎共享的普通请求字节额度，见 [Provider §3.3](provider.md#33-调用上下文与接纳请求)。
   引擎启动时配置共享总额；装配新资源不扩容。装配还需从独立的有界控制预算取得该资源的终结预留，不足则不发布资源。
   计费范围分三类，不能互相推导：provider 自有的 buffer、request、completion、mailbox 建立硬预算；
   系统解析器与第三方库的内部动态分配只能限制并发数，不能凭 buffer credit 推出总分配上限；
   线程栈与内核 socket 缓冲是独立的限额或观测项。
3. 已接纳请求把[托管载荷](provider.md#33-调用上下文与接纳请求)交给 provider；provider 创建并登记有界 native 缓冲。
   写只中转本次视图，读只为本次容量准备空间。一条数据命令对应一个原请求；该请求内零进度重试不另入队，工具的后续调用另行接纳。
4. registry 与停止登记就绪后，命令才发布到有界 MPSC 队列；native loop drain 队列并处理控制状态。`uv_async_send` 只负责唤醒，
   不代表一条命令，不能用回调次数推算队列长度。
5. 使用正常互斥或明确的 release／acquire 关系保护队列与控制状态，不把无锁结构作为要求。FFI 入口只做有界状态操作或本次显式复制，
   不等待 I/O、连接或线程退出，也不执行用户回调；复制为 O(n)，不承诺实时性。
6. cancel 使用每请求预留的幂等停止 mailbox，close／abort 使用每句柄控制状态；重复请求合并，控制唤醒不竞争普通数据队列容量。
   停止之后的必要释放仍允许进入，不因数据容量耗尽而无法关闭。
7. 每个进入 native 队列的命令恰有一份最终 native 完成记录，包括后来被停止而未进入 OS 的命令。
   已完成但尚未消费的记录仍占 native 记录预留，到 ack 才归还；已委托请求的宿主额度、普通 credit 和方向槽到 `authorityRetired` 才归还。
   未入队的托管完成不计为 native 记录或 ack。
   原异常由托管侧持有，不写入 native POD；退役路径必要时只用请求身份关联该异常。
8. **控制操作的完成不依赖普通完成 credit。** 每个句柄预留一个独立的终态槽，`native-quiescent` 屏障使用另一份不参与业务计数的预留：
   业务完成槽全部被占用时，cancel、close、abort 的完成结果与终止信息仍必须能被发布和观察。
   因此数据额度耗尽不影响控制路径（见第 4 节第 6 条），控制路径的完成容量也不与业务共享。
   最小验证配置是“业务完成容量 = 1、唯一完成槽被占用、同时发生 cancel、close 与引擎停止”，须证明控制请求能进入、
   既有完成不被覆盖、dispatcher 能推动后续状态、最终终止信息可达。
   流 adapter 在绑定提交前备妥终结命令槽、完成记录、句柄释放和回调状态；托管终结也不得依赖临时分配，见
   [Provider §3.2](provider.md#32-入口)。半关闭是普通写槽操作，不使用这里的全资源终结预留。
9. 逻辑 ABI 只定义字段与所有权，不复制附件中未定的 C 声明，也不宣称稳定 ABI；字段清单见本节末表。
10. ID 在原请求、完成记录与相关通知引用全部归还前不重用，generation 不允许回绕后误命中。重复或旧代记录不得再次结算、复制或释放，
   也不能误作用于新请求；出现这种不一致属于 provider 协议故障，不能吞掉真实进度。

**逻辑 ABI 字段。** 字段使用固定宽度并以受检长度转换；结果载荷不包含托管对象引用。

| 字段类别 | 内容 |
| --- | --- |
| 记录头 | version、record size、opcode、结果类型、engine epoch |
| 身份 | engine epoch 下的 request／resource handle／buffer ID 与各自 generation；无数据载荷的命令不带 buffer ID |
| 数据命令 | 请求长度 `requestBytes`：读的最大字节数或本次提交的写前缀长度。方向由 opcode 给出；定位读写另带绝对偏移 |
| 结果 | native status、实际传输量 `count`、必要的结果载荷。读写完成须满足 `0 ≤ count ≤ requestBytes`。流另分开保存锁存首因与原生码、最终量和有序后到原因；各原因用固定宽度值，不含托管异常引用 |
| 生命周期 | 原请求退役标记、定位提交结果 |

缓冲容量在分配时登记，不在命令或完成记录中重复传输。native 按缓冲 ID／generation 查找注册容量，
校验 `0 < requestBytes ≤ 注册容量` 后才访问缓冲。

## 5. loopback 通知协议

通知通道选择 **native 监听端 + 公开 std.net TcpSocket 客户端**，从而不需要提取 std socket 的原生句柄。
监听端只绑 loopback、由系统分配临时端口，不通过 DNS 解析 `localhost`。native 生成一次性高熵认证令牌，
经进程内启动信息交给客户端；令牌不进入日志，也不能用 `oros.random` 代替安全随机源。握手有总期限、长度与候选连接预算，
认证成功即关闭监听端；失败则清理监听端与候选连接，不对外发布可用引擎。

启动过程不在仓颉 FFI 调用中 accept 或握手，必须在 native 侧完成后再发布引擎。稳态只传唤醒字节，结果仍在 native 完成队列；
managed dispatcher 是引擎所有的普通 CJThread，不属于某一次用户 I/O 的可取消等待。

完整顺序（不只是“有一个 armed 位”）：

1. producer 在同一个队列同步协议内先发布完成记录，再观察并设置 armed；false→true 时请求发送一次 wake。
2. native 侧最多一个 wake write 在途，另以一个 pending 位合并后续请求；不为每条完成无界分配通知请求。通知写也不在 loop 中阻塞。
3. dispatcher 收到任意唤醒后按有界批次 drain，并继续处理直到队列为空；批次之间可以让出执行权，但队列未空时不能重新等下一通知。
4. “确认队列为空并清除 armed”与 producer 入队共用同一把锁或等价原子协议。空检查之后的新入队一定重新唤醒；
   空检查之前的入队由本轮 drain 看到。迟到或重复 wake 只会导致空 drain，不会重复完成。
5. 发送暂不可用时保留 pending 并等待 native 可写或原写回调，不丢队列记录，也不在事件线程忙重试。发送 API 的排队成功不是“完成记录已被消费”。
6. 硬错误或对端断开使引擎停止接纳，关闭通知连接以解除 std 读等待，并进入故障收尾。dispatcher 在该状态使用有间隔的协作等待加有界 native drain，
   直到原请求自然退役及终止屏障出现。这是故障收尾通道，不是稳态轮询，也不能用轮询代替取消通知。
7. 初始化、错误恢复与收尾都不重新进入 `oros.net`；通知连接的 EOF 不等于业务流 EOF。dispatcher 不以 `while (engine.isRunning())` 作为退出条件。

## 6. 请求、完成与内存退役

以下状态必须分开，任何一层都不能替代另一层：停止意图、原请求终态、完成记录消费、公开 Completed、native 控制状态的最终回收。
回调中可以读取稳定结果，但回调尚未退出时不能回收它仍会访问的控制对象。

- 原生请求控制块实现[唯一仲裁协议](provider.md#39-提交与终结仲裁)。adapter 以有界 FFI 在同一控制块上实现 `install` 和
  `offerStop`；mailbox／唤醒只推动执行。请求完成安装后，worker 通过私有 `tryClaim(request)` 领取一次许可，停止已胜出时不做系统调用；
  `Seek` 领取许可即进入原子定位阶段。原生执行路径通过私有 `decide(request, candidateStatus)` 选定不可改写的终结状态；
  委托后、提交前的失败也使用同一动作。最终传输量仍在退役时记录。上述动作不从 native 回调仓颉，不持仲裁锁做系统调用。
- Linux 流的每次非阻塞数据系统调用都在同一请求权威上以私有 `tryClaimAttempt` 与 `offerStop` 原子竞争。
  `EAGAIN` 或无进度 `EINTR` 耗掉当次许可；重试须重新领取，不能只查快照或复用就绪事件。许可先赢则等该次实际结果；
  停止先于下一次许可则不再提交。不得在首次正数前缀、真实 EOF 或不可重试错误后发起下一次数据调用。
- 取消或超时不提前发布公开结果，不在锁存时释放 native buffer。`uv_cancel` 成功也要等原 callback；取消失败表示仍须等待，不改写为进度 0。
  取消一个方向不擅自关闭整个双工资源，也不借用句柄。
- 写回调记录最终量；读只在最后一次系统调用或相关回调退出、该代就绪或回调引用已撤除后交付实际消费的前缀。
  `read_stop` 返回不单独证明该代退役。业务 EOF 不改变本端资源状态，不用作通知桥或引擎退出信号。
- 流的唯一退役路径先收拢有界命令唤醒结果和原停止动作，再封存同代的首因、最终量与后到 I/O 原因。
  dispatcher 在复制或 ack 前核验这些字段，按 [Provider §3.5](provider.md#35-完成记录) 转交；发布前不捏造进度或丢弃后到原因。
- host 独占管理用户取消订阅和绝对 deadline。到期与取消都先将意图同步送到当前权威点；native 不持有托管令牌、计时器或闭包。
- 停止通知只提交控制信号，不触碰数据缓冲或直接发布完成。退役路径按[停止登记规则](provider.md#5-停止登记)先撤销
  未执行通知、等已开始的回调退出，再归还其引用的请求控制项；等待不持有回调提交信号所需的锁。

**原生缓冲交接。** adapter 从 `AdmittedRequest` 取得托管载荷，入队前以原生请求身份登记到 provider 自己的托管 registry。
dispatcher 从该登记取得载荷，不访问 host 的内部登记；host 仍保活公开借用直到结果发布。
下表的缓冲标识由 provider 的 native 注册表发出，绑定到该引擎和该代请求；host 不构造或解释这些标识。

| 阶段 | 持有者与访问权 |
| --- | --- |
| 已接纳、尚未入队 | adapter 通过私有 FFI 在预算内取得 native 缓冲标识；注册项绑定请求、方向和容量。写路径用它取得临时的 **native 存储**区间，从托管 `ByteView` 直接复制有界前缀。此时失败由分发路径收回缓冲，不能等不存在的完成记录。 |
| 命令入队后 | 原请求持有缓冲引用。命令用标识与 `requestBytes` 引用缓冲，native 校验注册项后解出自身存储；adapter 不再修改该缓冲。唤醒失败不撤销此交接。 |
| 原请求退役后 | 完成记录接手引用。dispatcher 核对引擎 epoch、请求与缓冲的 ID／generation、方向，以及 `count` 是否在该请求的 `requestBytes` 范围内；取得唯一消费权后才交付数据并归还缓冲。非法、旧代或重复记录不能访问现有缓冲或触及目的区。 |
| 交付与归还 | dispatcher 仅复制经验证的有效前缀，`k=0` 时不写。完成数据收拢、provider 通知注销及 native ack 后向宿主提交结果；池化缓冲只在相关引用都归还后换代复用。 |

对已委托且已入队的请求：`ack` → `publish` 封存 → 回收请求权威 → `authorityRetired` → 宿主公开完成。
ack 只归还 native 记录；`publish` 关闭旧停止路由，不解除公开借用或恢复观察者。`authorityRetired` 使宿主先归还接纳额度、credit、槽及公开借用，
再提交 Completed；作用域登记在公开提交后归还。未委托请求仍由 `publish` 清理后直接完成。

复制在托管侧的同步范围内完成：私有访问操作仅向该阶段的持有者提供受限的 native 区间，不把 native 裸指针写入队列，
不把托管数组地址传入 FFI。复制不通过第二个托管数组中转，也不为每个字节单独调用 FFI。
错误及取消也交付实际有效的读前缀，未传输后缀不改；重复 `await` 不再复制。

## 7. 取消、时钟与定位仲裁

- `oros.time` 的注入时钟同时驱动宿主读时刻和到期唤醒；native 不解释 `MonotonicInstant`。
- `Seek` 领取许可时进入原子定位阶段；若停止已先赢，不移动游标。原子定位成功与游标提交不能被其后的取消改写，
  包括 dispatcher 尚未消费记录或上层尚未恢复时。不追加位置查询，也不回滚。
- Direct 与 Async 共用同一数据与退役协议，区别只在等待位置：Direct 不强制创建公开 Operation，用户恢复与读回复制都在 managed 侧完成。
- Native Engine 只替换 OS 等待驱动，不重写纯内存流、内存管道或 Runtime 线程策略；无需 OS 等待的路径不进入引擎。

## 8. 各资源映射

native adapter 在[逐资源装配](provider.md#31-取得扩展面)时保存本资源的原生标识（engine epoch、resource handle ID、generation）。
该标识从 `invoke` 的接收者写入命令；loop 或 worker 查验后才取得对应系统句柄。系统描述符的整数值不是标识。
释放前设置资源终结状态，等待本资源的在途请求及相关回调退役；其他绑定不随之释放。旧代命令不得命中复用的系统描述符。

| 资源 | 引擎内表示 | 结果与释放 |
| --- | --- | --- |
| 文件数据 | 受控 worker 中的 read／write／pread／pwrite，每项一个原请求 | 正数短结果交上层；聚合调用已观察到的错误不被后续短成功掩盖 |
| 文件元数据 | 同一 worker 路线上的元数据请求 | 按 API 保留错误；资源拥有关系随句柄记录 |
| TCP | 双工流；独立读写槽 | `ShutdownWrite` 用 `shutdown(SHUT_WR)` 或已证明等价的动作，保留读侧；全关闭不隐式半关闭或 flush |
| OS pipe | 每个端点为只读或只写流；不复用内存有界管道的容量与关闭策略 | 半关闭释放绑定拥有的写端；最后一个写端关闭且读尽才见 EOF。必须记录写端所有权是否已消费，全关闭不得重复关闭 |
| UDP | datagram 适配，保留报文边界 | 截断与空报文不套成流 EOF |
| 进程 | process 事件加三个标准流资源 | exit、stdout／stderr EOF、流释放分别记录 |
| TTY／重定向 | term 选择 TTY、pipe 或文件 provider | 未证明的模式不进入 loop 阻塞 |
| 系统时间与 watcher | timer 只消费宿主已仲裁的停止信号 | watcher 事件队列独立预算，不占完成槽 |

**文件聚合写的边界。** v1.53.0 的 Unix `uv__fs_write_all` 与 Windows `fs__write` 在累计量大于零时可能返回短成功，
即使随后发生错误。因此参考文件数据路径不直接把这类聚合调用当成完整错误证据：要么在 worker 内逐次保留实际结果，
要么把聚合结果限制在可解释的范围内。

**进程与管道。** 子进程 exit 可以先观察到，而其 stdout 仍可能因为后代持有管道而不 EOF；两者分别收尾，
取消等待不自动杀子进程。

**退出结果回收责任。** 观察 exit、流 EOF、流释放与**退出状态已回收**是四件不同的事，必须分别记录。
在 Unix 上，若在子进程退出前关闭 process handle，后续回收责任转由调用方通过 `waitpid` 承担，libuv 不再代为回收；
因此不能以 close callback 到达作为“该进程已无残留责任”的判据。

本页采用**引擎保留回收责任**：引擎等到子进程实际退出并完成回收，才允许相关引擎状态退役。
未被取消且正常运行的子进程在引擎关闭时按此政策等待，可能使关闭长期持续，这是“不假报已退役”的必然代价。
需要让子进程生命周期超出引擎的应用，必须在本政策之外另行取得显式的所有权转移协议；本版不提供该协议，
也不能靠提前丢弃 process handle 获得它。终止子进程的政策仍归 `oros.process`，引擎的普通 cancel 不会终止子进程。

## 9. 背压与退出

收尾是单向的，不允许回到接纳状态：

1. 停止新绑定和普通接纳。
2. 对在途操作传播停止并禁止排空，通过独立预留终结尚未终结的资源。
3. 派送已接纳的请求，继续处理控制请求与原完成。
4. 关闭拥有且尚未释放的业务句柄，并等 close callback 或平台等价的本地释放证明。流不等对端 EOF、确认或腾出缓冲。
5. 发布最终业务记录与 native-quiescent 屏障。
6. managed 侧 drain、copy、ack；宿主收尾任务按 provider 协议等待各绑定 `shutdown`，dispatcher 继续运行。
7. 关闭命令与通知设施。
8. 确认 native loop 与私有 worker 实际退出。
9. 释放最后的控制状态。

`ProviderEngine.shutdown()` 返回表示宿主已结算所有绑定、装配与相关控制引用；此时 native 线程仍可能在运行。
单个 `AttachedProvider.shutdown` 只收拢本绑定，不等待整个 native 引擎退出。所有绑定与屏障交接完成后，集成方才关闭共享设施。
只有管理线程确认 join、托管侧消费并确认该事件且最后控制状态已退役，集成方才可报告 native 引擎可销毁。
在混合引擎中，两侧须分别满足这一销毁判据。宿主 `stopped`、单侧屏障或单侧 join 均不能将组合退出标为完成。

屏障晚于全部业务回调，但它本身不表示线程已经退出；最终结束条件还包括 registry 清空、全部 credit 归还与线程退出确认。
用于最终确认的纯 native 控制状态必须活到该确认被消费，不能随通知句柄一起释放。

**最终退出握手。** 第 7 步关闭通知设施之后，managed 侧已经没有常规唤醒路径，因此必须有一条寿命更长的终止确认通道，
不能假设“通知连接还在”或“Engine 对象还在”。本页规定：

| 问题 | 本页选择 |
| --- | --- |
| 谁执行 join／reap | native 管理实体在自己的线程上 join loop 线程与私有 worker；绝不由 loop callback 或 dispatcher 等待自身 |
| 谁保存最终确认 | 一块独立的 native 终止控制块，不属于 Engine 对象，也不与通知句柄同寿命；它在确认被消费之前保持有效 |
| 正常 EOF 与异常断连如何区分 | 终止控制块记录一个显式的终止原因字段，与通知连接读到的 EOF 分开；传输层 EOF 本身不表达终止语义 |
| managed 如何等待 | dispatcher 在关闭通知设施之后改为对终止控制块做有间隔的协作等待，并继续有界 drain；不以轮询代替正常运行时的通知 |
| 谁最后释放控制块 | native 管理实体在确认被 ack 之后释放；释放前提是 registry 已清空、全部 credit 已归还、loop 与 worker 均已退出 |

该握手只新增内部时序，不新增公开 API，也不要求修改 Runtime：确认的可见性由现有同步原语与原子量建立。
`native-quiescent` 屏障与终止确认是两个不同事件，前者用于业务记录，后者用于线程退出，不能互相代替。

CJThread 只协作等待；需要 join 或 reap 时在 native 管理侧执行，不在 dispatcher 或 loop callback 中阻塞等自身线程。
provider 原生库按进程生命周期保持加载，不提供运行时卸载路径，也不在仍有 native 代码执行时 dlclose。
一个引擎的关闭不销毁 libuv 的进程级全局设施，也不修改 Runtime 工作线程的 detached 策略。

“请求停止”可以立即返回；“最终已关闭／可销毁”不能因为管理期限到了就假报成功。文件与系统 DNS 的不可中断调用会推迟收尾，
期间持续持有资源直到安全退役。不得强杀 native 线程、跳过 finally、调用 exit／_exit 或改变主程序退出码。
保留既有 close／abort 与拥有／借用语义，不添加弱化的 `Engine.close(timeout)` 公共接口。

## 10. 规范轨迹

下表全部标为**待实现验证**，不是运行结果；记法与[异步行为第 1 节](../oros-io/async/behavior.md#1-推演记法)一致，
既有场景 01–51 不在此重编号。

| 编号 | 事件轨迹 | 必须观察的结果 |
| --- | --- | --- |
| NE01 | 多条完成合并为一个 wake | 每项只发布一次，drain 到空，不等待不存在的第二个 wake |
| NE02 | producer 恰在空检查／disarm 前后入队 | 两种交错都不丢唤醒，旧 wake 不重复发布 |
| NE03 | 数据额度耗尽，随后取消并 close | 新数据 Busy(0)，控制仍可接纳，既有完成不丢、不被覆盖 |
| NE04 | native 读完成但 dispatcher 尚未 copy | isCompleted=false、目的区未归还；copy 后沿用场景 51 的结果，重复观察不重写 |
| NE05 | 写 abcde，原生已接受 ab，随后错误或取消 | 从写回调 accessor 得到 2，最终按首次原因结算，不填 0 或 5，不重写 ab |
| NE06 | 通知暂不可写、重复 wake、随后断连 | 前两者只延后或合并 drain；断连停止接纳并走故障退役，不当业务 EOF |
| NE07 | request slot 重用后到达旧 generation 的记录 | 不完成新请求、不释放新缓冲，协议故障明确处理 |
| NE08 | close 已开始且业务队列暂空，worker 稍后完成 | dispatcher 不提前退出，最终记录被 ack，屏障与线程退出条件齐备才释放引擎 |
| NE09 | native seek 已提交，dispatcher 消费前收到取消 | 仍返回定位成功并提交上层缓存状态，不出现“位置已改、结果取消” |
| NE10 | fake clock 到期而 native 时钟未变化；反例仅置位外部 Future | 前者经宿主通知停止；后者无显式桥接不保证通知，且不比较不同域时间戳 |
| NE11 | 子进程已 exit，后代仍持 stdout 管道 | exit 可观察且 stdout 仍未 EOF，分别收尾，取消等待不暗中杀子进程 |
| NE12 | 启动认证失败或初始化中途停止 | 不发布可用引擎，候选连接、监听端与已建 native 状态按退役顺序回收 |
| NE13 | 取消进程等待后子进程继续运行，随后收拢引擎 | 引擎保留回收责任：等到进程实际退出并完成状态回收才允许相关状态退役；不存在“关了 handle 就算结束”的中间态 |
| NE14 | 引擎停止与子进程退出竞争 | 只有一个回收者；既不遗漏回收，也不重复消费退出状态；exit、stdout EOF、流释放、状态回收分别可观察 |
| NE15 | 业务完成容量 = 1 且唯一槽被占用，同时发生 cancel、close 与引擎停止 | 控制请求仍能进入，既有完成不被覆盖，dispatcher 推动后续状态，最终终止确认可达且控制块未提前释放 |

## 11. 实现前验收条件

以下是最小资格场景与判定，不在文档任务中执行，也不创建可运行项目或测试文件：

1. 在公开且未修改的目标 SDK 上完成 std.net 通知等待，另一个 CJThread 在等待期间仍能前进；
   分别确认受支持的调度上下文，不把普通路径的证明扩展到 foreign 或 exclusive 上下文。
2. 固定 native provider 版本、源码与目标平台，验证 NE01–NE15 与既有场景 48–51 及同向 Busy；
   再证明回调不触碰托管状态、GC 期间缓冲仍然有效、取消之后没有 UAF 或重复释放。
3. 证明已接纳数、native 字节、完成 credit 与控制 mailbox 均有界；满队列仍能取消与收尾；无法中断的 worker 不被假报退役。
4. 外部消费方只经[公共扩展面](provider.md)接入；纯库制品不拉入 native 依赖。没有该扩展面的实现与
   对应证据，不能称后端已经实现或已通过此项。
5. 每个平台分别证明读取消与消费、写失败计数、句柄退役与线程退出；版本号或成功路径不能代替这组证据。
   记录实际复制次数与资源开销之后才讨论性能，不复用附件的理论线程数量作为结果。

## 12. 最小验证方案

本节限定首个受控叶子文件 provider 的验证闭环，不扩大为流或全平台验收，也不预先声称任何结果。
它回答的是文件 I/O 能否从仓颉侧提交，经 native 等待，再回到仓颉侧安全完成。

### 12.1 验证范围

| 在范围内 | 明确不在范围内 |
| --- | --- |
| 一个 engine 实例、一个受控文件 provider、一条通知桥 | 多 engine、多 loop 负载均衡 |
| Async 与 Direct 各一条最小路径 | TCP／OS pipe／进程／TTY／UDP |
| cancel、close、abort、断连、引擎收尾 | 吞吐、时延、复制次数的横向比较 |
| 扩展面能否被**外部包**只依赖公共接口实现 | 扩展面签名冻结与稳定性承诺 |

选择文件 provider 作为第一项，是因为它同时覆盖“受控 worker、正数短传输、定位提交、精确进度”四类风险，
而这三类风险在 TCP 上会被平台差异掩盖。

### 12.2 最小配置

```text
engine      = 1 个，私有有界 worker 容量取最小值（如 1）
provider    = 文件数据 + 文件元数据（不含 watch/mmap/锁）
operation   = 每次只允许一个在途操作（同向槽语义下的最简形态）
完成容量     = 1（刻意取最小值，使控制与数据的竞争立刻暴露）
通知         = loopback，监听端在 native 侧、客户端用公开 std.net
时钟         = 真实的 oros.time 注入实例；再以 fake clock 复验 NE10
```

完成容量取 1 的场景用栅栏让唯一槽保持被占用，以固定控制操作与数据完成的交错。
M5 将完成容量设为 2，用两个独立资源各完成一项，再放行 dispatcher。M30、M36 也取 2，确保拒绝来自共享字节额度，
而不是完成槽不足；其余容量压力场景仍用 1。

### 12.3 必须成立的不变量

每一项都必须能被**独立观察**，不能靠另一项推导：

| 编号 | 不变量 | 观测方式 |
| --- | --- | --- |
| I1 | 每个已接纳请求恰好一次公开结算 | 以请求身份分别记录 `publish` 封存与公开完成；native 追踪已入队子集的入队、记录与 ack |
| I2 | 可信记录和权威归还先于公开 Completed | 分别记录 native 退役、`publish` 封存、权威归还、宿主归还接纳资源、公开提交和 `await`／Direct 恢复 |
| I3 | 退役先于复制 | worker／回调追踪记录退役；dispatcher 记录复制，调用方检查前缀及后缀哨兵 |
| I4 | 跨等待的 native 数据每方向只中转一次 | adapter／dispatcher 分别记录复制次数和字节数；用子视图及非零读前缀核对 |
| I5 | 传输量精确 | 比较 worker 系统调用实际进度与公开失败量；未知量不得通过 |
| I6 | 控制路径不受业务额度影响 | 调用方在唯一业务 credit 占用时发起 cancel／close；装饰器记录控制调用分发与结果 |
| I7 | 收尾不假报 | native 管理线程记录 join 确认；集成方消费确认并完成收尾后才报告 native 可销毁，宿主绑定收拢可以先完成 |

### 12.4 场景矩阵

不新增编号体系，直接复用既有轨迹；本表只规定**最小验证下必须先跑的子集**与通过判据。

| 顺序 | 复用轨迹 | 最小验证中的具体动作 | 通过判据 |
| --- | --- | --- | --- |
| M1 | PR01、PR02 | Async／Direct 分别固定停止已胜出而下游通知未交付，再放行 worker；反向固定许可先到 | 前者领取许可失败、数据系统调用为零；后者等待退役、保留实际进度；都只有一次结果 |
| M2 | PR03、NE03、NE15 | 占满唯一完成槽后同时 cancel + close | 控制请求进入，既有完成不被覆盖，终止可达 |
| M3 | NE04、I3、I4 | 读完成但延迟 drain | 延迟期间目的区哨兵不变；恢复后仅前缀被改写 |
| M4 | I5；NE05 留给 stream 资格验证 | worker 实际写入 `ab`，在同一请求的成功尚未锁存时向权威点提交注入的失败 | 公开失败量为 2，文件无重写；一并记录系统调用与失败锁存，不据此批准 stream |
| M5 | NE01、NE02 | 用容量 2 合并两份完成的 wake；分别控制入队发生在清除 armed 前后 | 每条记录只发布一次，队列清空；清除后入队能重新唤醒 |
| M6 | NE06、NE12 | 通知断连；启动认证失败 | 断连停止接纳并走故障退役；失败不发布可用引擎 |
| M7 | NE08、I7 | 保持 worker 晚完成；另在宿主绑定收拢后扣住最终 join 确认 | dispatcher 不早退；允许宿主 `shutdown` 返回，但最终确认被消费并完成收尾前不得报告 native 可销毁 |
| M8 | NE09、PR10 | Async／Direct 分别令停止先于 `Seek` 许可、取消到达原子阶段、成功后延迟 drain 再取消 | 第一例不移动位置；后二例定位成功且无额外位置查询；上层委托另按 PR10 验证 |
| M9 | PR06、PR07 | 用栅栏分别停在通知取得执行权之前和之后，发起注销；对到期唤醒复验。再用旧令牌注销并投递旧代完成记录 | 前一交错不执行回调；后一交错在回调退出前不返回、不回收控制项、不发布完成；旧令牌与旧记录不影响新登记或新请求 |
| M10 | PR12 | 从未获准的 foreign 上下文调用；另从已登记作用域用普通 `spawn` 创建子任务，传入同一 `FileViews` 后调用 | 两者都在接纳前抛 `IllegalStateException`；不登记 I/O 责任、不调用 `invoke` |
| M11 | PR13 | `three-observers` 先在 `BeforeDrain` 登记三者并取消第二个，再经既有 `AfterPublish` 停在封存返回后、权威归还前；让第四个 `await` 实际登记后才放行 | 放行前 `isCompleted=false`，四者均未恢复或返回；记录登记与恢复交接，四者只在公开完成后得到同一结果。第二个只在自己的下一检查点收到取消 |
| M12 | PR14 | 独立包通过 `bindFile` 先提交缺项能力集，再提交完整能力集 | 首次装配失败而无分发；合法外观只派送已声明操作 |
| M13 | PR15 | 构造错误 `sequence`／`retired=false` 的完成记录 | host 拒绝结算并上报协议故障，既有完成不被覆盖 |
| M14 | PR16 | 未 `attach` 就接纳；重复 `attach` | 前者拒绝；后者报错，旧 host 不被静默替换 |
| M15 | PR17 | `WriteAt` 携带绝对偏移和有界源视图 | 文件只在指定范围写入，且共享游标全程不变 |
| M16 | PR19 | 依次执行 `seek`、`length`、`close` 三类非字节操作 | 分别得到 `Count(pos)`、`Count(len)`、`Unit`；`transferred` 全为 0 |
| M17 | PR20 | 构造 `Count(n)` 与 `transferred` 不等的完成记录 | host 拒绝结算并上报协议故障 |
| M18 | PR18 | provider 声明定位读却执行顺序读 | 装配违约被定位为缺陷，不静默降级、不以 `Busy` 掩盖 |
| M19 | PR21 | 控制操作（`Close`）与业务完成并发 | 控制完成走独立预留，不计入业务 credit；业务完成不被覆盖 |
| M20 | PR22 | 引擎停止时分别卡住已接纳未派送的请求和已派送的 worker | 已接纳请求仍由原绑定结算；`shutdown` 前完成派送，之后不再 `invoke`；全部发布和归还前不销毁共享设施 |
| M21 | PR23 | 已接纳请求交给 provider 后，试图在 provider 侧改写记账 | 无此接口；`AdmittedRequest` 不暴露可写额度，记账只在 host 侧发生 |
| M22 | PR24 | 接纳因容量被拒 | `invoke` 未被调用；provider 无任何副作用，公开层 `Busy(0)` |
| M23 | PR25 | 在接纳后、交接前注入 native 分配失败，并拒绝后续完成存储分配 | 原异常经预留存储发布一次；native 入队数和 ack 数均为零，槽与 credit 可再次接纳 |
| M24 | PR26 | 固定命令入队与唤醒失败，控制取消先锁存、原请求晚报接受 `ab` | 只观察一次 `Cancelled(2)`；退役前不释放借用，且分发侧不补发零进度错误 |
| M25 | PR27 | 违规 adapter 在原请求仍运行时从 `invoke` 抛出；分别延迟、扣留可信退役记录 | 新接纳停止；晚到可信记录可以结算一次，没有记录时不能报告完成或可销毁 |
| M26 | PR28 | 在公共包装器关闭排空时先注入 I/O 失败，再注入可捕获的程序错误 | 必要释放执行一次，传原异常；不要求组合 provider 能装配 |
| M27 | PR29 | 传入非零起点的 `ByteView`，让单次上限小于视图长度 | 文件收到 `ab`，一次中转仅 2 字节；命令借标识引用 native 缓冲，不含托管地址 |
| M28 | PR30、NE04 | 延迟取消读的交付；独立控制旧代记录在新请求占用同一槽后到达，以及有效记录重复到达 | 首例 `XXX` 只在退役后一次变为 `abX`，最终 `Cancelled(2)`；另两例不复制、不重复释放，不结算其他请求 |
| M29 | PR31 | 独立包装配 A、B；以 Async 占 A 的槽，以 Direct 竞争；重复关闭 A；另注入装配提交前失败 | 公开 Busy 且宿主记录同槽冲突；A 释放一次，别名新读 Closed；B 仍可读；未提交资源由调用方释放一次 |
| M30 | PR32 | 两个绑定各可预留 `b`，引擎普通字节额度只容纳一个 `b`；让首个请求在 native 侧完成，延迟 ack，同时申请第二个 `b` | 第二个仅因共享字节额度返回 `Busy(0)`，无分发；首个 ack、封存、权威归还并公开完成后第二个可接纳 |
| M31 | PR33、PR09 | 另验预取消；主夹具固定命令已入队、未领许可，保持控制路径运行，分别触发用户 token 和 fake clock | 意图到达权威点并先胜，数据系统调用为零；退役后各发布一次 `Cancelled(0)`／`TimedOut(0)`；token、时钟及下游通知均安全注销 |
| M32 | PR34 | 装配游标为 7 的独占文件，顺序短读 2、失败转移 1、再做定位读与位置查询 | 位置为 10，两外观一致；追踪确认查询没有发送 Seek 或 Flush |
| M33 | PR35 | Async／Direct 分别验预取消 close、健康 abort、close 尚无或已有失败时被 abort 升级；记录公开结果与释放次数 | 无额外释放失败时，预取消及无首因的旧 close 得 `Cancelled(0)`，已有首因不改；健康及参与成功清理的 abort 成功；Closed 后新调用成功，旧 Async 观察不改，每资源只释放一次 |
| M34 | PR36、PR08 | 独立包经 `spawnScoped` 在协作挂起及恢复前后核对 owner，记录换 worker；恢复后以 `CancellationToken.none` 启动 Async 读并丢句柄。分别让任务返回、抛出并卡住退役；另取消仅 await 的 B | 恢复后仍登记到原 owner，未观测到迁移不计为验证了迁移；退役及借用归还后才交付原返回值或异常；B 不改变 A 的归属或结果 |
| M35 | PR37 | 普通读和写各在 native 决定成功后暂停 dispatcher，注入取消，再放行 | 公共结果保持成功；读前缀只复制一次、后缀不改，写系统调用不重做 |
| M36 | PR38 | 两绑定、两个完成槽、共享字节额度只够一次。分别暂停在 ack 后封存前、`publish` 封存后 `authorityRetired` 前；注入取消／到期并尝试接纳 B。另用一槽、一普通 credit 和仅够一次的字节额度，验证无竞争的连续同向短读／短写（Async、Direct） | 两段 `isCompleted=false`、不恢复等待者，B 均因字节额度 Busy 且无分发；封存前通知可安全达旧权威，封存后不能进入。权威块计入峰值；归还槽／额度／credit 后才公开，下一次连续调用无旧请求造成的 Busy |

TCP／OS pipe、进程和 UDP 不进入本矩阵；各资源需要独立的平台证据。
`P2-03` 的流证据入口见 [§12.8](#128-流资格的独立证据)。

### 12.5 不算通过的情形

以下每一条都曾表现为“看起来成功”，因此明确排除：

- 进程正常退出、无崩溃、无日志错误 —— 不证明 I1 到 I7 中任何一条。
- 只跑成功路径 —— 不证明取消、退役与容量竞争。
- 用 sleep 等待后观察到结果 —— 掩盖了唤醒丢失与 drain 顺序，须以事件计数与状态快照证明。
- 目的区内容正确只能证明字节与范围正确；复制次数须由复制事件独立证明。
- `isRunning` 为 false、`uv_close` 已调用、close callback 已到达 —— 都不等于线程已退出。
- 用测试内部钩子直接读 engine 私有状态 —— 那证明的是实现细节，不是公共可观察行为。
- 报告“无 UAF”仅因未崩溃 —— 须有退役时序证据，或经检测工具记录。

### 12.6 证据记录

每次运行至少记录 provider 版本与源码 SHA、平台与架构、配置取值及 M1–M36 的逐项结论（通过／未通过／未执行）。
记录各请求的接纳、领许可、仲裁、退役、完成、ack 与权威控制块归还，另记复制次数、最终 count 和预留峰值。未执行项附原因。
未执行项不得在汇总中计为通过。

### 12.7 门槛顺序

1. 独立包只依赖公共接口接通装配、受管调用与作用域收拢（M12、M29、M34）。
2. 通知桥与队列闭环成立（M5、M6）。
3. Linux 叶子文件 provider 通过停止、定位、退役、额度、通知与终结检查（M1、M3、M4、M7–M9、M30–M36）。
4. 之后才扩展 TCP／OS pipe、process 与其余资源。

任一步未通过时，后续步骤的结果不能用来反推前一步成立；这是单向门槛，不是加权评分。

首个 Linux 实现验证入口为仓库根目录的 [`scripts/validate.sh`](../../scripts/validate.sh)。在目标 SDK 环境中，从仓库根目录运行
`bash scripts/validate.sh ./validation-run`，其中 `validation-run` 必须尚不存在。
脚本构建独立消费包，保存原始日志、源码摘要和逐项矩阵。返回码 `0` 表示矩阵通过，`3` 表示已运行检查未失败但矩阵尚未闭合；
运行或构建失败返回非零，不能用冒烟成功代替门槛。

P1 定向日志为 `p1-eintr.log`、`p1-close-eio.log` 和 `p1-authority.log`。前两项只在验证链接中注入系统调用错误：
无进度的 `EINTR` 仅在原请求仍获许可时重试；`close` 先实际释放描述符，再注入 `EIO`，验证关闭仍完成且
`IOException.causes` 保留停止与释放错误的顺序。第三项在 `NativeAuthority` 构造内抛出预先取得的 SDK
`OutOfMemoryError`，验证交接前的失败清理和原错误交付；它不模拟 SDK 分配 `NativeAuthority` 实例失败。

P2 定向验证分四组：`p2-async-refusal` 区分 Async 发起、重复观察和 Direct 调用的异常位置，并确认拒绝未触发 native 提交；
`p2-await-context` 用普通任务和真实 `pthread` 回调观察被持住的请求，拒绝未授权等待但保留已完成结果的观察；
`p2-seek-range` 验证两种外观的动态越界、游标不变以及原生 errno 不被误分类；
`p2-write-progress` 区分非空写零成功与读 EOF，并检查 Linux 零进度写以 I/O 失败而非非法完成交付。

M23 在 native 请求分配返回 `ENOMEM` 后、发布前启用完成存储拒绝。用真实的 `Operation` 预留入口做反证：
新空读必须收到注入的拒绝，原非空读仍通过已预留的存储发布原异常。此故障仅针对完成存储，不模拟整个 SDK 堆耗尽。

M25 分开运行晚到和永久扣留两例。后者在独立进程只拦截原 native 记录的交付，让 B 继续关闭；A 不复制、
不发布、不 ack，原 native 字节和额度仍占用，shutdown 不返回。只有断言已持续成立且外部 watchdog 结束进程才通过。

M29 给两个文件各留一份普通完成和字节额度，使用两个 worker，先证明 A 暂停期间 B 读成功，再检查同 A 的 Direct
读返回 `Busy(0)` 且未分发。后续仍检查重复关闭及装配回滚的单次释放。

首轮原型使用 POSIX loopback 通知与有界文件 worker；其记录不验证 libuv loop 或 stream provider 的资格。

在 Linux x86_64 的 STS 1.1.3 上，M10 的外部 `pthread` 回调路径出现进程收尾崩溃。
不依赖 Oros 的 [`tests/consumer/native/foreign_min.cj`](../../tests/consumer/native/foreign_min.cj) 也能正常返回回调值，
随后在 `CJ_SchmonPreemptRunning` 收到 `SIGSEGV`。运行器遇到该信号退出会额外保留独立复现的日志和退出码。
在目标 SDK 能正常收尾前，不把这条路径计入通过，也不放宽 foreign 上下文的拒绝策略。

### 12.8 流资格的独立证据

`P2-03` 按已签收的[义务—实现—断言—证据表](provider-resource-kinds.md#7-义务实现断言证据)执行。
按资源、平台、架构、SDK、后端版本、源码及容量配置分别留存证据，不把 TCP 或 OS pipe 计入文件 M1–M36，也不继承文件通过结论。

- 分别证明首个短前缀、临时无数据与 EOF、读停止后实际消费量及缓冲退役、写失败量与后到原因、半关闭和真实退出。
  选择 libuv 时另验回调内 accessor、`nread=0`、`read_stop` 及实际回调寿命。
- Linux OS pipe 短写使用实际提交量 `n > PIPE_BUF`，必须观察到内核的真实 `0 < k < n`；
  以 `k` 和对端收到的前缀为预期，不用不超过 `PIPE_BUF` 的请求模拟短写。只在 TCP 核对同绑定反向读写；OS pipe 分别核对独立读端和写端。
- 分开记录停止先于再次许可、回调或就绪退役、ack、封存、权威归还、公开完成和真实 join。
  无可区分轨迹的交错按 `partial`／`not-run` 记录，不凭睡眠、取消确认或已有文件证据补齐。
- 终结预留须另验分配失败，不以业务完成 credit 耗尽代替。分资源定向证据之外，还须保留同一源码的全部既有 Daily 文件回归。
- 经 §1.1 生产入口分别装配真实文件与 TCP、真实文件与 OS pipe。分三轮隔离瓶颈，确认其余维度有余量：
  - **共享字节**：两份普通 credit 可用，两个请求单独均可接纳但总和超额。交换先占方；另一侧 `Busy(0)` 且零 `invoke`／native 命令，先占方公开完成后另一侧可接纳。
  - **共享普通 credit**：`ordinaryCompletions=1`，字节足够两项、两绑定已提交，所用方向和 driver 各自有余量。分别让文件或流占住唯一 credit；另一侧仅因 credit 得到 `Busy(0)`，零 `invoke`／native 命令。先占方公开完成后，复验被拒请求成功。
  - **共享绑定槽**：`maxBindings=1`，仅持有一个文件绑定，无在途数据操作。用合法流端点尝试装配，须因绑定槽满得到 `Busy(0)`，无外观、`attach`、`invoke` 或原生 `Close`。拒绝后由调用方用原端点按其方向读或写，对端核对前缀；文件绑定退役、槽归还后，用同一端点装配成功，再由宿主负责一次释放。
- 另验关单绑定不影响另一 driver、部分初始化回滚。混合退出轮次在两个 driver 都有在途请求时发起两个并发组合 `shutdown`。
  计划沿用文件侧现有验证链接的 `BeforeNativeStop`，把文件 driver 停在宿主已收拢、尚未请求文件 native 退出的位置，使文件 join 确认尚不可达。
  确认两调用均已进入组合收尾路径，且宿主 `stopped` 为真、文件 join 未确认时两者均未返回。放行文件侧后，须待两侧真实 join 确认均已消费且最终引用已归还，才出现两次组合返回。
  轨迹须区分等待者已进入和任务仅启动，不能用 sleep 或仅凭场景最终退出判定。独立宿主、托管替身和单 lane 探针均不能替代混合证据。
