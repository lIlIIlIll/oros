# Oros 决策记录

下列取舍约束后续设计与实现，不声明相应代码已经交付。现况和证据见 [PROGRESS.md](PROGRESS.md)。需要替换决策时，追加新 ID 并标记旧决策由谁替代；说明新事实、被重新比较的方案、影响的规范义务和迁移／验证计划。没有新证据的实现差异或验证困难，按缺陷或缺口处理，不重开设计选择。

## D-001：复用官方工具链，从公开接入面扩展

**采用。** 保留标准类型身份、标准调度和 GC。用自由函数、自有类型或公共 provider 契约扩展；不采用兄弟包 `internal`、私有 Runtime API 或平行标准类型作为捷径。原因是 intrinsic、可见性与调度入口受工具链约束，源码可调用也不等于发布版、跨包或跨平台可用。依据：[平台 §2–3](docs/oros/platform.md)。若官方新增公共入口，须先验证目标 SDK 和平台，再评估是否替换接入点。

## D-002：共享类型固定归属，可选依赖显式进入

**采用。** `ByteView` 归 `oros.bytes`，取消源和令牌归 `oros.concurrent`，`MonotonicInstant` 归 `oros.time`，`Operation` 与精确 I/O 错误归 `oros.io`，不保留第二套归属或旧包别名。流状态不下沉到 bytes／text，测试、宏和 native provider 不反向污染核心。保留当前设计的 `url → encoding → io`、`config → serialization → io` 依赖成本，不为纯值路径临时发明新包。依据：[全库设计](docs/oros/design.md)、[包边界 §2.1–2.2](docs/oros/packages.md)。只有实际依赖闭包成本及可行迁移方案足以支持调整时才重开分包选择。

## D-003：两个等待前端，共用一个语义核心

