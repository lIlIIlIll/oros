# ProcNet：P2-04、P3-01 静态交付复核

基线：`9e62e2ab5e67e83ae3db9335ee2a92402130d763`。本分区未写仓、未构建、未执行测试；下述“断言”指已阅读的测试代码，不是本次实测。未采信历史绿灯。**不建议按当前源码签收**：进程观察的主错误可被清理覆盖；网络有正常控制唤醒被误判为硬故障、分配失败后无法销毁或永久等待；显式系统解析也有已接纳调用失去决定的问题。DNS 报文编解码与系统解析是不同实现，不能互证。未扩展 P4、非 Linux、TLS、Unix socket 或 file lane。

## 已确证的源码缺陷

|编号／范围|精确链路和最小正常 API 情形|影响、最小修复、可判定验收|
|---|---|---|
|N1 阻断，网络 native 拒绝回滚|UDP `sendTo`/`receiveFrom` → `network.cj:737–755` → `network_native.cj:333–352` → `ol_network.c:1853–1887`。端点、字节、live 和 handle 都已预留，小额 payload 的 `malloc` 返回 ENOMEM 时手工撤回漏了 `e->handles--`，返回 NULL 后已没有任何可归还的句柄。|合法小报文在内存不足时先收到 Other/ENOMEM；关闭端点后在 `ol_network.c:2475–2479` 永久不满足 ack 条件，`network_native.cj:467–475` 抛错，管理线程在 `ol_network.c:1201–1207` 等确认，native 状态和控制 FD 遗留。复用已有未提交 `ol_net_free`（2220–2277，连 deferred close wake 一并处理），保持 engine ref 到回滚完成。单次定向拒绝 6 字节分配，断言 ENOMEM、真实后续 UDP 收发和 ack_exit/destroy 成功。补丁 分区记录 `ProcNet-native.patch`。|
|N2 阻断，网络 reactor|普通数值 socket 并发 submit/stop 会产生控制字节；命令 drain 以 16 次为预算，`ol_network.c:1003–1019` 在末次 `recv>0` 时仍解释 errno；末次 `-1/EINTR` 同样报硬故障。成功的 POSIX 调用无需清空 errno；之前非阻塞 connect/EINTR 可留下非零值。|`ol_net_latch_fault_locked:304–335` 会封栅整个引擎，不是某一请求失败；现有合法在途请求/后继获取和 shutdown 因伪故障改变结果。只在 `n<0` 且不是 EINTR／EAGAIN／EWOULDBLOCK 时锁存；0 仍是 EOF。限定独立原生探针：前 15 次为 EINTR、最后一次实读一个真实控制字节，接着第二个真实 UDP 数据报成功、故障为零、端点释放。本情景不靠发送洪峰。补丁同 N1。|
|P1 阻断，`PROC-STOP` 及原错保留|`waitExit(options:)`、`waitReaped(options:)`、`waitResult(options:)` → `process_observation.cj:45–77`；当子进程仍候 stdin，注册截止并取消该观察，71 行先产生 `Cancelled(0)`，75–76 行直接调用用户 WakeToken.cancelWake；该 token 先归还真实时钟注册再抛自己的异常即可覆盖取消。同样可以覆盖 TimedOut 或 `result()` 原错误。`LinuxProcessChild:118–125` 还把 ECHILD 哨兵的转换置于观察清理之外。|违背 `TRACEABILITY.md:169,171` 的原停止种类／原所有权故障，他人观察仍活也不能弥补。只在已有主失败时压住次级清理错；成功的观察仍可交付独立清理失败；exit/reap 的公众解释应在有保护的观察体中完成。用 ManualClock、真实未退出的 child、先归还后抛的 WakeToken；三入口必须各看 Cancelled／TimedOut、正常兄弟仍取原退出／捕获；同一 ECHILD 实例不应因清理被换。|
|N3 阻断，托管 endpoint pin|`network.cj:679–685,722–736`：在 UDP 或 accept 的 acquire 中先递增 endpoint.live，再于 try 之前分配仅为闭包捕获使用的一元素 `Array<Bool>`。这一合法小分配可抛 OOM，843–849 的 withdraw 不在其控制流上。|即使没有任何 native request，`closeEndpoint:1414–1419` 也永久等不存在的 pin，`shutdown:1497–1504` 同样受影响。把 submitted 状态放进 pin 前已建的 NetworkGrant，或把整个标记的分配移到 pin 之前。只在资格版本拒绝同一处真实分配前置点；调用要返回原 Error，端点随后应能关闭且 shutdown 完成。|
|N4 阻断，托管网络结算|`network.cj:1202–1204` 先 `jobs.remove`；`1258–1268` 的 Error 处理只覆盖读字段。`1270–1279` 的 `netResultFailure`、`NetworkOutcome`、错误对象分配在保护之外（Exception 翻译 catch 本身也能分配）。例如一次小的零长度 `sendTo` 已在内核成功，只在构造 outcome 时发生 OOM。|唯一 dispatcher 越过原请求：native record 未 ack/free；`awaitDecided:195–200` 没有任何可唤醒的结果；shutdown 最后等待 `preparing`（1488），调用/引擎不再终止。将结算准备和异常翻译都置于统一 Error 退役边界，先准备公开结果再 take_fd；失败归还原 record 一次，交付同一 Error，并保留已有其他请求的排空。构造结果时资格单次拒绝，断言错误身份、另一个真实操作可决、两次 shutdown 可返回同一已记录错误，不可只断言“抛错”。|
|R1 阻断，系统解析结算|`resolver/system_resolver.cj:638–640` 摘除 job，`674–680` ack/free 后才调用 `resolverFailure`（191–206 至少构造 IOException，未解析还构造 causes）。合法未解析名字、已取消的实际 lookup 都会走；若这一步 OOM，`ResolveObservation.awaitDecided:148–155` 没有可见结果。|原 lookup 不退 `preparing`，`shutdown:723–732` 等待不可能完成。所有结果、失败及 Exception 映射在统一保护下准备，然后 retire 与公布；若准备失败先真实 retire，给原观察者同一 Error，按已有策略 fence 并继续排空。注入解析结果包装的一次 Error，断言原观察者和重复停机都收到同一对象、没有挂住。|
|C1 可靠性，初始化 FD 双重关闭|`ol_network.c:1242–1254` 已用 `SOCK_CLOEXEC|SOCK_NONBLOCK` 原子建 channel，却再次 `fcntl` 设置同样标志。一旦第一个 cmd pair 的任一 fcntl 返回错误，helper 先 close 两端但未置 -1；`1329–1337` 外层再 close 同一对数值。|正常构造 `LinuxNetworkEngine` 遭系统操作拒绝时清理两次，并发打开的其他业务 fd 可能误关。删 Linux 上冗余 fcntl 循环，留下单一所有者；或置回 -1。独立链接故障注入只拒绝冗余 fcntl，真实 pair 仍有 CLOEXEC 与 NONBLOCK；若采用置 -1 则要求失败时每端仅 close 一次。|
|N5 功能，数值 TCP 真实对端|`network.cj:1241–1245,967–974` 对 connect 不读 peer，直接将调用者传入值作为 `TcpConnection.remoteAddress`。`ol_network.c:635–661` 实际读取 kernel peer 证明连接已建，却丢弃这个值。Linux 上监听本机回环，使用同端口的未指定 IPv4 地址拨本机时，内核将端点规范化；`incoming.localAddress` 是回环，`outgoing.remoteAddress` 仍是未指定地址。|违反 `wirestack-interfaces.md:22` 返回两端的含义及 `consumer/src/net_loopback.cj:40–41` 所称 reciprocal kernel addresses。原始目标与已连 peer 要区分；把内核 getpeername 结果写进 decided 协议／result_addr，托管两端一律読む该结果，验证两向地址相等和真实字节，而不是比较所传参数。适用 Linux 目标；未实跑。|

