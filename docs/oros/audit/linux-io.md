# Linux 文件／流／混合宿主与 `oros.fs` 正式交付审查

审查基线：`9e62e2ab5e67e83ae3db9335ee2a92402130d763`。以下行号为该基线；另给维护者专用补丁所用实时锚点。只读源码，未运行编译、测试、静态分析器或探针，未采信历史绿灯。确认项都是源码因果链，不声称在任何 SDK 实测。分工边界为 P0–P3：不评 P4，不扩展文件 M1–M36 至 TCP/pipe，资格注入仅是证据工具。

## 确认项

| ID | 级别 | 基线锚点与普通入口 | 影响、最小验收和修复方向 |
|---|---|---|---|
| LNX-01 | P1 | `linux/src/linux.cj:542–559` 将仅用于组合宿主的后端停机作为公有选项；`core/src/io/engine.cj:355–393,1374–1440` 此时仍允许宿主接纳。 | 请求的宿主寿命可能长于原生引擎。只暴露完整 `shutdown()`，原外观此后确定返回 `Closed(0)`；仅允许组合内部在宿主退役或未发布的初始化回滚后调用 `stopDriver()`。 |
| LNX-02 | P1 | `linux/src/linux.cj:532–536,551–559`、`linux/native/ol_native.c:2310–2352,2393–2401,2513–2521`：公开计数查询与原生存储释放没有共同的寿命保护。 | 释放后仍查询指标的合法消费者没有安全的终态。短 FFI 读取与最终释放共用 gate，join 后、释放前保存最终计数，等待不占用此 gate。验收：释放窗口无交错读取，零 retained、稳定 Joined、保留累计计数，并由单独的原生见证确认实际 free。 |
| LNX-03 | P2 | `core/src/io/engine.cj:261–267,387–393,1444–1452` 文件 `assemble` 先提交绑定，再构造 `FileViews` 的 Async/Direct；`linux/src/linux.cj:259–283` 只有完整返回后才把 `committed` 置真。普通 `openExisting(existing)` 在 facade 分配产生可捕获 Error 的边界。流路径 `engine.cj:371–384` 已把 facade 准备移在 attach/commit 前，是现有对照。 | 抛错时 native file 被上层回滚，但宿主已经保留 adapter 和终结任务；后续宿主退出仍可传递该失效指针。验收：在 facade 构造点注入同一可捕获 Error，零 attach／零 Close、槽可复用、shutdown 完成、原 Error 身份不变。修复：FileViews 和 StreamViews 同样提前创建；Main 已接管该修复，我未复验。 |
| LNX-04 | P2 | `linux/src/linux.cj:248–258` 将 C `ol_file_open` NULL 统一翻译成 `Other(0)` 丢弃 OS 码；`linux/native/ol_native.c:493–529` 失败在返回前由 `errno` 表达；`core/src/fs/fs.cj:95–113` 和 `linux/src/fs_backend.cj:38–53` 直接传递。`openWith(Some(LinuxFileBackend(e)), Path(existingRegularFile + "/child"), ReadWrite)` 必定遇 `ENOTDIR`；`docs/oros/fs.md:97–106` 明确要求 nativeStatus 原样。 | 无法判别不存在／路径中间不是目录／权限不足等普通失败；不占预算这一半仍成立。验收：`Other, transferred=0, nativeStatus=ENOTDIR` 且可重新正常绑定；C 错误通过 out 参数在同一调用捕获，包括开后定位和 pthread rc，不弄跨线程 `errno`；更新对应 C/Cangjie 声明和所有 6 处原生夹具调用。另 `openExisting(String)` 直接向 C-string 边界传路径，未采用 `oros.path.Path:17–22` 的显式 NUL 校验；建议在编码前拒绝，补丁保守地固定其公开行为（本轮未定位所用 Daily SDK 的 `mallocCString` 对嵌 NUL 的精确实现，故不把前缀打开另作已实测缺陷）。 |
| LNX-05 | P2（可捕获初始化失败路径） | `linux/src/linux.cj:205–206` 在已认证连接上启动 dispatcher，未做 `spawn`／闭包准备抛错的回滚；`combined.cj:74–79` 第一个 driver 的构造不在第二 driver 回滚作用域。普通 `LinuxEngine(...)`／`LinuxCombined(...)` 遇可捕获的 dispatcher 准备分配 Error。 | 未发布对象也会留下已认证管理 socket、后台 pthread 和控制块；不是第二 driver rollback 所覆盖。验收：在已认证后、启动托管 dispatcher 前注入原 Error；真实 stop/join/free 先完成，构造传播同一对象；真实引擎可再从该构造入口成功启动。修复：和 stream `startDispatcher` 对称，启动守卫在文件 driver 内；降级时先关闭桥、再 stop/join/free。原分配失败触发未在本机运行。 |
| LNX-06 | P2（流原因保真，确定性资格反例） | `linux/native/ol_stream.c:2284–2301` 停止胜出时将后来那个业务 I/O 错误子量固定为 0；真实读后注入 `:2387–2398` 明确以 `EIO,n>0` 调结算器。入口是 `LinuxStreamEngine.adopt` → 普通 TCP `async.reader.read`，已有 test-only 交付故障 seam 加 `CancellationSource` 固定停止先于结果。 | 顶层 Cancelled(2) 与 `abX` 正确，后到子 `Other/EIO` 却报 0，不满足 `provider-resource-kinds.md:142–146`。正向验收：同一 operation 重复 await 都见 `Cancelled(2) native=0`，唯一 child `EIO(2)`，`abX` 只交付一次；既有 EBADF 唤醒子因仍是 0，文件 wakeError 不改。Linux POSIX 单次调用通常不会同时给正数及 errno，不宣称常见生产故障；该真实读＋注入现象是实现中已经明确支持的记录形状。 |
| LNX-07 | P3（资格证据） | `linux/native/ol_native.c:267–275,1483–1498,1660–1664`：文件唤醒延期用单调 deadline 却喂给默认 CLOCK_REALTIME 的条件变量。`file_probe_surface.c:324–342` 只看递增且用 take 轮询原队列，不能证明经过延时或真的收到 hint。 | 有效 `pthread_cond_timedwait` 立即超时，M5/M6 的 `WakeDeferred=2` 不能证明模拟不可写的两个间隔，亦可能改变其并发窗口。验收：新建认证桥，无旧 hint；真实读取该请求的第一个 wake，确经历两个 20ms 窗且精确收取该代一次；生产桥保持非轮询。修复：在探针编译使用同钟的 cv，谓词循环挡虚假唤醒。两代同时积压仍应靠队列屏障单独举证，不凭 elapsed 推断。 |
| LNX-08 | P3（资格证据） | `consumer/src/scope_matrix.cj:116–158` 把第四 observer 启动前 latch + 50ms 固定 sleep 当作进入 `await`，早三者也没实际保证在 seal 前登记；主文件 `threeObservers` 和流 `stream_retirement.cj:164–190` 已有线程到 `Pending` 的对照。 | M11 日志可打印 `early=3 late=1` 而并未观测相对 seal 的真实登记数。验收：`BeforeDrain` 栅住后确认早三者 Pending，seal 等住后确认第四 Pending；四个公开结果只在 release 后相同。现有断言 `isCompleted` 保留。 |
| LNX-09 | P3（发布文档自相矛盾） | `docs/oros/fs.md:3` 说仓库无 `oros.fs` 源码／不得列为可用，与同页 `:179–183`、`SUPPORT.md:32–33` 与 `core/src/fs/fs.cj` 同时矛盾；`docs/oros/provider-resource-kinds.md:1` 声称 R1/R2 未实施／P2-03 未取资格，同页 `:257–286` 及 `SUPPORT.md:63` 却记录限定资格。另 `ol_native.h:463` 把失败进度写成全是 0，`ol_stream.h:351` 把 fd/-1 写成 bytes/0。 | 对照源码，任何盘点 `oros.fs` 入口／读取 README 支持范围的消费都遇到相反答案。最小修复：删过期页首状态，把具体范围统一引用 SUPPORT 与各页最终状态；修正 ABI 注释为精确失败量／descriptor 数值或 -1。无需为结论运行代码；不把历史资格表当本次签收。 |