**采用。** Async 热启动并返回稳定 `Operation`，Direct 协作等待共同结果；Direct 不必构造公开 Operation。观察者的取消不改共享结果，作用域退出等待它拥有的操作真实退役。同方向竞争立即 `Busy(0)`，支持的双工可并行；同步能力契约独立，不靠隐式线程池包装冒充 Async／Direct。代价是等待状态必须保活，且受管上下文必须在执行前验证。依据：[异步设计](docs/oros-io/async/design.md)、[异步取舍 §8](docs/oros-io/async/rationale.md#8-汇总的设计决策与代价)。

## D-004：从后端取得精确失败量，不在包装层推算

**采用。** 单次传输允许短结果；整段工具负责聚合，保留未接受后缀。未知的失败前缀不能填 0、请求长度或用共享游标差值估算，不用泛型 std 写包装宣称精确 Writer。代价是后端必须保留逐次实际量，晚完成也需纳入原请求结算。依据：[同步取舍 §9](docs/oros-io/rationale.md#9-采纳清单与代价)、[平台 §4](docs/oros/platform.md#4-精确-io-的适配判定)。若标准 API 增加精确入口，按具体实现与失败路径重新评定，契约不随之放宽。

## D-005：宿主掌管接纳，交接后只等真实退役

**采用。** 宿主独占槽和额度账本；交接前的失败由预留存储发布，交接后由原请求结算。停止与许可在同一权威点仲裁。完成、数据借用归还、ack 和控制引用归还分属不同事件。委托请求的计费直到权威退役，不随取消或 ack 提前释放。这样保留晚到的真实进度，避免重复结算、悬空引用和超额接纳；不可中断 I/O 会延迟收尾。依据：[Provider 接入](docs/oros/provider.md)、[Native I/O §12.3–12.4](docs/oros/native-io.md#123-必须成立的不变量)。

## D-006：通知桥只唤醒，原生资格按资源独立证明

**采用。** Native Engine 只替换 OS 等待；有界队列承载命令与完成，loopback byte 不计作一条完成。跨等待数据用有所有权的 native 存储，不依赖长期托管 pin；控制预算独立，退出需最终 join 确认。先验证公共接口、队列和叶子文件；libuv 参考路线与 POSIX 文件原型不是同一后端资格。依据：[Native I/O 协议](docs/oros/native-io.md)。替换通知机制或 provider 时，重新证明唤醒、精确量、回调寿命、资源退役和目标平台；不继承旧资格。

## D-007：关闭的停止条件只约束排空，释放必须完成

**采用。** 包装器默认借用下层；关闭不靠强关借用对象逃避等待。取消／截止可以禁止排空，不能跳过安全释放。释放错误按规定保留；程序错误不伪装为 I/O 错误。已 Closed 的新 close／abort 是空操作，旧操作结果仍稳定。取舍是关闭并不保证在截止时返回，但不会留下所有权不明的半开资源。依据：[异步接口 §8](docs/oros-io/async/interfaces.md#8-flush半关闭与资源终结)。

## D-008：契约覆盖和交付资格分开记账

**采用。** 使用 [ACCEPTANCE.md](ACCEPTANCE.md) 的义务—实现—断言—证据链。场景全绿只说明已执行断言成立；矩阵摘要不能给未验证义务授予资格。未覆盖项不计通过，发布范围不能大于实证范围。依据：原生最小验证要求 I1–I7 可独立观察，验证门槛单向推进；参见 [Native I/O §12](docs/oros/native-io.md#12-最小验证方案) 与 [当前证据边界](PROGRESS.md)。

## D-009：时钟域身份用引用令牌，取消挂在唤醒凭据上

**采用。** `oros.time` 的 `ClockDomain` 是同域比较的唯一依据，以引用身份而非数值或名称判定；`ClockDomain()` 允许外部时钟实现建立自己的域，`ClockDomain.system()` 是全部 `SystemClock` 共用的进程级令牌。`MonotonicInstant` 只含域令牌与标准 `MonoTime`，跨域比较、相减、时钟调度与 `IOOptions` 的 deadline 都在状态变更前拒绝为参数错误。唤醒取消由 `WakeToken.cancelWake()` 表达，不设 `Clock.cancelWake(token)`，因为取消只对被调度的那一次唤醒有意义，且实现可把等待与注销状态放在令牌内部。依据：[Foundation §5](docs/oros/foundations.md#5-monotonicinstant)、[Provider §3.6](docs/oros/provider.md#36-宿主计时)、[D-002](#d-002共享类型固定归属可选依赖显式进入)。取消异常结果、退役等待仍由 I/O 契约决定，不由本决策改写。

**代价。** `ClockDomain` 每个域一次分配；包装 `MonoTime` 是可信互操作，不证明原始时刻的来源。删除 `oros_io.ClockPort` 等旧类型属于有意的不兼容迁移，不保留别名。

## D-010：路径保留原拼写，规范化必须显式

**采用。** `oros.path.Path` 保存构造时的原字符串，不隐式折叠 `/`、不删除尾部 `/`、不消解 `.` 与 `..`。`normalize()` 才返回词法规范形式。理由是删除尾部 `/` 会改变目录要求，消解 `component/..` 在符号链接或尚不存在的组件上并不等价；词法规范化也不构成文件系统等价承诺。`join` 只组合：绝对右操作数替换基准，不校验或拒绝绝对/相对混合。`parent` 与 `fileName` 只截断语法，不解析。等值按原拼写精确比较并哈希，不做隐式规范化。剖面固定为 Linux/POSIX：`/` 是唯一分隔符，`\`、`:`、`~` 是普通文件名字节；不含盘符、UNC、URI 或主目录展开。含 U+0000 的输入在构造时拒绝，因为下游 C 字符串边界会截断。依据：[包边界 §1](docs/oros/packages.md#1-生产包职责与阶段)、[P1-01](IMPLEMENTATION_PLAN.md)；实现与矩阵见 `core/src/path/path.cj` 与 `examples/path`。

**代价与边界。** String 接口无法表达非 UTF-8 文件名；需要按字节处理时另设显式入口，不做有损替换。规范化后的相等不表示文件系统同一对象。Windows 原生语义不在本剖面内。

## D-011：采用 Wirestack 实现，由 Oros 交付网络包组

**采用。** 按能力迁移 Wirestack 的实现和回归测试：`oros.net` 拥有地址、DNS 与 socket 能力；`oros.http` 拥有 HTTP 协议、请求／响应与流式 body；通用 URL 仍归 `oros.url`；`oros.tls` 按 P4 显式选配。Oros 拥有迁移后的公开契约和交付证据，不引入 `oros.wirestack` 门面、`wirestack.*` 发布别名或对 Wirestack 模块的生产依赖。

**理由。** 直接搬入整模块会保留重复的公共类型，并把现有 HTTP 到 TLS 和默认 transport 的耦合一并带入。只给独立 Wirestack 换 transport 能保留上游 API，却不能交付 Oros 自己的网络契约。按协议实现、端点装配和选配 provider 拆迁，可以复用协议行为，不继承原模块的依赖闭包。

**约束与代价。** 共享字节、取消和时钟沿用 D-002／D-009；不为迁移新增公共可写视图或把追踪字段塞进 `IOOptions`。TCP 数据路径经公共 `oros.io` 接入，满足 D-003–D-007；现有 `StdNetTransport` 不作为精确 stream 后端或隐式回退。HTTP 核心不得强制链接 TLS。迁移后的调用方须改用 Oros API，逐能力重新取得目标 SDK、平台和制品证据；Wirestack 历史通过不转移资格。工作包和门槛见[迁移清单](docs/oros/wirestack-migration.md)。

## D-012：组合 I/O 继承资源时钟与停止上下文

**采用。** 所有 Async／Direct 能力通过 `ClockedIO.clock` 暴露其宿主 `oros.time.Clock`；组合包装器沿输入继承时钟。库内部派生 `IOOptions` 时附带父 `StopContext`，每层在子操作热启动前建立独立子上下文并单向传递停止状态；局部 `requestCancel` 只停止本层及其后代。公开 `IOOptions` 构造参数仍只有 token 与 deadline，不增加操作参数、任务框架或私有调度器。复合 deadline 操作在首次状态变化前核验所有资源的 `ClockDomain`。

**理由。** 异步接口 §5.1 要求缓存访问前检查取消与 deadline；deadline 只有时刻，通用 `AsyncReader` 原先无法取得所属时钟。§2.5 又要求父停止在子热启动前继承，且不能靠子句柄返回后再补发取消。资源时钟与内部 `StopContext` 同时闭合这两个缺口；时钟仍使用 D-009 选定的标准 `Clock`，不恢复旧 `ClockPort` 类型。

**代价与边界。** 实现 `Async`／`Direct` 能力的外部类型须实现新增的只读时钟能力；同步接口不变。内部停止上下文不是用户追踪字段，不由调用者构造或替换，也不改变其 token／deadline。组合操作仍逐项登记作用域归属，不能用父登记代替子请求退役。

不可能挂起的内存 I/O 用 `TaskScope.isCancellationRequested` 在取得槽后检查调用者的停止状态，不登记会在返回前立即注销的回调。可能挂起的请求仍走通知和退役登记。

## D-013：终结结果不抢先于绑定退役

**采用。** `Close` 的 `publish(retired: true)` 封存端点释放结果；宿主终结任务等分发返回及 adapter `shutdown()` 确认后，同锁归还绑定槽并提交公开终结结果。终结后立即重绑不应因上一绑定仍在收尾而得到 `Busy(0)`。普通委托请求仍只在 `authorityRetired` 归还业务额度。

**理由与边界。** 原 native `Close` 已退役与 adapter 最后一个控制引用已归还不是同一事件。后者失败时，已退役的关闭操作报告原程序错误（更早的原程序错误优先），作用域登记归还；未确认的 binding 仍占位，宿主停接纳且不报告已停止。这不把控制清理错误当作一次新的 I/O 释放或取消。

## D-014：Oros 自有代码采用 Apache-2.0

**已批准。** Oros 自有代码采用 [Apache License 2.0](LICENSE)。源码与二进制分发都须附许可全文。此决定不改变引入材料的原许可，也不自动批准整个上游树、预编译制品、证书或测试语料的复制。

**迁移约束。** 按 D-011 从固定树逐文件引入，记录上游提交、源／目标路径、修改标记及实际再分发材料。保留适用版权和第三方声明；其他许可证按独立文件和实际装配边界处理。证据入口见 [Wirestack 准入](docs/oros/wirestack-intake.md#导入前还要关闭什么)。

## D-015：进程引擎独占流宿主并合并管线 stderr

**采用。** P2-04 的 Linux 进程引擎独占流宿主及已启动 PID 的回收责任。每条手工或捕获管线在父侧占三个流方向：首段 stdin、末段 stdout、各段合并的 stderr。以有界会话数为每个方向保证一个普通请求的容量；关闭控制不与普通请求竞争。停机停止捕获并释放父侧端点，不等后代 EOF；停止一次观察不触发停机。

**理由与边界。** 私有宿主把同向单槽变成可计算的管线容量，不向公共 Provider 增加通用批量预留入口；三个端点足以并发供给及排空，保留按段退出结果，但不承诺 stderr 的阶段归属。此选择不授权进程信号、所有权转让或 native combined。接管、字节预算和退出屏障见 [P2-04 设计](IMPLEMENTATION_PLAN.md#p2-04linux-进程管线设计)；设计取舍不代替运行验收。