## 验收证据本身的缺口

- **E1，IPv6 会假绿**：`consumer/native/network_probe.c:1433–1450` 已用真实 `bind(::1)` 证明内核具备能力；1451–1454 和 1462–1466 在同机 provider 的 literal/监听失败时仍打印 `LIMIT` 返回，`main:1543–1545` 只看 failures。最小反例：同一宿主 raw bind 成功而启用后端的 IPv6 listener 返回错误；验收反而 PASS。仅允许最初的 OS 能力探测跳过；之后任何 provider 拒绝要导致非零。补丁见 N1。
- **E2，UDP 端口回收的正对照不判别**：`consumer/src/net_shutdown_fence.cj:180–191` 把 fresh provider 成功绑定原 UDP 地址作为原 fd 关闭的证据；`ol_network.c:1527–1530` 对两个 UDP fd 均开 `SO_REUSEADDR`。在 Linux 上两者可同时 bind 同地址同端口；所以这条断言不能区分旧 fd 是否还活。保留生产 UDP 策略，不擅自引入独占端口契约；用未设置重用的独立内核 socket，在旧 socket 活时必须 EADDRINUSE、停机后同一见证者才可绑定。`consumer/native/network_probe.c:922–945` 已有相同思想在 TCP 的正反控制，不可拿 TCP 代证 UDP。
- **其他确定的异常位置**：同 N4/R1 的 dispatcher 在 spawn 体开始才分配单字节 hint（`network.cj:1069–1077`、`system_resolver.cj:575–589`）；异步起动后的分配异常无法由构造器 catch，后续请求无消费者。应将固定 hint 随 engine 在任何 native lane 构造前预分配。同一网络 shutdown 在立 `shutdownStarted` 后、正常结果发布前分配 `ArrayList`/toArray 摘端点（`network.cj:1492–1497,1536` 一带），若抛 OOM，跟随 shutdown 调用也永久等待。宜在 gate 下取一个现有 endpoint id、出 gate 后真实关闭，或预留有失效安全的退出表，不依赖临近退出时临时复制。不能仅在 finally 标 `shutdownDone` 而遗留原生资源。
- **非阻断边界／待实证**：系统 resolver 的原生 `request_capacity` 明确定义为 staged 到 ack（`ol_resolver.h:13–16`），managed preparing 延伸至 WakeToken 退役（`system_resolver.cj:541–563`）。未将 TCP/UDP 专属的 `net_retiring_credit` 契约套给 resolver。managed `requestCapacity` 字段只储存、不另限制，若另有“调用全寿命”承诺才需补 gate 和 held-cleanup 轮次。`network.cj:780–808,1450–1477` 的 stop flag 与 native stop 不在同一持锁区；当前 staged-shutdown witness 等 `ol_net_stop` 已返回后才释放 staging，不能判定两栅之间的提交排序，不将尚未有“以哪一栅为公开线性化点”的文档约束直接算实错。`ol_network.c:73–76` 的进程全局 trace level 在 reactor 活跃时动态设置没有原子同步；未见对应的高层公开 API/动态设置契约，不算已批准产品能力。

