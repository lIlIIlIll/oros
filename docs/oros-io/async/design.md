# oros.io 双模型异步 I/O 设计与架构

> 设计记录（冻结输入）。本文面向库设计者、实现者和接口评审者。接口采用语言无关规范记法，不承诺新的 async/await 语法；可编译入口以源码和 [API 手册](../../oros/api.md) 为准。
> 仓颉公开同步与 spawn 可组合协作等待，但具体绑定仍须满足上下文、通知与退役条件，不能据此批准任意宿主。

## 1. 范围与阅读入口

本设计在提议包 `oros.io` 中分别定义显式异步 `Async` 模型与轻量任务直接调用 `Direct` 模型。两套公开类型各自完整，
共享字节、错误、缓冲与生命周期语义，不要求每个平台实现两份系统调用。原同步 `Reader` 等名称及行为不变，不提供隐式同步转异步适配。

全库职责与建设顺序见 [Oros 总览](../../oros/design.md)，共享规范见[基础契约](../../oros/foundations.md)：
ByteView 归 [oros.bytes](../../oros/foundations.md#2-byteview)。
CancellationToken／CancellationSource 归 `oros.concurrent`，分别见[令牌](../../oros/foundations.md#3-cancellationtoken)与[取消源](../../oros/foundations.md#4-cancellationsource)。
MonotonicInstant 归 [oros.time](../../oros/foundations.md#5-monotonicinstant)。

| 文档 | 职责 |
| --- | --- |
| [interfaces.md](interfaces.md) | I/O 两套模型、IOOptions 与 Operation 的规范签名，以及并发、缓冲和资源状态契约 |
| [rationale.md](rationale.md) | 官方语言设计证据、采用边界与成本取舍 |
| [behavior.md](behavior.md) | 两套模型的逐步行为推演与完整使用流程，不是运行报告 |
| [同步设计](../design.md) | 能力分离、默认借用和原同步模型；其异步范围外说明仅约束该同步文档集 |
| [Native Engine 协议](../../oros/native-io.md) | 可选 OS 等待后端：命令／完成队列、通知协议、退役与退出顺序 |
| [Provider 接入规范](../../oros/provider.md) | 扩展面契约：接纳、停止登记、完成发布、时钟端口与合规检查表 |

**交付依赖。** 完整规范由三个目录的十四页组成，须按同一快照阅读并保持相对目录结构：

- `oros/` 的 [design.md](../../oros/design.md)、[packages.md](../../oros/packages.md)、[platform.md](../../oros/platform.md)、
  [foundations.md](../../oros/foundations.md)、[native-io.md](../../oros/native-io.md)、[provider.md](../../oros/provider.md)。
- `oros-io/` 的 [design.md](../design.md)、[interfaces.md](../interfaces.md)、[rationale.md](../rationale.md)、[behavior.md](../behavior.md)。
- `oros-io/async/` 的本页、[interfaces.md](interfaces.md)、[rationale.md](rationale.md)、[behavior.md](behavior.md)。

共享类型以 foundations.md 为准，I/O 公共错误以父级 interfaces.md 为准，本页两套模型的签名以本目录 interfaces.md 为准。
仅 async 子目录、全库总览六页或较早的同步快照都不构成完整规范。
完整归档须包含同版本十四页并保持相对目录结构；源文档也可按这一闭包阅读。
现有两个异步 tar 及其他旧归档不覆盖、不作为当前规范入口。

设计不实现 `std.io`、runtime、平台驱动、文件打开、网络连接或宿主任务框架，不引入 local-mode、公开 Poll/Waker、回调
API、事件循环框架、无界写队列或丢字节策略。实验性的具体 API 仍须经实现验证，不能据本文推导实测性能。

## 2. 两个前端、一个语义核心

共享核心负责短传输与精确进度、缓冲状态、终结原因锁存、生命周期与操作槽。宿主负责当前任务挂起／恢复、结构化收尾和单调时钟。
平台驱动负责就绪等待、原请求退役与稳定内存。这些是职责划分，不要求实现者创建同名类或目录。

宿主与第三方提供者的接入责任见[接口第 2 节](interfaces.md#2-取消选项与操作结果)：停止上下文须在下层热启动之前继承，
不能仅靠同一个 IOOptions 传递局部取消。创建者保留操作归属，并发观察不转移归属；保护释放也不能清除禁止排空状态。

仓颉绑定使用 `oros.concurrent` 或合规外部宿主，按[接口第 2.8 节](interfaces.md#28-仓颉宿主绑定边界)接入公开 Mutex／Condition、原子量和 spawn；
标准 Future.cancel 不等同于该通知协议。await 可映射为普通方法和协作等待，不依赖新增语言语法。

### 图 1：分层架构

```mermaid
flowchart TB
    accTitle: 双模型共享语义核心
    accDescr: Async 和 Direct 两个前端经过同一语义核心与宿主等待机制接入三类平台驱动。
    A["Async 调用方"] --> AF["显式异步前端"]
    D["Direct 调用方"] --> DF["轻量任务前端"]
    AF --> C["共享语义核心"]
    DF --> C
    C --> H["oros.concurrent／合规宿主绑定<br/>挂起与恢复"]
    H --> R["就绪式驱动"]
    H --> P["完成式驱动"]
    H --> B["有界阻塞回退"]
```

Direct 可以直接挂起当前任务，不强制创建 Operation 再等待；Async 返回可等待结果。二者均不为每次读写 spawn 新任务，
不要求后端实现两套系统调用。内存动作复用同一存储算法，可以立即完成，不启动工作线程。

| 驱动 | 接纳与等待 | 精确完成及成本边界 |
| --- | --- | --- |
| 就绪式 | 非阻塞尝试；WouldBlock 仅在内部登记就绪等待，唤醒后重试，仍可能再次 WouldBlock | 即时 foreign 调用可在许可内短期 acquire/release，指针不跨等待或下一轮登记；公共非空 read 的 0 仍是当前 EOF，按实际传输结算 |
| 完成式 | 提交原请求，保留句柄与自有 native buffer 到原请求及通知退役 | 写提交前中转；读在退役后复制最终有效前缀，失败也交付该前缀再发布精确错误；不设计长期托管数组 pin |
| 阻塞式回退 | 仅用于确无原生支持且可确定精确进度的操作，进入隔离且有界的阻塞工作池 | 不在调度工作线程阻塞；接纳耗尽则基础操作 Busy(0)、无 I/O 副作用、释放槽且不排队；已运行且不可中断则等待自然结束 |

Busy 不必意味着对象上有另一项同向 I/O，也可能是有界后端无法接纳。工具不自动重试，调用方等待外部容量事件或调整工作组织，不能忙轮询。
本版采用**失败即返回的接纳政策**：配额不足时立即 Busy(0)，由应用的并发组织减少过载；provider 不额外提供可组合的容量等待能力，
因此也不新增 `waitCapacity` 之类的入口。需要等待的调用方依据自身的容量观测（例如并发限额）决定何时重试，不能把 Busy 当轮询信号。
这与内存管道“容量已满则保留当前写并挂起”是两回事：管道挂起是数据路径上的背压，这里拒收是后端接纳失败。
本设计不增加线程池配置 API，也不把任意同步 Reader 套进工作池就称为原生异步。

各后端与仓颉公开能力的对应及资格见[平台页](../../oros/platform.md#3-四类接入资格)。
标准 OutputStream／File／TCP 写的泛型包装器丢失失败累计量，不因被放入工作池就成为合规后端。
完成式中转不缩短公开借用期，完整顺序见[接口第 5.3 节](interfaces.md#53-借用与保活)。

**具体引擎路线。** 一个可选实现是 [Native Engine 协议](../../oros/native-io.md)：独立 native loop 加有界 worker，
经命令队列接纳、经 loopback 通知唤醒普通 CJThread dispatcher、经完成队列发布结果。
它是“完成式”驱动的一种实现，不是唯一实现：本页的分层图、公开状态机与纯内存管道图仍然成立，
不因该引擎存在而改成“所有 I/O 都经过 native”。未启用 provider 时，就绪式与内存路径的等待行为不变。

## 3. 等待模型与成本

| 维度 | 显式 Async | 直接 Direct |
| --- | --- | --- |
| 启动 | 方法调用即尝试，可返回已完成 Operation | 方法调用即尝试，可直接返回 |
| 等待 | await 挂起当前任务 | 普通调用栈内挂起当前轻量任务 |
| 业务结果 | await 观察 T，可重复观察，不重放 I/O | 调用返回 T，一次执行 |
| 异常位置 | 纯参数错误同步；依赖实际状态的范围错误与运行结果由 await 观察 | 调用点抛出，已完成副作用不回滚 |
| 取消 | IOOptions、requestCancel 或宿主取消，只发停止请求 | IOOptions 或宿主取消，只发停止请求 |
| 缓冲归还 | Operation Completed 后 | 调用返回／抛出后 |
| 同方向冲突 | 同一实例槽 Busy，不排队 | 相同实例槽 Busy，不排队 |
| 截止时间 | 同一绝对时刻，工具不重置 | 相同规则 |
| close／abort | 均可等待；abort 无 options 且不可取消 | 均可能挂起；abort 同样不可取消 |
| 立即完成成本 | 允许直接携带结果，不承诺零分配 | 不强制先分配操作载体 |
| 挂起成本 | 等待状态、句柄、必要的稳定内存 | 任务栈／续体、句柄、必要的稳定内存 |

### 图 2：同一次 I/O 的两种等待位置

```mermaid
sequenceDiagram
    accTitle: 显式等待与直接式挂起
    accDescr: 两个分支均由驱动最终完成后恢复任务，Direct 等待不占用调度工作线程。
    participant U as 调用方
    participant F as 前端
    participant S as 任务调度
    participant D as 驱动
    alt Async
        U->>F: read(destination)
        F->>D: 提交原请求
        F-->>U: Operation
        U->>S: await，挂起
        D-->>S: 原请求退役与最终结果
        S-->>U: 恢复，观察结果
    else Direct
        U->>F: read(destination)
        F->>D: 提交原请求
        F->>S: 挂起当前轻量任务
        D-->>S: 原请求退役与最终结果
        S-->>U: 恢复，调用返回或抛出
    end
```

立即完成时不必经过挂起路径。任务调度与平台驱动不能在内部锁或短临界段中重入执行用户续体。

## 4. 取消、完成与内存

### 图 3：停止请求不等于操作完成

```mermaid
stateDiagram-v2
    accTitle: 操作停止与完成状态
    accDescr: 请求停止只改变意图，原操作结算且不再访问借用内存后才能完成。
    [*] --> Pending
    Pending --> Pending: requestCancel：只请求停止
    Pending --> Stopping: 观察并锁存停止原因
    Pending --> Completed: 成功或失败已安全结算
    Stopping --> Completed: 等待原操作退役与进度结算
    Completed --> Completed: 重复 await 无 I/O，晚取消无效
    note right of Completed
        仅 Completed 可归还缓冲
    end note
```

所有终结原因竞争同一次锁存。字节传输停止先锁存时，计数仍等待原请求结算，可以出现 Cancelled(请求全长)。成功先提交则晚取消不影响结果。
seek 的游标提交与成功统一仲裁：准备阶段可停止，提交后不能再失败为取消，包装器委托链也不能另行覆盖子定位成功。
这使缓冲读取器仅按子调用的成功／失败结算缓存，无须取消后追加位置查询。deadline 是停止工作的时刻，不是保证返回的时刻。
详细入口顺序、别名限制和 copy 后缀所有权见[接口第 5 节](interfaces.md#5-入口停止并发与内存使用期)。

## 5. 固定容量背压

### 图 4：容量 4 的生产与消费

```mermaid
sequenceDiagram
    accTitle: 固定容量管道背压
    accDescr: 写满后写 e 等待，读出 ab 释放空间并唤醒写者，最终未读 cde。
    participant W as 生产者
    participant P as 容量 4 管道
    participant R as 消费者
    W->>P: write(abcd)
    P-->>W: 4
    W->>P: write(e)
    Note over W,P: 满，等待，不增长容量
    R->>P: read(容量 2)
    P-->>R: 2，内容 ab
    Note over W,P: 空间已释放，唤醒写者
    P-->>W: 1，接受 e
    Note over P: 未读 cde，size=3
```

图中的等待可由 await 或 Direct 调用表达，字节结果一致。peek 只暴露当前连续段，consume 释放空间；不引入 examined
或公开可写内部缓冲。ByteQueue 暂空仍是当前 EOF，不改成等待型管道。

对端 abort 可废弃逻辑队列，但已成功发布的 peek 视图保留内容，直到读侧自身执行后续失效动作。
因此消费者在 await 尚未恢复时也不会收到已被对端撤销的成功视图；新读取和正数 consume 仍按 BrokenPipe 拒绝。

## 6. 资源与写方向分立

### 图 5：资源生命周期

```mermaid
stateDiagram-v2
    accTitle: 资源关闭与中止
    accDescr: close 接纳后无论失败也关闭，abort 可升级正在关闭的资源，释放只执行一次。
    [*] --> Open
    Open --> Open: flush 失败，保留 pending
    Open --> Closing: close 接纳
    Open --> Aborting: abort
    Closing --> Aborting: abort 升级，停止排空
    Closing --> Closed: 收尾完成，成功或失败
    Aborting --> Closed: 原请求退役并释放
    Closed --> Closed: 新 close 或 abort 无操作
    note right of Open
        对端终态独立于本端 Closed
    end note
```

close 的选项与内部停止上下文共同限制排空，预取消仍释放；leaveOpen=true 不能为强停本层而关闭借用下层。
进入拥有下层的 close 之前必须继承禁止排空状态，不能先热启动再调用 requestCancel。不可中断后端的 close/abort 都可能等待。
旧 close Operation 保留其原结果，新调用已 Closed 的 close/abort 则无操作，不重放错误。

### 图 6：写方向半关闭

```mermaid
stateDiagram-v2
    accTitle: 写方向终结独立于资源释放
    accDescr: 半关闭经 Finishing 到 Finished，正常队列读尽才 EOF，读方向仍可用且资源仍需关闭。
    state "Open" as WriteOpen
    [*] --> WriteOpen
    WriteOpen --> WriteOpen: 写槽冲突 Busy，不接纳
    WriteOpen --> Finishing: shutdownWrite 接纳
    Finishing --> Finished: 排空并终结，失败也终结
    Finished --> Finished: flush 或再次 shutdownWrite 无操作
    note right of Finishing
        资源 close 或 abort 可接管收尾
    end note
    note right of Finished
        正常结束：已接受数据读尽才 EOF
        读方向可用，isClosed=false
        对端异常为 BrokenPipe，不是 EOF
    end note
```

Finished 后新写（包括空写、定位写和长度修改）Closed，查询与定位不因半关闭被禁止；写端资源仍须 close/abort。
包装器半关闭失败仅保证本层 Finished，不保证下层已发送 EOF。管道正常终态一旦提交，后到 abort 不得丢弃已承诺供对端读尽的数据。

## 7. 同一流程的模型映射

以下只展示调用形状。参数校验、短传输循环、精确进度与资源收尾均由[接口规范](interfaces.md)定义；
[行为页](behavior.md#3-完整流程有界管道生产与消费)给出完整错误与 finally 路径。

| 动作 | Async 轨迹 | Direct 轨迹 |
| --- | --- | --- |
| 精确读头部 | 在宿主任务中 `await readExactAsync(input, header, options: opts)` | 在轻量任务中 `readExactDirect(input, header, options: opts)` |
| 复制剩余输入 | `await copyAsync(input, output, buffer: work, options: opts)` | `copyDirect(input, output, buffer: work, options: opts)` |
| 管道生产者 | 宿主结构化子任务中 `await writeAllAsync(writer, payload, options: opts)`，再 `await writer.shutdownWrite(options: opts)` | 轻量子任务中 `writeAllDirect(writer, payload, options: opts)`，再 `writer.shutdownWrite(options: opts)` |
| 管道消费者 | 另一结构化子任务中 await read/copy，暂空挂起，正常耗尽后结束 | 另一轻量任务中直接 read/copy，暂空挂起，正常耗尽后结束 |
| 异常恢复 | 等操作最终异常，先处理 CopyException.pending，再决定是否继续 | 调用抛出时已结算，同样先处理 pending |
| finally | await close；不能正常排空时 await abort，等清理完成 | close／abort 可能挂起，等清理完成才退出任务 |

没有文件打开、连接或任务启动的新公共接口。宿主提供可挂起上下文、结构化子任务与取消保护的清理阶段；平台包按实际能力提供 ReaderAt、独立双工方向和
Resource，不用全能 Stream 基类补齐不适用的能力。