## 跨包义务与边界

- 文件 `openWith` → `FileBackend.supportedModes`／Linux 只声明现有 `ReadWrite` → `LinuxEngine.openExisting`、原生 `O_RDWR|O_CLOEXEC` 与原生游标 → `ProviderEngine.bindFile` 后返回同一资源的两外观。mode 失败先于后台打开、None 明确缺后端；FS-open errno 和原 facade commit 缺口见 LNX-03/04；不扩展 mode。
- 文件数据 `FileViews` 指定 scope → 共享宿主计方向槽（文件只有一个普通槽）、额度和序号 → `LinuxBinding/LinusFile`（代码类名 `LinuxFile`）→ native worker 一把文件锁持有 fd/逻辑游标，At 不移动游标，Seek 含负值/上溢检查 → dispatcher key+指针唯一匹配，核读量和前缀 → `ack`→`publish` 封存→free 权威→`authorityRetired` 归还→公开观察。stop-before-claim 不发 syscall，数据已许可先转移后可返回精确停止量，原子 Seek 的后到停止不覆写。文件 wake 只记录自身 `wakeError`；不走流原因工厂。
- 流 `adopt/adoptStream` → `ProviderEngine.bindStream` 只收完整三 profile、预留终结前申请 fd，拒绝/回滚恢复调用方 flags → native fd 所有者、poll loop；同一代每次许可一次 syscall，EAGAIN/EINTR 重新领许可，非空 write 成功 0 是 WriteZero；已有 TCP 前缀优于后到 reset，不把通知 EOF 当业务 EOF → dispatch key+pointer、原因与 count 检查后才 copy/ack → seal、权威回收、结果。ShutdownWrite 共用写槽，pipe physical close 记录 fd，full close 使用预留请求并不再关闭同数字复用 fd；TCP 反向保持。未知可信量时不猜进度、不 ack/give credit（定向 watchdog 的目标是未终止而非产品运行成功）。
- 混合 `LinuxCombined` → 单个 `ProviderEngine` 同锁计 bytes、credit、binding → 独立文件 worker+notify 与 stream poll+manager 分别保有 native 状态 → 通知故障请求预启动共同 teardown、host 先收尽提交及在途 attach → file 真 join/free → stream 独立 quiescent/join outcome/ack/destroyable/release/destroy → combined stopped；单 lane 资源关闭不停止另一侧。`stream-mixed*` 有双向真实 file/TCP/OS pipe 核心断言，不拿各自结果拼混合通过。公共 file shutdown bypass 见 LNX-01。
- 原生交接：缓冲属于 native，`acquireArrayRawData` 仅用于有效 FFI out 参数及测试系统调用，业务数据 copy 在 managed 同步区，不把托管地址传入 native wait；C `int`/`int32_t` 与 `Int32`、各 `int64_t` 与 `Int64` 对应 x86_64。`size_t`/`ssize_t` 的强制范围基于本宣布 target，不推其他架构。stream poll 按最多 `min(两方向槽数, ordinary credits)` 分配，合并 duplex fd；分别检查 allocation 及 `INT_MAX-2`。poll set 重建线性，移除队列中的每完成一次扫描最坏平方（大限额时可见，但此次未测实际影响，不作为影响级 finding）；文件队列上限小且受 host 单槽/小额度约束。

