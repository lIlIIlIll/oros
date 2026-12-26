# Wirestack → Oros：接口与链接设计

`WS-02`（`P3-01`）：为 [D-011](../../DECISIONS.md#d-011采用-wirestack-实现由-oros-交付网络包组) 选择装配接口和制品边界。Wirestack 源路径以[盘点固定的树](wirestack-intake.md#来源锚点)为准；本页的接口名是实现候选，不是冻结的签名。源码准入、`P2-03` 和实施后的验收仍按[迁移清单](wirestack-migration.md)执行。

## 1. 包名、装配与制品

| 制品／源码位置 | 归属与依赖 | 显式选配 |
| --- | --- | --- |
| `src/core/` → 模块 `oros` | `oros.net`、`oros.http` 放在 `src/core/src/net/`、`src/core/src/http/`；复用 `oros.url`、`oros.io`、`oros.time`、`oros.concurrent`。同模块不等于共享 `internal`。 | 只含托管契约与协议实现。包导入不启动线程、不取系统信任、不查找原生库。不在根包重导出类型。 |
| Linux 网络后端 → 现有独立模块 `oros_linux` | 依赖公开 `oros.net` 装配接口及 `oros.io`；在 Linux 侧拥有 DNS 系统接入、地址转码、socket 建立和流装配。复用现有 stream engine，不新增一套 TCP 数据轮询。 | 应用显式构造后端；将 `ffi.c`／原生构建输入留在后端及其显式链接配置。`oros.net` 和 HTTP 均不反向依赖后端。 |
| `oros.tls` 与独立 TLS provider 制品 | `src/core/src/tls` 持有 provider 无关的身份、上下文及记录泵。`oros.http.secure.HttpsAssembly` 装配 HTTP/1.1；`Http2TlsConnector` 独立要求 ALPN `h2`，不作为 HTTP/1.1 路由注入。两者复用认证通道，只消费公开接口，父包 `oros.http` 不依赖它们。`src/providers/tls/` 模块 `oros_awslc` 持有执行适配、FFI 和 AWS-LC 构建入口。 | 导入纯协议或安全装配都不选择 native provider。应用显式提供 provider、信任策略及连接能力；`src/core/cjpm.toml` 不声明原生 TLS 归档。详见[原生制品实测边界](wirestack-tls-native.md)。 |

Linux 先采用常规静态库；模块级 `[profile.build.combined]` 是单独验收的二进制模式。`oros = "dynamic"` 把未被根包导入的子包也合到 `liboros.so`；缺少 `import` 不是隔离。`oros.tls` 的纯契约可随 combined 合入；TLS 执行和 provider 必须留在独立制品，不以符号裁剪代替模块分离。生产源码不依赖 `oros.testing`；若发布不含测试设施的 combined 包，须从打包输入剔除测试包并用 `.cjo`／符号复核，不能仅靠消费方不 import。两个构建模式均不承诺将 `oros.net` 或 `oros.http` 作为独立点号根模块发行。

HTTP 解析器、帧和连接状态默认与所属包同包组织。不跨兄弟包读字段；确有单向内部子包时，用 `internal package`，由直接父包消费。跨模块 provider 只使用窄公开装配接口，不通过 `protected` 扩大同模块耦合，不为探针开放生产构造器。

## 2. 网络获取与 TCP 流归属

| 接口候选 | 消费约定 |
| --- | --- |
| `oros.net` 地址／端点／解析 | 区分数值地址和主机名；带数值端点的单次拨号不触发 DNS。解析策略和连接尝试策略组合在 `net`，系统解析器由调用方选择。对应用和协议层不泄漏 `std.net` socket 或 fd。 |
| `TcpDialer`／`TcpListener`（Direct 获取；显式注入） | `connect`／`accept` 接收 `IOOptions`，返回含本端／对端和 `StreamViews` 的已装配连接。监听器由创建者拥有；关闭停止并唤醒在途接收，等待其退役，不关闭已交付的连接。获取操作还没有数据绑定，单独有界、经活跃 `TaskScope` 受管；不拿读写槽作为 connect／accept 额度。 |
| `StreamViews`（既有 `oros.io`） | TCP 双工使用 `CapabilitySet.StreamDuplexOperations`，复用同一绑定和每方向一槽；不自建网络 `Operation`、缓冲队列或调度器。HTTP 初始实现只走 `.direct`；Async 消费仍可用既有 `.async`，不会得到另一套状态。`shutdownWrite` 保留读侧；TCP 不承诺 Wirestack 的读侧 shutdown。 |
| UDP socket | 一次收发一条报文，保留来源端点及空报文／截断的独立语义；独立验收取消和关闭。无 `bindStream`、EOF 或 `writeAll` 跨报文聚合。不用 TCP 的证据替 UDP 或 Unix socket。 |

**取得与移交。** 生产后端创建独占非阻塞 fd，首次 `connect`／`accept` 之前校验上下文、时钟域并登记停止和退役。选定的连接只有在宿主装配提交、外观可交付后才能交给应用；装配方负责失败回滚和未选地址的连接。取消不能抢走已提交的成功；取消先胜时，必须回收晚到 fd，并等待原获取请求退役。复用公开 `TaskScope.registerRetirement`／`retired`；不把停止通知、`Future.cancel` 或关闭监听请求当作原获取的退出证据。

**TCP 拨号失败。** Linux 对已裁定的直接 `connect` 错误或成功读取的 `SO_ERROR` 给出窄分类（连接拒绝、主机／网络不可达、复位、断管及内核超时）。`NetworkIOException` 也是 `IOException`，保留原 I/O 类别、进度和 native status；`phase`／`code` 只描述本次决定，不授权重试。取消、截止或关闭获胜时，迟到的 errno 仍是诊断数据，不变成连接失败分类。设置 socket、查询地址、读取 `SO_ERROR` 本身失败及未识别的 errno 不进入此分类。顺序拨号至多为最终错误加聚合封装；竞速在逐候选记录中保留原失败，不把任意一个候选的原因升格为整场结论。

**`WS-03` 的装配前置。** `LinuxStreamEngine.adopt` 在 `attach` 内才创建 native 包装；`ProviderEngine.bindStream` 在提交前构造两种外观并预留结算。接管返回前的失败由调用方保留 fd；native 回滚只释放包装并恢复描述符状态，已提交端只由 provider 关闭。`E-P2-059` 含真实 fd 复用与 attach 回滚，`E-P2-060` 定向验证外观准备失败时，原 binding 不 attach、额度归还、同一 binding 可重试。网络端还须用新连接验证取得、晚停止和移交的顺序。

**TCP 存续期选项（W2 设计）。** `TcpConnection` 从现有视图计算可选的 TCP 选项能力；未显式装配的通用双工不提供它。`oros.net` 拥有应用选项、单位和输入校验；`oros.io` 只承载封闭的 provider 选项协议，不反向依赖 `net`。连接上的一批配置使用一个短生命周期接纳、原停止源和时钟，先快照和校验全部输入，随后每个 syscall 与停止竞争。侦听器查询在获取端点上另行 pin，与 accept 双向互斥；IPv4 查询 `Ipv6Only` 在系统调用前拒绝。原绑定的控制能力没有单独终结入口，也不能绕过数据、半关闭及终结仲裁。

**TCP 读半关闭（D-048）。** `TcpConnection.readShutdown` 与 `tcpReadShutdown(views)` 借用同一宿主读槽，未装配时为 `None`。与旧 `TcpStream` 不同：不唤醒在途读，已结束的底层空读也报 `Closed(0)`，不生成旧错误坐标，双向结束后仍由资源所有者显式关闭。[使用限制](api.md)与[执行事实](provider.md)分别约束调用方和 provider。

### Unix 获取与数据报（W2 设计，不是支持声明）

`oros.net.UnixEndpoint` 保持 pathname、abstract、unnamed 可区分；Linux native 记录只携带带标签、精确长度的地址字节，不导出 `sockaddr`。abstract 保留内含和尾随 NUL；unnamed 是可观察结果，不是拨号或监听目标。pathname 不做词法规范化，关闭不 unlink；即使 bind 已生效但停止先于交付，节点也归路径所有者处置。

复用 `LinuxNetworkEngine` 的接纳、停止和记录账本。先接受调用作用域并登记继承停止，再 pin 和提交。pathname 的 VFS 操作不能阻塞现有 reactor 或受管回调；在原账本内使用按需、单槽的有界 native worker，不新增命令或数据宿主。停止后完成同一记录并回收晚到 fd；未得到原生操作和 worker 实际退出证据不得提前释放借用或报告结束。abstract 和 accept 不走 pathname worker；流交付仍使用 `LinuxStreamEngine.adopt` 和既有 Direct／Async 外观。

不能复用 TCP 的 `SO_ERROR=0` 成功判据处理 Unix backlog。独立 Linux 对端复现：`connect` 返回 `EAGAIN` 后 fd 可写、`SO_ERROR` 为 0，但 `getpeername` 返回 `ENOTCONN`；释放监听槽后才由该 fd 的下一次 `connect` 成功。Unix 重试须有独立权限门和有界等待，不能忙等或把可写当成连接成功。定向验收应区分真实 syscall 前的停止、内核已返回但移交未决的停止，以及移交后 listener 关闭；独立对端核对端点精确字节、真实半关闭、节点未被误删。Unix 数据报在另一个工作单元复用既有数据报仲裁，独立核对空报文、截断、来源和停止退役，不借流的成功判据。

Unix 数据报首批交付保留显式 `sendTo`、owned receive 与准确的原报文长度、已复制前缀及原始源端点；`connect` 安装真实内核过滤。Linux 原生支持的空发送、无名源以及任意长度范围内的抽象名必须分别验证，不继承历史 SDK 的受限结果。若启用连接后默认 `send`，须验证同名节点被替换时仍投递原内核 peer，禁止用 `sendTo(缓存名称)` 冒充。TCP 的半关闭、UDP/IP 的组播、广播及不在既有范围内的 Unix 附加数据不进入该 API。

收发各一个槽；peer 控制独占两个方向，关闭不借用数据额度。pathname `bind`、`connect` 和显式 `sendTo` 可借共享单槽 worker；同一请求持有 payload、描述符与作用域信用直到实际返回并结算。已入队但未认领的停止不消耗报文；发送实际进展不拆、不重发，接收只交付确认的前缀。预算、同槽竞争、关闭和内核错误分别报告。单次数据停止不等于整个 socket 的 `close`；映射 Wirestack 会 abort 整个 socket 的旧用例时，单独记录此差异，不计等价通过。

## 3. HTTP 边界、TLS 选配及关闭

**客户端。** `oros.http` 复用 `oros.url` 解析 URL；HTTP 负责 scheme、authority、默认端口、请求目标及重定向。连接装配接收已验证的 origin 与原预算，返回 `HttpDuplex`（`DirectReader`、`DirectWriter`、`DirectResource`）。明文装配注入 `TcpDialer`，经 `HttpDuplex.of(stream)` 选用 `DirectStream` 的两个方向，并把同一 `DirectStream` 作为 `DirectResource` 持有。`https` 没有安全装配时在 DNS／拨号前拒绝；每次重定向重新选择路由。

**服务端。** HTTP/1.1 连接处理接收已接受、已转交的双工能力；监听、TLS 握手与协议选择留在外层装配。调用方在作用域内运行连接处理；连接由处理者或其连接池拥有，监听器独立关闭。HTTP 不要求读侧 shutdown 或 TLS 的 `close_notify`；TLS 的关闭政策由 TLS 层兑现。HTTPS 装配须在交给相同 HTTP 核心前完成证书／主机名检查；未启用 HTTP/2 时只协商受支持的协议，不将不认识的 ALPN 当 HTTP/1.1 使用。

`oros.http.secure.acceptHttp2Tls` 自调用入口起拥有已经接受的 `HttpDuplex`；配置或握手拒绝也须释放它。仅接受 ALPN 列表 `["h2"]`，握手完成且协商到 h2 后才交付未启动的 `Http2Connection`。是否强制客户端证书取决于显式 `TlsServerContext`；通过 PKIX 验证不是应用层授权。独立对端的[实测范围](../../evidence/wirestack/wirestack-d011-mutual-tls/https.txt)包括两种 TLS 版本和错根、缺证、协议错配。

`Http2Connection.start` 的选项约束前言写入与接管前检查，不给该连接持有的两个作用域任务设置寿命。前言失败的 `IOException.transferred` 是已验证的前言／SETTINGS 线上前缀，不是正文、密文或 TCP 送达证明。`shutdown` 封闭接纳并提交 GOAWAY，不结束既有流；队列拒绝后只显式重试同一边界。`finish` 先排空 writer，再取得实际传输退役证据并汇合启动、reader 和 writer；排空观察可取消或超时，不能以未汇合冒充完成。需要强制终结时走 `abort`；拒绝会原样报告，连接尚不可视为已退役。

收到对端 GOAWAY 时，`Http2Stream.goAwayEvidence` 保留该流观察到的实际 last-stream ID 和错误码。只有发起方的流号越界且未收到任何响应头时才报告 `definitelyNotProcessed`；单独收到 RST、甚至 `REFUSED_STREAM`，都不产生这份证据。证据不授权重放。

**流式 body、所有权与进度。** 请求 body 以可读能力和长度／重放政策描述，明确一次性或可重开；多次尝试不偷用已经移交的一次性 body。响应 body 是连接池借用的释放点：读至消息末尾并验证 framing 后才可回池；提前关闭、截断、读错或无法在原预算下安全排空时终结自有连接，不误回池。借用的下层遵循 `leaveOpen=true`：只停止并收拢自己提交的请求，不关闭它以催醒；已显式转交的连接由新所有者在终态下释放一次。清理不吞原 `Exception`／`Error`。

**服务端 SSE。** `oros.http.sse.SseWriter` 复用一对显式时钟的托管管道。`write`／`comment` 在编码前占用同一个生产者槽；flush 确认的是 SSE 正文读者消费，不是 peer 收到、TCP 写入或 TLS 密文进度。`complete` 结束发布但保留未读正文，排空后才是 EOF；`close` 丢弃并等待两端及在途调用退役，后续读报告 `Closed`。操作选项只能缩紧实例的寿命及截止时刻；一次零进度读取的调用方停止保留队列，读到生效的实例寿命停止则释放正文。一次事件若已发布前缀，不论后来哪一层停止，必须中止这次正文，不能让下一事件接续残缺帧。

`sendHttp1Response` 原子认领此 writer 的读取权，不接管 HTTP 连接，也不改变普通 `Http1MessageBody` 的借用契约。只有 HTTP 正文描述符能打开该独占读者，同一线程的回调也不能借用。认领后成功、HEAD、不合法响应头和发送失败均退役 writer；竞争认领失败方不得关闭胜方。响应固定为 `200`、`Content-Type: text/event-stream`，不能用不同大小写注入同名字段。HEAD 保留 chunked 描述但不发送块；HTTP 预检拒绝保留同一请求的应答权。`close` 若先于发送授权则不开始 HTTP 应答；授权后它只退役正文，不等、不终结已经授权的 TCP 写入，连接终结仍由原 HTTP 调用决定。失败以原 HTTP／I/O 原因为主，独立清理故障可从后续 `close` 观察。

**错误和预算。** TCP FIN、RST、空请求分别处理；暂不可读不会发布 EOF。保留 `IOException.transferred`、`nativeStatus` 和原原因，只在对应层对计数负责。HTTP body 计数不含 framing；TLS 明文计数不含密文或握手字节。TLS 适配若无法证明精确明文前缀、停止及真实退役，就不能提供此 `DirectWriter`／`DirectReader` 接口，也不能假造计数或把 TLS 包装成第二个 TCP 宿主。绝对截止时刻、取消令牌与宿主 scope 不被重试、重定向、解析和握手重置；额外阶段限额只能收紧同一 `ClockDomain` 的预算。trace／event 属于网络和协议层，不进 `IOOptions`。

### HTTP/1.1 连接池账本（W4）

池在 `HttpClient` 内拥有已装配的连接，不接管 provider 的 TCP 数据槽。键采用不可变路由内已校验的 scheme、ASCII 不区分大小写的 host 和有效 port；请求路径不入键。代理与身份轮换只有在实际接线后才引入分区，不合并不同 authority。连接额度涵盖下表各状态，既不是可用的 idle 数，也不替代 DNS／竞速内部的真实 fd 额度。

| 状态 | 所有权与转移点 |
| --- | --- |
| 预留／装配 | 同一门内按总量、键额度和排队资格提交预留，记录装配者。未返回连接时也占额度；关门后迟到连接不得发布，由原装配者退役。只在真实装配失败处记录 Assembly 阶段。 |
| 活跃／持有正文 | 按条目与租约代次转交给唯一交换；响应在构造时绑定该租约。正文借用归还、分帧结论以及必要的下层终结完成后，才可回池或退额度。旧代次不得改变新租约。 |
| 空闲 | 只保留已确认可复用的连接。调用方预检失败且未发字节时保留健康连接。配置硬上限下跨键回收须先实际结束旧连接，再重新仲裁预留。默认保留一个空闲条目，并单列一份有界候选额度：跨键拨号失败不损坏旧条目，候选发布前也不能漏记旧条目。 |
| 退役／隔离 | 拒绝复用，直到 owned `DirectResource` 确认实际结束。对受管流，正常终结由宿主在 adapter 退役后确认；有原生故障但确定归还时，可另外报告端点证据。逻辑关闭、重复终结的正常返回和失败通知都不能代替退役；没有确认时保留隔离账目与原错误。 |

池关闭先拒绝新预留，再在门外发停止、收拢在途装配和正文、终结连接。装配或清理回调重入不能等待自己的租约，也不能报告已退役；超时的观察者不撤销关门，退出中的原所有者仍负责交还。启用排队时，资格、占位、出队和 owner 轮转同门办理；取消／超时只移除自己的等待项。复用同一 `Clock`、`IOOptions` 和通知退役，不把请求放进 provider 队列。

`Http1PoolPolicy` 显式启用硬限额：默认总量 128、单源 16、空闲 32、等待 256；空闲超过 90 秒，或自装配完成达到 600 秒，不再复用。空闲和等待额度可为零。实际等待按源保序，成功授予后轮转到其他可运行的源；启动装配前仍要在池门取得授权。`retire()` 立即禁止授予新启动权、移除排队资格并处置空闲连接；已获启动权的装配和已授权的交换可完成，但不能回到空闲池。`close()` 则拒绝未发布的结果并等待已登记的清理和通知注销；不将逻辑拒绝当作物理退役。

`observationSnapshot()` 只采集池内归还账本：未发布预留、持有租约、可立即复用的空闲、排队请求和正在退出的连接。排队资格与通知登记是两件事；预留或租约可同时处于退出中。隔离连接仍计入退出，HTTP/1 不报告 HTTP/2 逻辑流。时钟在锁外采样并复核账本代次；跨所有者汇总只允许同一时钟域，使用较晚采样时间，不是两个池的原子快照。

HTTP/1.1 服务端只在定长非空或分块请求的首个实际传输读取前发送 `100 Continue`。空读和完全由预读满足的正文不触发；这是 RFC 允许省略的情况。显式 `100` 与自动 `100` 共用响应写资格，本请求内只写一次；`103` 不消耗资格。最终响应在提交前可由同一任务的正文工厂读取请求，不能在最终头提交后补发 `100`。部分写出的 `100` 失效时，请求正文进度为零，保留写入前缀作为原因；读取退出后退役拥有的连接。

`HttpRoute(proxy: ...)` 显式选择明文正向代理。命中 `NoProxyPolicy` 时按原路直连；否则只解析和拨代理，`HttpClient` 与带路由的 WebSocket 握手从同一目标 authority 生成 `Host` 和 absolute-form。不可把普通 `assemble` 当作发往代理的裸套接字入口。直连及代理路径均不透传来路的 `Proxy-*` 请求头；认证由本跳的配置回调逐请求产生，`None` 表示无凭据，回调原异常和不合法字段均在拨号前失败。明确逐消息的 Basic、Bearer、Digest 可用健康连接，其他认证方案不借旧连接也不归还新连接；这不承诺连接绑定的多轮认证。明文代理一跳不提供凭据保密。407 由调用方读取，不自动重发；重定向每跳重新选路，不沿用上一跳的代理认证。未配置隧道能力时，命中代理的 HTTPS/WSS 在 DNS、装配和 TLS 前明确失败。

显式 `HttpsAssembly` 为命中代理的 HTTPS 提供认证隧道。CONNECT authority 总带有效端口；只拨代理，证书参考名、SNI 和 ALPN 属于源站。代理凭据只用于 CONNECT；认证隧道不借用缓存，也不归还缓存。CONNECT 与 TLS 握手在同一 `IOOptions` 上分别收紧，不继承上一阶段的局部到期时间。非 2xx 拒绝不启动 TLS；最多排空 64 KiB HTTP payload，保留最终状态、原因及独立清理错误。`HttpTunnelSecuringAssembly` 仅接收既有 `HttpDuplex`，不引入传输 SPI；可选安全装配在启动引擎前注册退役检查。HTTP 核心不导入 TLS，引擎退役与 Direct/TCP 退役分别确认；缺少任一证据仍保留连接额度。

### HTTP/2 连接池账本（W5）

`Http2Client` 与 HTTP/1 共用按源站轮转的等待资格，不共享物理连接或上限。每条连接有独立的流 ID、流控及写调度；等待首流前仅有预留，首组 HEADERS 获写队列接纳且池仍允许交付后才发布连接与流。对端流额度、应用持有的流租约、物理连接额度分别归还；换源重新拨号前须确认旧 TCP 和连接任务已退出。终结被拒时保留隔离条目；收到 GOAWAY、健康探测过期或 `retire()` 后不再借出新流。`retire()` 允许已接纳流结束，`close()` 是强制回收路径。

首组对端 SETTINGS 前的真实传输读失败保留其原异常供等待启动的调用者读取。TLS 1.3 客户端完成本地握手后仍可能收到服务器要求客户端证书的告警；该告警不等于普通关闭，不授予新的请求，也不触发明文重试。

[D-020](../../DECISIONS.md#d-020受管-http2-的出站字节由客户池或监听器统一记账) 增加受管 H2 出站额度：线缓冲在分配前按 DATA／普通控制接纳，受保护终结容量每连接单列。旧代与新代同时持有的字节不可重复使用；活跃写退役前不退款。独立验收 597–599：两条已建立连接竞争同一额度，一条带实际部分写时另一条拒绝且零 DATA／信用消耗；普通控制满时保留 RST；验证过的并发 authority 与 Host 等价拼写共享额度，不同来源和连接控制不混账。TLS 轮转另在真实旧连接与新连接重叠时验证，不以同代或模拟对象代签。

[D-025](../../DECISIONS.md#d-025受管-http2-双向-data-共用路由与源站限额) 在同一受管账本上补齐接收通道及双向路由／源站合计。整 DATA payload 在分配前确认实际流归属，按块持有到读完或丢弃；已脱离连接的正文仍带原回执。拒收只保留必需成帧元数据，原合法性判据优先。以真实双连接、原填充信用、同路由跨方向及代理后的固定归属验收，不能用仅出站、仅解析器或无 DATA 受管连接代替。

`HttpRoute(secureHttp2: …)` 显式配置严格 `h2` 装配，认证直连和 CONNECT 内的原始源站；未约定 `h2` 不产生 HTTP/2 字节，不能转 HTTP/1 或明文。明文 H2 经显式代理也走 CONNECT，不发送 HTTP/1 absolute-form 到 H2。代理认证不发往源站，关联认证的隧道不入复用池。TLS 优雅关闭让仍在读取的应用方向退出，先收拢实际密文前缀，再交换 `close_notify`；不把读停止当作 TCP 已退役。

自适应 `HttpRoute.selectProtocol` 直连和 CONNECT 都在一条既有传输上只认证一次，按实际 ALPN 移交唯一所有者。成功且未选 ALPN 才与显式 `http/1.1` 一样走 H1；告警或身份错误不回退。应用选用 `HttpAdaptiveClient` 时，连接在拨号前保留同一个物理槽，按认证结果接入 H1 独占交换或 H2 多流。未确认退役不会释放槽。严格客户端互不共享容量；同一自适应客户端使用固定路由和安全配置。跨配置代次的轮转仍需独立验收。

`HttpAdaptiveClient.request` 默认一次尝试。显式重投复用同一 HTTPS 源、路由、身份、信任、ALPN offer、物理账本与绝对期限。旧交换的结构化失败和退役均须可证；已交付响应、证书／身份／ALPN 拒绝与未确认退役不重投。后续合法的认证可选择另一个已配置协议；它不是失败回退，不发送明文。

按 [D-022](../../DECISIONS.md#d-022http2-完整请求继承显式的写入与响应头预算)，完整 H2 请求从 HEADERS 接纳至 END_STREAM 使用一次写入局部截止；响应头截止从根选项独立收紧。停止观察不撤回已提交的 HPACK 批次，也不提前退役活动 DATA 帧。正文借用保留源时钟约束；没有可证实的 GOAWAY 排除不能重投。

默认无 H2 健康探测。配置 `Http2HealthPolicy` 后，`pollHealth()` 使用原时钟和写队列，既不启动定时任务也不隐式拨号。它只保留一个待确认 PING：同一 payload 的按时 ACK 恢复可复用，其他字节或晚到 ACK 不确认。该观察不替代流、TLS 或 TCP 终结。

服务端可在 `Http2Connection.start()` 前调用 `shutdown()`：仍先发送 SETTINGS，再用保留的控制槽发出边界 0 的 `NO_ERROR` GOAWAY，在读取对端首组 HEADERS 前封口。连接启动后封口采用最后已接纳的对端流 ID；已接纳但尚未领取的请求仍可由 `acceptRequest()` 领取，已接纳流的数据、尾部和响应继续通过原流。`finish()` 才等待协议任务退出并终结传输。

显式 Push 使用原连接的 HPACK、写调度和流控；只在同源请求上发布或交付。它不是第二套请求池。服务器端的已承诺批次不能被普通取消任意删除；空 DATA END 不越过同一父流的 Promise。客户端关闭未完成父流时，用排在实际 RST 后的 PING ACK 归还有限识别窗口；关闭了的子流不占父流识别窗口。WebSocket、SSE 和 Push 清理逻辑流，不经由关闭 TCP 来解除一个流的阻塞。

## 4. 从固定 Wirestack 树拆出的接线

| 上游接线点 | Oros 改造 |
| --- | --- |
| `src/http/client.cj` 的 `StdNetTransportFactory()` 默认分支，`src/http/server.cj` 的 stdnet listener | 移除默认构造。HTTP 只用注入的连接能力；连接和监听按 §2 装配。 |
| `src/http/{server,tls}.cj` 直连 TLS engine，`src/internal/http1/{tls_client_pipeline,http2_connection_pool}.cj` 牵入 HTTP/2 | HTTP/1.1 核心不带 TLS config、TLS rotation、ALPN 或 HTTP/2 pool。保留协议中立的请求解析和连接复用，用 P4 侧装配 HTTPS。 |
| `src/http/websocket.cj` 借 TLS engine 的随机和哈希，`src/http/file_handler.cj` 直连 `http_files` | 两者都不参加首批明文 HTTP 构建。WebSocket 的密码能力后续单独显式选用；文件服务独立选择构建输入。 |

## 5. 链接证据与验收边界

`WS02-LINK`：Linux x86_64，Cangjie Daily `1.3.0-alpha.20261126001016`、CJPM `1.3.0-alpha.11`。基线为 Oros 提交 `8ca02c476ce0597d2de8345955549c01e896068d` 的 `src/core/src`；另加临时 `oros.net`／`oros.http`、一个独立 FFI 模块和三个消费夹具。这是本地一次性探针；源码树不含探针脚本或原始日志，不能仅从 checkout 复跑。取得留存的 `probe.sh` 后，可校验 SHA-256 `14edbc1bf92d1ad705d1d1f45b90f2361be5816c7239321e8aee91bda4032caf`，再复制脚本到空工作目录，用指定 SDK 运行 `bash <scratch>/probe.sh <oros-checkout> 8ca02c476ce0597d2de8345955549c01e896068d`。

| 探针 | 已观察结果 |
| --- | --- |
| 命名与可见性 | `cjpm init --type=static --name oros.tls` 拒绝点号根名；正例由 `oros.http` 调 `internal package oros.http.codec`，负例诊断明确拒绝同模块兄弟 `oros.net` 和模块外消费者导入它。 |
| 静态模块，未选／显式选配／缺归档 | 未生成探针 archive 时，独立消费者运行 `PASS plain`，`nm` 与 `readelf -d` 无探针或 TLS 相关符号／库。依赖独立 FFI 模块而缺 archive 时，构建明确拒绝 `ws02selected`。生成 archive 后，显式消费者运行 `PASS selected`，最终 ELF 定义 `ws02_selected_native`。 |
| 模块级 combined，独立二进制消费 | 以 `oros = "dynamic"` 生成 `liboros.so`，消费目录提供 `oros/liboros.so` 与同目录 `.cjo`，不提供源码和子包 `.a`；`bin-dependencies.path-option` 指向该 `oros/` 目录。消费者运行 `PASS plain`，最终 ELF 的 `DT_NEEDED` 含 `liboros.so`，未见探针／TLS 原生库。未过滤的根库确实包含 `oros.testing` 符号。 |
| combined 反例 | 仅给同模块新增无 HTTP import 的 FFI 子包 `oros.tls` 并配置 archive；再次构建后，`liboros.so` 的动态符号表出现 `ws02_selected_native`，证明不能把可选 provider 放进 `oros` 子包。 |

探针证明的是选配链接图和可见性，不是网络实现、TLS 明文进度或 combined 发布资格。此后的 `WS-03`／`WS-04` 已在同源码实际产物上验证明文端到端不带 TLS、显式系统解析与缺 provider 拒绝；`WS-05` 的 HTTPS 仍需真实 provider 及其平台资格。`WS-02` 不改变 `SUPPORT.md` 或发布清单。