## 跨包责任链

1. `ProcessCommand`／`startPipeline`／`capturePipeline` → managed admit 与 session/children 预算 → `ProcessLaunchVectors` 与 native plan 预留 → 逐阶段 claim/posix_spawn → 三条父端 adopt 到私有 Stream 引擎 → job commit → `ProcessChild`／`ProcessCapture`。exit 是 waitid 观测，reap 是原 PID waitpid 的独立消费；shutdown 先封栅、归还父 stdin 再其它端、等待 capture/实际 reap 或同一所有权故障、最后 native join/ack。普通观察取消只撤本次等待，不能关流/发终止信号。
2. `resolveEndpoints(numeric)` → std 数值解析 → 单地址，不接触 resolver；域名 → 仅显式 `Resolver.resolve`。`LinuxSystemResolver` → scope/clock、bounded prepare、复制 host/port、worker getaddrinfo/freeaddrinfo → ready queue＋hint → managed copy/ack → 结果或含 EAI 的原失败。停止和 scope 在原工作退休前不得伪造完成。纯 `dnsParse`／`dnsEncodeQuery` 不走此链，也未声称实现递归 DNS、缓存或联网收发 DNS 包。
3. `TcpDialer.connect`／`TcpListener.accept` → managed Grant/PID-independent endpoint pin，stop sources → native poll/原始 socket → ready queue → detach/ack/free → stream host adopt → delivery commit → 连接两地址与 `StreamViews`；独立监听器关闭不回收已交付的连接。`DatagramSocket.sendTo/receiveFrom` → 相同获取额度和事件 → 单次 sendto/recvmsg(MSG_TRUNC) → 带真实数据报长度/source 的 Datagram；零长包不是 EOF。`net_loopback.cj:33–79` 分别核对双向半关、空报文、零目标容量、截断／后继，非文件 lane 或 TLS 证据。