## 逐文件覆盖账

下表 `整` 为本轮逐行阅读范围，含代码和各条断言；数值覆盖描述不是工具测量。相邻合同只按必要判据读取，不属于全部实现复审。

| 文件（整文件，除非明确说明） | 核查及有/无断言 |
|---|---|
| `linux/src/linux.cj`（1–666） | C 对应声明、受限 worker/字节、open rollback、request 预委托失败清理、stop 注销、唯一身份和 copy、native stop/metric；`main`/`native_matrix` 覆盖真实生命周期，LNX-01/02/04/05。 |
| `linux/src/combined.cj`（1–135） | 两 executor 单 host、预启动 teardown、失败逆序、双 shutdown 同 Future；`stream_mixed` 检查 host stopped 时 native 尚未销毁，LNX-01 是该内部入口误曝光。 |
| `linux/src/stream.cj`（1–774） | ownership commit/rollback，方向字节预算，close 预留链，身份/量/原因校验，原生退出确认，fault drain；真实 TCP/pipe 测试分组，LNX-06 的 C 子量未被这里校验发现（在允许范围内但值不真）。 |
| `linux/src/fs_backend.cj`（1–54） | 只 ReadWrite；直接调用也拒其他 mode；原 Path spelling 返回；`fs_matrix`／纯 examples。 |
| `linux/src/notification.cj`（1–23） | 公开 std TCP 回环地址、16 字节令牌、'A' ACK、失败 finally close；`ne12`/`bad-auth`/`notify_probe` 确认入口；没有同 SDK runtime 验证读到 ACK 前的最坏时间。 |
| `linux/src/probe.cj`（1–42） | production package-internal seam、`ProbePoint` 映射；`linux_probe_surface` 外部负例和 build 宏隔绝。 |
| `linux/src/exit_qualification.cj`（1–16） | 生产 Observe=false，空 hooks 不包含注入；与对应 overlay 逐个比对。 |
| `linux/src/cfg.toml`（1–2），`linux/cjpm.toml`（1–16） | 默认不选 process；纯 core 路径单向依赖，Linux 为静态包，清单 SDK 字段不作为资格证明。 |
| `linux/native/ol_native.c`（1–2583） | 启停、双 ctrl/data queue、安全通知、各 stop/claimed/decided 请求锁、EINTR 拿许可、POSIX exact copy、retain counter、file refs、tests ifdef；LNX-02/04/07；`ol_notify_authenticate` 的 C 回调只用于 C，无托管函数指针。 |
| `linux/native/ol_native.h`（1–524） | FFI opcode/status/size/return/nudge 与实现和消费对照；小部分规范注释有漂移，见 LNX-09 和未证部分。 |
| `linux/native/ol_stream.c`（1–3854） | 分段逐行：1–385 type/bridge; 386–1205 test barriers; 1206–1615 storage/refs; 1616–2015 post/wake; 2016–2405 ack/permit/read; 2406–2800 write/half-close/poll; 2801–3210 poll/reap/start/adopt; 3211–3600 destroy/fixtures; 3601–3854 raw fixture helpers。LNX-06；无证据扩展至 libuv。 |
| `linux/native/ol_stream.h`（1–360） | FFI signatures、errno 域、endpoint clear、C ABI stop/quiescent vs stages；`exit_probe` 实际 Ack 压住 join，但不是 production C surface 独立承诺。 |
| `core/src/fs/fs.cj`（1–113） | Path 保留，纯 mode 决策，None→Other 以及未声明模式拒绝早于 `FileBackend.open`，没有后台线程/native 依赖；原生错误分类缺在适配边界而非通用库。 |
| `consumer/src/fs_matrix.cj`（1–174） | FS-OPEN 模式/起点/长度/spelling；共享游标、竞争拒绝、量、幂等；原 fs-close 未独立数原生 release，原 fs-open 不检查 open errno；本补丁加强。 |
| `consumer/src/main.cj`（1–998） | 逐段覆盖文件公共入口、before/after stop、close、coalescing、反序、auth、实际运行分派；NET/process 仅读入口清单不继续追；`disconnect` 明确基线 post-free 访问。 |
| `consumer/src/native_matrix.cj`（1–1047） | M1/2/5/6/7/8/19/23/24/28/31/36 的状态和账本、队列/clone、原生操作和实际关闭窗口；M5/6 不可写见 LNX-07。 |
| `consumer/src/public_matrix.cj`（1–524） | M18 独立不合规适配/合格/真 Linux；M33 双 facade 终结先因优先/复观测；读了其中不属 Linux 的 M26 对照，结论归对应 owner。 |
| `consumer/src/scope_matrix.cj`（1–265） | 外来线程拒绝、scope migration 样本、M11 多 observer、M36 同任务重入、委托定位、时钟静默；登记证据缺 LNX-08。 |
| `consumer/src/p1.cj`（1–155） | EINTR 两轮实际尝试次数/无进度，p1-close 真实 close 后 EIO、重复释放计数，p1-authority 预委托原 Error/真实销毁、同额度重用。 |
| `consumer/src/p2.cj`（1–195） | 异步拒绝形状，同步参数/context 次序，scope/外来等待，范围与 errno 区分，文件 write zero 拒绝/原光标。 |
| `consumer/src/evidence_matrix.cj`（1–46）／`consumer/src/ne12.cj`（1–17） | M25 原请求保留、可关闭其他绑定且 shutdown 仍等；NE12 只有 C 真部分令牌和 join 后清理才能通过。 |
| `consumer/src/stream_e2e.cj`（1–1309） | 真 TCP/pipe & AF_UNIX 对应分层，不把 socketpair 当 TCP；前缀、EOF、取消、copy identity/replay、部分写/背压、半关闭、join、公开调度；测试文案一处与 ack前实际 copy 不符。 |
| `consumer/src/stream_protocol.cj`（1–319） | 未知量保留权威/退款受控，通知故障不当业务 EOF，written prefix 与 EBADF/ECONNRESET 后到原因，跨 endpoint 就绪独立；未测试带正数的 EIO 子因，见 LNX-06。 |
| `consumer/src/stream_mixed.cj`（1–582） | file/TCP、file/pipe 均真实装配；方向预算、双 swap、live/seal Busy 无 invoke、纯 credit/纯 bytes/宽松对照、binding 回滚和原旗标/未读数据、两侧退出窗、多 caller、双 fault、driver 隔离与 init rollback；第一 driver 启动失败未覆盖。 |
| `consumer/src/stream_matrix.cj`（1–915） | 纯托管真实 host 对 adapter 声明和调用次数、profile 投影、错误 context、empty、槽和跨绑定预算、终结注册失败；不以这些替身证明 Linux。 |
| `consumer/src/stream_allocation.cj`（1–106） | C ENOMEM 与托管 Error 原对象、ledger/destination、退役后复用；pipe 预留终结不消耗探针的普通下一次分配拒绝，重复不能关闭复用 fd。 |
| `consumer/src/stream_clock.cj`（1–96） | 两资源同样成功/ManualClock 时钟域拒绝、正进度超时和旧定时器不污染下一代。 |
| `consumer/src/stream_permits.cj`（1–155） | native 许可前 stop/no syscall、真实 EAGAIN 及可控 EINTR 后许可、已有成功 ACK 后取消不覆写。 |
| `consumer/src/stream_retirement.cj`（1–217） | 正常/异常 scope 丢操作仍等、seal 时 ledger 与 prefix 隔离、三早一晚 observer 加续读，复用主夹具等待谓词。 |
| `consumer/src/stream_successors.cj`（1–301） | TCP 短读/pipe 短写同 scope 续发，EAGAIN/EINTR 写顺序、满 pipe 停止且无对端活动、双 shutdown 等 close/ack、peer seed 及 EOF。 |
| `consumer/src/stream_terminal.cj`（1–222） | close 错误复观测恒等、cancel/deadline 优先与 EIO 子因、半关闭失败/全关闭竞争、发 SHUT_WR 次数及 fd reuse。 |
| `consumer/native/file_probe_surface.c`（1–446） | 实际文件请求 gate、partial/EIO、clone、alloc、command wake 和显式 join/free；原 wake 探针不从桥取真实 hint，LNX-07。 |
| `consumer/native/exit_probe.c`（1–257） | 已 posted/已 take 未 ack 抑制退出，QUIESCENT/JOINED/DESTROYABLE 各独立观察与确令；只验证助管接口方案。 |
| `consumer/native/stream_probe.c`（1–309） | AF_UNIX native no-prefetch（两代 read/poll key/count），EAGAIN/EOF、停止、half close 等；fixture 尚有 raw wrapper/fd 清理缺口，见下节。 |
| `consumer/native/tcp_probe.c`（1–319） | 真 TCP 双向、半关闭、RST 直接／带前缀／被写端已消费、linger refusal 不改变 flags；实际正 `EPIPE/ECONNRESET` 由严谨的后续分支区分。 |
| `consumer/native/pipe_probe.c`（1–350） | 真 PIPE_BUF 部分写/peer 字节；半关闭终结预留、fd reuse、失败回滚 flags 与 SIGPIPE 默认 disposition。 |
| `consumer/native/notify_probe.c`（1–568） | 真 command/socket saturation 与 TCP 完成桥、错误 token、认证/销毁关门窗口、两记录合并/再次 arm、真实 EPIPE ＋ EBADF cause；没有文件的同步证据替代效力。 |
| `consumer/native/ne12_probe.c`（1–210）／`matrix_probe.c`（1–99）／`p1_probe.c`（1–109）／`scope_probe.c`（1–36） | NE12 实际部分握手、candidate/listener 退役；M23 reservation refusal／M25 withheld 真实记录；只包裹目标 C syscall；pthreads 外来调用 scope 拒绝。 |
| `consumer/qualification/linux_exit.cj`（1–309）／`probe_qualification.cj`（1–458）／`m23_completion_storage.cj`（1–75） | overlays 取生产 adapter/host 的真实状态；启动/回滚/退出窗口；Trace、gate/命令只隔离构建可达；注意 module-global 证据变量是分场景设计非通用多引擎采样。 |
| `consumer/negative/linux_probe_surface.cj`（1–38）／`stream_surface.cj`（1–20） | 阴性针对真实公开构造参数/资格方法、两 facade 逐成员没有 file-only 能力，未单验 owner:false bypass，LNX-01。 |
| `examples/fs/src/main.cj`（1–107）／`examples/linux_file/src/main.cj`（1–85） | 纯模拟只验 mode 和 absent，实际静态消费真文件与 OS pipe 同时已绑定；不把该短例代替完整账本。 |

