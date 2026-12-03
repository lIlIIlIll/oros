# oros.io 异步设计依据与取舍

> 设计记录（冻结输入）。本页区分官方契约、采纳规则与本提案新增承诺。规范签名及最终行为以 [interfaces.md](interfaces.md) 为准，
> 没有性能测量或生态独创性结论。

共享短名按[基础契约](../../oros/foundations.md)解释：ByteView 归 [oros.bytes](../../oros/foundations.md#2-byteview)，
CancellationToken／CancellationSource 归 `oros.concurrent`，分别见[令牌](../../oros/foundations.md#3-cancellationtoken)与[取消源](../../oros/foundations.md#4-cancellationsource)。
MonotonicInstant 归 [oros.time](../../oros/foundations.md#5-monotonicinstant)；IOOptions、Operation 和 I/O 错误仍归 oros.io。

阅读与交付依赖为[十四页完整闭包](design.md#1-范围与阅读入口)，来源表及共享规范不得由旧归档替代。

## 1. 比较方法

显式异步把等待写在调用点，直接式让轻量任务在普通调用栈中挂起。比较对象是可观察契约，不是语法优劣，也不把某个运行时的实现限制升级为所有异步 I/O 的必然限制。

| 维度 | 必须回答的问题 |
| --- | --- |
| 调用与启动时机 | 调用即尝试，还是必须 poll、await 或调度后才开始？ |
| 立即完成 | 能否不挂起？结果稳定性与分配代价是什么？ |
| 单次与整段进度 | 短成功是否合法？失败能否确定累计前缀？ |
| 取消请求与最终完成 | 发请求之后，原请求是否已经停止访问内存？ |
| 内存存活与复用 | 谁保活、谁固定地址、什么时候能改写或归还池？ |
| 并发上限 | 双工、同方向冲突和定位 I/O 是否分别规定？ |
| 背压与硬容量 | 等待由阈值触发，还是内部有效负载确有容量上限？ |
| flush、半关闭与关闭 | 接受、向下提交、结束方向、释放所有权分别在哪里发生？ |
| 后端支持 | 就绪式、完成式、阻塞式各自怎样满足相同结果契约？ |

## 2. Tokio：分清单次与整段取消

证据固定为 Tokio **1.54.1**，不是当前 main：
[`AsyncReadExt` 官方源码](https://raw.githubusercontent.com/tokio-rs/tokio/tokio-1.54.1/tokio/src/io/util/async_read_ext.rs)
的 read 注释（109–152 行）允许短读；空请求与 EOF 都可返回 0；read 被 `select!` 的另一分支抢先完成而丢弃时保证未读。
read_exact 注释（272–298 行）则明确取消不安全，可能已经读取，错误不提供精确累计量。

[`AsyncWriteExt` 官方源码](https://raw.githubusercontent.com/tokio-rs/tokio/tokio-1.54.1/tokio/src/io/util/async_write_ext.rs)
的 write（75–109 行）可短成功；write_all（344–364 行）可能部分写入，取消后重调会从输入开头写。flush（1245–1265
行）的取消安全允许已经部分提交，但缓冲已按提交量推进。因此“取消安全”不等于“没有副作用”，也不能概括成“所有异步读写都取消安全”。

| 采纳 | 不照搬／新增承诺 |
| --- | --- |
| 单次与整段分层；pending 按实际接受量推进 | 不采用 drop 即取消模型；操作调用即尝试，丢掉句柄不停止 I/O |
| 立即完成与需要挂起都合法 | 所有失败最终给出当前公开调用的精确进度，包括取消后的晚完成；这是本提案额外承诺 |

## 3. .NET：稳定结果与明确缓冲使用期

[`ValueTask<TResult>` 官方文档](https://learn.microsoft.com/en-us/dotnet/api/system.threading.tasks.valuetask-1?view=net-9.0)
要求实例通常只消费一次，不能重复 await 或混合消费方式；立即成功时可能省去 Task 分配，但多字段结构会增加复制及状态机大小。官方建议默认使用
Task，只有性能分析证明收益后才选择 ValueTask。此链接指定 net-9.0，Learn 内容可能跨版本维护，不据此声称某个当前实现的固定分配次数。

**采纳：** 允许立即携带结果，挂起时才需要等待状态。

**本提案选择：** `Operation` 可重复观察稳定的最终值或异常。数组和视图不自动快照，重复 await 不延长使用期。不引入 ValueTask
式单次消费约束，也不宣称某种载体天然更快或跨语言绑定零分配。

[System.IO.Pipelines 官方文档](https://learn.microsoft.com/en-us/dotnet/standard/io/pipelines)
把 `AdvanceTo` 的 consumed 与 examined 分开：前者推进消费，后者告知已检查的位置；返回缓冲在 AdvanceTo
后不能继续使用。`PauseWriterThreshold` 与 `ResumeWriterThreshold` 控制 `FlushAsync` 等待和恢复，
用双水位避免频繁切换。这些阈值不等于硬内存容量。

**采纳：** 显式消费、缓冲使用期、背压。

**本提案选择：** `peek/consume` 只暴露连续只读段，不引入完整分段管线或 examined 游标。固定容量 pipe 在满时停止接纳新字节，
而不是允许突破高水位后仅发出背压信号。需要保留扫描内容的解析器自己维护有界状态，不能等旧视图自动增长。

已成功发布的管道 peek 视图，其内容保证由读侧自身的后续失效动作结束。对端异常可以废弃队列并拒绝新消费，但不能提前改写已发布区间。
这是本提案的组合契约，不声称 Pipelines 已提供完全相同的跨端终结规则；代价是异常终结后仍可能需要保留原存储，不能立即归还复用池。

## 4. Java SE 21：取消结果不等于原请求退役

[AsynchronousChannel](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/nio/channels/AsynchronousChannel.html)
的 Future.cancel 不保证底层 I/O 能被停止；取消可使同类后续操作进入错误状态。文档建议丢弃参与取消读写的缓冲，或在通道仍开时避免访问它们。
不能把 Future 已取消解释为缓冲已安全归还。

[AsynchronousByteChannel](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/nio/channels/AsynchronousByteChannel.html)
允许实现限制每方向一个在途操作，冲突分别报 ReadPendingException、WritePendingException；
缓冲直到操作完成都不得并发访问。
[AsynchronousFileChannel](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/nio/channels/AsynchronousFileChannel.html)
没有共享当前位置，每个读写显式指定 offset，可有多个在途请求且无提交或回调顺序保证。流的方向槽与文件的定位并发必须分开设计。

**采纳：** 同方向上限、显式 offset、无完成顺序承诺。

**本提案更强的承诺：** Completed 之前原请求的最终进度已结算且不会再访问借用内存。取消确认本身不能触发 Completed；
不能确定精确进度的旧入口不得以 transferred=0 冒充合规后端。代价是取消和 deadline 之后可能仍须等待原请求自然结束。

## 5. Python asyncio：结构化收尾与不同输出边界

[Task cancellation 与 TaskGroup](https://docs.python.org/3/library/asyncio-task.html#task-cancellation)
说明取消在任务有机会时注入，清理应使用 try/finally，TaskGroup 退出等待子任务完成。
[wait_for](https://docs.python.org/3/library/asyncio-task.html#asyncio.wait_for)
等待实际取消，因而总等待时间可能超过 timeout。这里引用官方维护文档的一般契约，不把新增版本的任务 API 引入本提案。

[Streams](https://docs.python.org/3/library/asyncio-stream.html#asyncio.StreamWriter)
分别提供 write、drain、close、wait_closed。drain 与高低水位流控交互，不是落盘或远端确认。

**采纳：** 宿主作用域负责取消后的收尾，任务不能先展开借用数组所在的栈再留后台 I/O 访问它。

**本提案选择：** I/O 包不再提供 spawn、TaskGroup、select；`close` 本身就是可等待的释放边界。`flush` 提交本层全部
pending 并向下传播，不改写成“降到低水位”；`shutdownWrite` 只结束写方向；`abort` 跳过排空但仍等待借用退役。

跨层停止另由内部上下文表达：用户 token 和绝对 deadline 原样保留，局部 Operation 取消与创建任务取消在子方法热启动前继承。
清理保护只保证释放继续，不得恢复排空许可。创建者持有归属，其他观察者被取消不自动取消共享操作；
由于 await 没有独立放弃等待的形式，观察者取消处理可能延迟到共享操作结算。这些是本提案新增的宿主绑定政策。

## 6. WHATWG Streams：阈值、ready 与单次 write 不同

[WHATWG Streams 官方源码](https://raw.githubusercontent.com/whatwg/streams/main/index.bs)
是 main 的滚动规范，而非固定发布快照。269–281 行将 desiredSize 定义为高水位减队列量；4444–4503
行明确其可以为负、ready 表示背压解除、某次 write 的 Promise 与 ready 不同，且 write 成功可能仅表示被下层接受。可变
chunk 在 write 结果结算前不应被改写。4173–4190 行说明底层 write 的 Promise 与队列量结算的关系。

**采纳：** 接受不等于最终送达；写输入在最终完成前不得修改；背压必须有可等待边界。

**本提案选择：** 不复制 Streams 的完整排队策略、微任务排序或 BYOB detach 机制；不让同方向操作在内部无界排队。pipe
的固定容量仅约束自身有效负载，不包括调用方数组、视图保活、任务状态或内核缓冲。

## 7. Go：普通调用形式与每操作取消分离

[`net.Conn` 官方源码](https://raw.githubusercontent.com/golang/go/master/src/net/net.go)
（121–180 行）允许多个 goroutine 并发调用；deadline 是绝对时刻，影响未来及在途 I/O；写超时仍可返回 n>0。
这是直接式等待和精确进度的有效参考，不代表所有 io.Reader 都支持 context。

[`DialContext` 官方源码](https://raw.githubusercontent.com/golang/go/master/src/net/dial.go)
明确 context 在连接成功之后的到期不影响连接。该链接和 net.go 都是 master 实现注释，不能当作固定发布版的性能事实。

**采纳：** Direct 在轻量任务中直接调用，外部等待由调度器挂起；绝对总截止时间、错误与进度并存。

**本提案选择：** 用户取消信号和 deadline 通过每次调用的 IOOptions 传入，操作句柄及宿主停止另由内部上下文继承。
不通过临时修改共享连接 deadline 模拟局部取消。不承诺所有后端原生可中断；
不可中断的阻塞回退进入有界隔离工作池，等待自然结束。

### 7.1 仓颉接入依据

[固定源码与平台资格](../../oros/platform.md)表明，公开 Mutex／Condition、原子量和 spawn 可用于普通库的协作等待与任务组合。
这不意味着任意标准 Future.cancel 已有可注册的即时通知，也不意味着 ThreadGroup 已完成 I/O 归属登记、停止继承和退役等待。
Oros 自有取消源提供通知路径；外部宿主须显式满足接入契约，foreign／exclusive 上下文不能由普通 CJThread 路径类推批准。

标准写包装器的失败累计量缺失，不能用零进度或请求长度代替；自有精确 fs／net 后端仍可在公开 FFI 上实现。
短期 acquire/release 不授权指针跨任意等待，因此就绪式即时调用与完成式 native 中转分开处理。
读的中转在原请求退役后交付最终前缀，写的中转在提交前完成；取消不缩短公开借用期。
Operation.await 可以映射到普通方法与协作等待，不要求新增 async/await 语法。
这些条件只落实既有跨语言取舍，不改变关闭、定位与已发布视图的结果。

### 7.2 Native Engine 的取舍

具体后端路线见 [Native Engine 协议](../../oros/native-io.md)；本节只记录为什么这样选。

| 选择 | 收益 | 承担的成本 |
| --- | --- | --- |
| libuv-first | 跨平台 OS 等待、句柄与回调模型已有成熟实现；v1.53.0 起写进度可通过公开 accessor 观察到 | 引入可选的第三方原生依赖；每个平台仍须独立取证，版本号不算平台结论 |
| 独立 loop 加私有有界 worker | 引擎可以与仓颉调度解耦，回调不触碰托管状态 | 需要自建命令／完成协议、ID generation 与 quiescent 屏障，实现面明显大于直接套线程池 |
| 不用全局工作池当隔离 | 不为“多开 loop”伪造隔离；文件与 DNS 的共享池事实被显式承认 | 自有 worker 的容量策略与线程预算须自行证明有界 |
| loopback 通知而非 std socket 句柄提取 | 只用公开 std.net 就能唤醒普通 CJThread，不依赖私有 fd | 需要一次性的高熵认证、握手期限与失败清理；通知连接 EOF 与业务 EOF 必须分开 |
| 通知只做唤醒 | 唤醒合并、丢失与重复都无害，完成数由队列状态决定 | dispatcher 必须 drain 到空；不能用通知次数或 `isRunning` 判定进度与退出 |
| 不早退 | 避免在回调仍可能访问控制对象时释放引擎 | 关闭可能超过管理期限，收尾必须等自然退役而不是强杀线程 |

## 8. 汇总的设计决策与代价

| 选择 | 收益 | 必须承担的成本或边界 |
| --- | --- | --- |
| 两个公共前端、共享语义核心 | 业务可选择显式等待或直接式调用，同一算法与状态规则 | 宿主须提供可挂起任务；不为每次 I/O 新建任务 |
| 稳定 Operation | 重复观察不重放 I/O，收尾结果可共享 | 状态须活到结果不再需要；不承诺零分配 |
| 精确失败进度与 CopyException.pending | 可先处理未接受后缀，不重复读源或重写前缀 | 原请求退役前不能报告完成；调用方工作区的失败后缀须复制一次 |
| 同方向 Busy，双工可并行 | 避免无界排队，冲突在当前操作边界明确 | 工具仍须调用方整段独占；Busy 不应忙轮询 |
| 固定容量 pipe | 内部有效负载有硬上限，生产者自然等待 | 有写入与读出复制；peek 可省去读出复制 |
| 默认借用下层 | 临时包装器不意外关闭共享所有者的资源 | 不能靠关闭借用下层强停本层；不可中断时收尾延迟 |
| close 无论失败也释放 | 取消不会遗留无人负责的半开资源 | 取消限制排空而不保证立即返回；close 后不恢复 pending |
| seek 游标提交与成功统一仲裁 | 泛型缓冲器可据最终成功／失败处理缓存，不需新增定位异常信息 | 提供者须保证失败不改逻辑游标；包装器不能在子成功后另报取消；先前 flush 不回滚 |
| 内部停止上下文贯穿关闭链 | 局部取消、宿主取消与 token/deadline 一致阻止重新排空 | 提供者须在热启动前绑定，清理阶段仍保留停止状态；不能用返回句柄后补取消代替 |
| 对端异常不撤销已发布 peek 内容 | 合法消费者在首次恢复后仍可检查成功结果 | 存储保留至读侧自主失效，异常结束不等于立即池化回收 |
| 同步与异步分立 | 原同步调用契约不被重写 | 不提供把任意同步 Reader 偷套工作池的隐式转换 |

沿用非空 read 的 0 表示当前 EOF，空请求的 0 由请求长度区分，不增加 EOF 标志。不引入
DropNewest/DropOldest、通用调度框架或公共完成回调。就绪式驱动内部的 WouldBlock 不泄露为公共 0。
所有复制次数和复杂度是设计约束，尚未形成任何吞吐、时延或内存实测结论。