## 完整读过的归属文件（22 个，每行均含声明、注释、实现、条件编译及测试文件）

|文件（从 1 至所列尾行）|实际核查的不变量；对照的消费断言／缺口|
|---|---|
|`core/src/process/process.cj` 74|绝对路径、显式 argv[0]、后续参数、环境名字/值分别验证 C 边界，快照不变；capture 上限用减法避免加法溢出。`consumer/src/process_arguments.cj:14–32` 后逐字段零 pipe/spawn，实际子进程长度帧。|
|`core/src/process/session.cj` 84|ProcessChild 的 exit/reap、stream close、stage 顺序与 launch/wait 错误类型边界；`process_observers.cj:235–258,276–305` 比较真实状态、ECHILD 身份。P1 发生在 provider 解释处。|
|`core/src/process/capture.cj` 946|预分配两个有界前缀与工作区、启动门、停止/回滚、输入写与两路独立排空、饱和计数、拒绝/真 EOF/释放错误与原错分离、三泵 join；`capture_test.cj:68–178,231–314,315–473` 和真实 consumer `process_capture_progress.cj`。|
|`core/src/process/capture_test.cj` 473|检查跨 Int64 上界、饱和后仍处理原失败、每请求与累计进度、真实 Error 身份、stop 与 EOF、读写拒绝保留前缀、release pair；纯测试不能证明实际 PID 或 fd，另对 `process_*`。|
|`core/src/net/endpoint.cj` 73|数值短路、选配 resolver、未配域名拒绝、TcpConnection 两端元数据、Datagram 保持 `0 ≤ transferred ≤ datagramBytes`；`net_loopback.cj:40–79`。N5。|
|`core/src/net/endpoint_test.cj` 42|fixture 统计调用，实证入口区分数值无需 resolver 与名称委派；这不是系统 lookup 的证据。|
|`core/src/net/dns_wire.cj` 833|wire/header 限额先于按报文长度分配；计数/完整消费、question 与 section identity、RDLENGTH 和 label 边界、pointer 必须此前验证的 label、跳转次数、SRV 不压缩、ASCII profile、原始 RDATA/结果防别名；envelope 可取真正截断包的 question，与完整包 API 分开。|
|`core/src/net/dns_wire_test.cj` 734|逐读 `96–434` 的类型长度、指针、分节、所有权与回编码，`501–648` 的截断 envelope、变体与保留结果。未将确定性变体叫泛化的覆盖率或模糊实绩。|
|`linux/src/process.cj` 695|引擎预配容量、session/children/plan 入场、三端 adoption、commit 与 fence、捕获任务与真实事件独立、关闭阶段先 stdin 后输出再收参考；`process_commit.cj:45–175`、`process_matrix.cj:218–240,295–434,472–654`、`process_observers.cj:319–353`。|
|`linux/src/process_native.cj` 166|FFI 负状态、C 字符串、计数字节/指针表、stage 逐个设置、FD 所有权和 join/ack/destroy；`process_arguments`、原生 `process_retirement_probe` 和 `process_inheritance`。无 `execvp`/shell 回退。|
|`linux/src/process_observation.cj` 147|每个 observer 自有 stop、时钟域、monitor 决定，exit 与 reap 独立字段、WaitCause 稳定身份；已验证缺陷 P1。`process_observers.cj:87–153,230–307,319–350`。|
|`linux/src/process_qualification.cj` 27|正式 `ObserveProcess=false`；所有资格观察/容量替代在独立 overlay，默认预算原样返回，不开放公开构造注入。`scripts/validate.sh:73–97` 静态检查构建机制；正常制品符号未重验。|
|`linux/src/net/network.cj` 1630|Grant／StopSources／prepared connection 的 ownership；endpoint pin/live、preparing/jobs、native 内核结果到公开提交、交付后 listener 独立、close followers/关停；`net_retiring_credit.cj:48–77`、`net_cleanup.cj:125,197,319`、`net_shutdown_fence.cj:74–194`。N3/N4/N5、E2 及关停临时分配见上。|
|`linux/src/net/network_native.cj` 477|地址 octet/family/port/scope 转换及 pin/release；申请拒绝和已决定 errno 的语义分开；request buffer/拷贝、fd 移交、join/ack/destroy。`net_decided_errno.cj`、`net_settlement.cj:62–136`、N1。|
|`linux/src/net/network_qualification.cj` 45|两项静态 false、park/no-op/真实 read 透传，对照 `consumer/qualification/network_qualification.cj` 及 `scripts/validate.sh:73–97`；生产禁开公共 probe 参数。|
|`linux/src/net/resolver/system_resolver.cj` 803|显式 bounded worker；host 长度、scope、外域/预停止、绝对到期提交前复查，stage/refusal 回滚、原结果与 WakeToken 清理优先级、对 EAI 保真、关停等待；`examples/resolver/src/main.cj:56–226` 和 `consumer/src/resolver_fault.cj:32–80`。R1、hint 预分配缺口。|
|`linux/native/ol_process.h` 137|opaque engine/plan、阶段状态、取 fd、事件、出口握手；对照 native 实现与 Cangjie foreign 签名，区分传输和工作状态。|
|`linux/native/ol_process.c` 2522|plan/slot/record 配额，pipe2 及子侧 fd flags/closefrom、SIGCHLD 策略、spawn claim、逐 PID waitid/WNOWAIT 与 waitpid、ready/event 引用回收、notify fault、manager 和 exit 独立确认；`process_wait_probe.c:146–234`、`process_observers.cj:160–350`、`process_inheritance`、`process_capacity`。|
|`linux/native/ol_network.h` 334|staging 尺寸/错误域、payload 与 endpoint ownership、ready/ack/free、exit 真实确认。170–193 承诺拒绝后不留所有权，N1 反例。|
|`linux/native/ol_network.c` 2552|地址字节转换、endpoint/open/retire、单 reactor 和公平批次、连接 SO_ERROR/peer 校验、accept4、UDP recvmsg(MSG_TRUNC)/send、独立状态与 errno、staging/ack/free/joins。核对 `network_probe.c:242–276,525–669,895–947,1065–1149,1416–1525`。N1/N2/C1/N5，E1/E2。|
|`linux/native/ol_resolver.h` 249|请求 cap 对 staged→ack、worker cap 对并发 getaddrinfo、不承诺 libc 全比分配；EAI、stop、工作结果不混同。|
|`linux/native/ol_resolver.c` 1265|抄 host/port，不跨 worker 持 managed 指针；地址去重、数量上限、freeaddrinfo、claim 前/后 stop、队列/hint、join 和 destroy；`consumer/native/resolver_probe.c:190–382,383–552,584–608` 与 `resolver_fault.cj:64–79`。R1 在对端包装，不强加 native 的新故障。|