范围外关联阅读：`core/src/path/path.cj` 全部（Path 的 FFI 前置）；`core/src/io/engine.cj:250–435,990–1218,1320–1455` 与 `contracts.cj:1–117`（宿主链）；`consumer/src/async_composition.cj:1–300`（真实文件只有 :99–146；301–377 纯内存层不在本文），`scripts/validate.sh:97–203,258–331`、`scripts/validate_packaging.sh:307–336`、`linux/build_native.sh`（只核本入口）。`host_matrix.cj` 与纯 core/provider、网络、process 测试由对应 review owner；未逐行追这些跨包文件其余范围，也未对全部 docs/matrix/release 脚本重做发布审计。本任务点名的生产文件无未读范围。

## 其他未决与不升级项

- C `ol_file_open` 在托管 FFI 同步调用 `open`/`lseek`，而 `native-io.md:47,206–214`、`ol_native.h:11–13` 广义写「FFI 不等待 I/O」。真实普通文件在慢挂载可能阻塞，尤其同时启动多个开文件；本轮未确定资格只涵盖本地常规盘，或同步构造/打开本来就是文档允许的例外，也未取调度影响证据。不把加 O_NONBLOCK 当正则文件 open 保证。若规则包含打开，需由 bounded 原生 worker 执行 acquisition，再托管等待握手结果；若刻意保留同步打开，应明确边界。
- 文件独立通知断连时只启动 `host.shutdown`（`linux.cj:520–524`），native stop/join 要公开 `shutdown`；混合明确会自动销毁，stream 独立也会。`native-io.md:224–225` 说故障 drain 持续到 stop barrier，但文件 NE06 当前证据由显式 `shutdown` 触发最终原生退役。需澄清 standalone file 的故障自动退出是否对外承诺，再决定是否把 `LinuxTeardown` 移至独立 file；本轮不把“没调用显式 shutdown”当正常资源泄漏判定。
- 文件 native `joined` 放 engine 结构内，序列依旧先真实 join 再 free；文档 §9 的独立 native 终止控制/显式终止原因在流已实现，在 file 原型未同形。无独立 file 公开真实成功/失败证据，不能将 stream 的退出确认清单反向外推。
- `stream_probe.c:236–248,300–309` 第一个原始 endpoint 在 `stream` 被重赋值前未 detach/关闭，最后一个已 native close 却也没 `ol_stream_release`；进程退出掩盖 raw fixture 自身状态泄漏。`notify_probe.c` 的 raw 关闭亦有成功路径重复 `close(sv[1])`。这些不是 managed provider 普通 API 的泄漏证据，CSJ host 的真实指针已独立追过；建议先修 raw fixture ownership，再把 close/release 的断言作为相应证明。
- 未把声明错误的 fd 类型、裸 C 调用绕过 host 或硬件/内核故障当受支持的普通 API；仅文件/stream 两侧共享作用域、终结和正常配置得到源码支持。没有运行时故障复现或利用。

## 交接补丁

- 分区记录 `LinuxIO-patch`：文件 public lifetime、最终 metrics、原生 open errno、显式 NUL 与 FS 回归；据 Main 编辑后锚点已变，不重复应用。
- 分区记录 `LinuxIO-file-startup-patch`：文件 dispatcher 初始化失败回滚，`stream-mixed-init` 增补 first driver；现工作树锚点附在补丁。
- 分区记录 `LinuxIO-stream-cause-patch`：精确 later-child count 与 `stream-cause-reset` 中独立真实 TCP/受控 EIO(2) 回归。
- 分区记录 `LinuxIO-qualification-patch`：文件 `cv_notify` 时钟统一、真实 bridge 第一个 hint 间隔断言，和 M11 三早一晚真实等待。未修改 matrix、进度或共享仓库。