## 九维签收判定及未读范围

1. **功能**：真实进程四种观测、UDP/TCP/显式解析和 DNS wire 各有清晰入口；N5 对端不是 kernel 对端。2. **API**：`IOOptions` 原错和已生效停止不可在 finally 丢失（P1）；拒绝/操作错误不能混为容量。3. **架构**：纯契约不反向引后端；TCP 数据交既有 StreamViews，DNS wire 不伪作系统 DNS，探针独立渠道。4. **并发/生命周期**：N1/N2/N3/N4/R1 为可达的归还、调度或退出问题。5. **异常/取消**：主错误与清理次错、已发布／未发布、scope stop 与真实回收必须分别验；不能等失败后简单伪作退役。6. **FFI/溢出**：拷贝、计数、errno/EAI、CLOEXEC/owner 均查；N1/C1 是局部资源回滚缺口。7. **复杂度**：DNS 有 message/name/record/hop 明确硬界；压缩链 seen 扫描最坏每名 O(hops²)，有硬界、未据此判阻断。过程/网络/解析 join 处有同步空转（例如 `network_native.cj:461–470`, `system_resolver.cj:783–803`），持续时间取决于 OS，值得换可挂起确认，不把本次静态观察当压测。8. **测试**：列出的消费者分开核真实数据、PID、字节、地址、异常和所有权；E1/E2 及新增分配/清理失败需定向门和反证。9. **文档/发布**：`SUPPORT.md:63–69,98` 仅批准指定 Linux x86_64 Daily/静态；重验须绑定修正后的同一来源/制品，历史 `E-*` 不能证明本次。未读范围：指定 22 个归属文件无未读源码区间；其余包、全量 consumer、全套发布物及原始运行日志非本分区，只定点阅读列名接口/断言。未做性能采样、运行覆盖、编译、整套测试或发布签字。