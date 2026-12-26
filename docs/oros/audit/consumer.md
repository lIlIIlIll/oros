# Oros 独立消费者验真：P0–P3

基线 `9e62e2ab5e67e83ae3db9335ee2a92402130d763`。只读静态审查：没有编译、运行测试、查验历史制品或更改库。消费者四目录、`scripts/validate.sh`、`scripts/release_inputs.py` 未见工作树差异；`scripts/matrix.py` 用 Git 对象为准，不把工作树在 SR-CLOSE-RESERVE 多出的 CASE 当基线证据。应用组只交接三件原生夹具，不审应用消费者。以下“证明”指 oracle 在指定输入上能区分什么，**不是当前实测 PASS**。表列实际细读窗口，其他部分只查入口／断言索引；未逐行审计整个 C/Cangjie 文件或对应库实现。

## 可复核发现（最小反例均为静态变异假设，未执行）

| 优先级 | 定位、反例、收敛 |
|---|---|
| P2 M11 | `docs/oros/native-io.md:453` 需要同一次原代请求的三早一晚、实际登记、恢复顺序与取消隔离。`scripts/matrix.py:24,609–611` 只收 `three-observers` 两条消耗前见证；`scope_matrix.cj:59–101` 在 `BeforeDrain` 验三个 Pending 和取消，没停在 seal。补充 `m11-seal` 不入矩阵，`scope_matrix.cj:116–158` 在 seal 后只等第四个任务 **调用 await 之前**开的 latch、睡 50ms，既不确认前三个在 seal 前登记，也不确认第四个在 seal 内阻塞/没有返回。反例：仅让 seal 后新进入的 `await` 返回封存值，却继续使 `isCompleted=false` 且不唤醒已有等待者；两个现有场景均不辨识该早返。合并同原代两栅栏，记录并断言每个 `await` 实际进入／未返回及 retire 后恢复；M11 缺任一见证即非 pass。 |
| P2 M36 | `docs/oros/native-io.md:478` 明定两停点均 `isCompleted=false`／观察者未恢复，另有单槽、单 credit、仅够一次的额度下 Async/Direct 同向连续真短读、真短写。`native_matrix.cj:789–898` 证保留 bytes、竞争 B 拒绝/不分发、原结果与 B 复用，却在 `holding.await()` 后才观察原结果，不保留 operation/返回标记来检查两个停点；`scripts/matrix.py:49,507–515` 只映射此场景。`scope_matrix.cj:170–182` 的 `m36-reissue` 不入矩阵，`main.cj:928–937` 给它 **2** credits，只测一次 `readAt(2)` 成功后 `readAt(1)`、并非两 facade 各自连续真短读写。反例：在 seal 提前恢复已挂起的 awaiter，同时保留账和原值直到 retire，当前 M36 仍绿；或留一笔旧 credit、先返 slot 与 bytes，额外 credit 吞掉该漏测。分别固定两停点与真实单 credit 续发窗口；文件行不能引用 `stream-successors` 填缺。 |
| P2 IPv6 | `network_probe.c:1434–1466` 在真实内核 `socket/bind(::1)` 成功后，`ol_net_listener` 返回 NULL 仍打印 `LIMIT` 并正常返回；`1527–1545` 只把累计 failures 决定总 PASS，`scripts/validate.sh:239–245` 只要求总 PASS，`scripts/matrix.py:990–1027` 无 IPv6 子见证。反例：库仅对 INET6 listener 返回 `-EINVAL`，IPv4 等均正确，则受支持能力缺陷当平台略过。仅允许内核先验不支持的预期 errno 形成单列 `unexecuted`；内核可用后库拒绝须 fail；按 `v6` 实际收发以及完整 16 字节断言进入独立资格行。 |
| P2 消费场景退出码 ≠ 完成见证 | `scripts/validate.sh:105–179` 普通消费场景只验退出码（`main.cj:789–998` 实际定义了 `PASS <scenario>`）；`scripts/matrix.py:11,1237–1267` 只查映射场景，文件行一部分 `trace_ok` 落下 default True；`scripts/release_inputs.py:631–664` 将非空日志清单反向从结果 TSV 推导，`scripts/verify_delivery.py:251–273` 拒绝重复/非 pass，但不要求 Runner 的完整清单。最小反例：`async-memory` 进入后写一行启动日志即正常返回 0，未断言仍签收；发行复算若缺 `fs-close` 的 TSV 行及其对应清单条目，也无法发现缺项（不是说原脚本会无故丢行）。普通场景要求**唯一终态**和 exit=0；独立静态期望库存与结果做集合相等，否决错名、缺行、重行。 |
| P3 FS-CLOSE 硬编码 `release-once` | `fs_matrix.cj:137–155` 只检查两个重复 API 成功、`isClosed`、读 `Closed(0)`，没查实际 fd 或释放次数；没有被矩阵消费的 release witness。反例：只重复调用 native release 且忽略第二次 `EBADF`，表面结果保持，场景仍打印 `release-once`。以同 fd 的真实 release 事件计一次并控制编号复用；`main.cj:449–486` 的 `shared-slot` 是另一入口/场景，不能代替 FS-CLOSE。 |
| P3 负编译可能把崩溃当预期拒绝 | `scripts/validate.sh:329–383` 和 `scripts/validate_packaging.sh:161–169,306–331,497–531` 以 `if cjc ...; then fail; else` 加诊断文本验证，不区分普通拒绝与信号退出。反例：预期错误已刷出后编译器在退场时 SIGSEGV，负项仍可 pass。要求受支持编译器的常规诊断退出及锚定的源位置；网络同源正编译已能排除“夹具本身无效”，不能排除负编译的异常终止。 |

## 入口、矩阵与证据边界

- `scripts/validate.sh:16–42` 版本与架构的硬门固定指定 Daily、Linux x86_64，拍快照并校哈希；core 单测跑**未覆盖** core（`core-test-target`，`--timeout-each=15s`）。`44–71` 资格原生归档只重定向 `pread/pwrite/close`、request-new/take、`waitpid/waitid`、`recvmsg`，并启用 `OL_TEST_PROBES`；其余结果仍应沿原实现。`73–98` 从快照建资格树并编 `consumer`（显式选择 process），另用同一网络的两个负夹具对资格 CJO **正编**。这不是普通库接入或 ABI 证明。
- `105–179` 的普通 Cangjie 场景上表见盲点。仅 Runner、未见同名矩阵行消费的场景：`async-{memory,composition,buffers,tools,text}`、`stop-seek`、`close-results`、`credit-after-ack`、`merged-wake`、`shutdown-final`、`stop-kind-order`、`m11-seal`、`m36-reissue`、`stream-re-admit`、`fs-{open,share,progress,close}`、`sync-{buffered-reader,buffered-writer,reader-combinators,memory-zero-capacity}`。无专行不自动表示产品缺陷；M11/M36 有明确必证条件。`181–319` 独立 C 探针大多要求退出 0 **且**终态/事件；`process-retirement` 七个模式逐个非零标失败，矩阵另收七条 mode-specific 事件。`managed-pipe` 是日检无 native 外部对照；`foreign_min.cj` 只在 `foreign-unscoped fail:139` 时诊断，永远不翻绿。
- 两个预期 watchdog：`scripts/validate.sh:147–160` 均要求 124 + 场景护栏，不能当普通超时 pass。M25 还有真实原代 record interception、另一真实文件 close、至少 1s 周期复测、计数/ledger/dst 不变及禁止原代 ack/publish/return（`evidence_matrix.cj:12–45`、`scripts/matrix.py:571–583`）。SR-UNKNOWN 先验证 TCP/真实前缀、不同请求已经退役、250ms 未 destroy、最后一次 ledger/缓冲/fd 快照；`scripts/matrix.py:256–276` 验事件顺序及禁止 ack/close/join/destroy/意外返回。后者没有定期重查最后快照后的 managed `isCompleted`/账/缓冲：只在 marker 后、没有这些受禁 native 事件地发布原代，且 shutdown 仍卡，可穿过该窗口；不能声称持续守住所有性质。两者的 124 是 GNU `timeout` 汇总码，非独立采集实际发信和子进程终止原因；脚本另有 `timeout 15s/60s` 无 `-k` 的正向调用，TERM 不退出时无硬上界。建议对 SR-UNKNOWN 增有限、带时间点的再次观测，父进程独立记录发信/回收及每类运行退出；不要把非 watchdog 124 放白名单。
- `scripts/matrix.py:13–50,435–615` 文件 M1–M36 单独；综合 stream/SR、PROC、NET、P0-02 从 646 起。行由场景状态 + 指定事件精确匹配（部分按顺序/负条件）组合，不是实现覆盖率。`M34` 原生不同 TID + 逻辑 owner/Thread 断言分别在正常/异常循环执行；未观察两次在矩阵为 partial；不把同 TID 的多次采样当迁移。`M23` 真实 native 注入 ENOMEM + 一次性拦后续策略 + 原对象重复观察 + 无提交/ack/destination 不变 + 复用；这是**完成存储政策拒绝**，不等价于真实 managed 分配器/全局 OOM、GC 压力或未知分配位点均安全。`M29` 在有闲 credit/bytes 下鉴别同槽拒绝，原生 trace 按 fd 区分两个正常和未绑定回滚；不能拿 Busy 一词当依据。混用 `stream_mixed.cj` 确有真实 file + TCP / pipe 同一个 host 的 ledger，不靠并列 file-only/stream-only；不并入 M 表。
- `386–399` job 失败或矩阵缺/不符都不会发 Daily pass receipt；`3` 是不完备，非 0。直接 Daily 的 `log-manifest` 只验证所列日志非空/hash，不调用 `verify_daily`；它把五项声明的覆盖复制后立即构建，并不校验已构建的资格树或把 executable/CJO/archive 摘要放入 `daily-pass.sha256`。完整发布校验 `scripts/verify_delivery.py:322–369` 会检 `verify_daily`（覆盖目标逐字恰好等于已绑定输入，未覆盖文件逐字相等，额外文件/符号链接拒绝）并从冻结 matrix 复算。故直接 receipt 不能证明“实编树无未声明 overlay”或“正编拿到了哪份 CJO”，交付校验也未重跑资格二进制、未把字节相同的 retained tree 变成编译输入证明。最小区分检查：在副本覆盖非声明 `linux/src` 的一个非场景路径／构建后保留替换树，直接 Daily seal 无专门复查；完整发行验证拒绝保留树不一致。这里是直接门与完整门的保证边界，不是发现本基线偷偷加了 overlay。
- `scripts/validate_packaging.sh` 才编正常 archive/CJO 并跑生产负项。应用层内容另组；此处只核对哪些夹具接到哪一道门，网络正负同源对照不被当成运行结果。不外推其他 SDK、平台、后端、DNS/外网/TLS 或 P4。

## `consumer/src` 文件账（证据窗口 → 未证）

| 文件：已读关键范围 | 对应判据 → 未证窗口 |
|---|---|
| `async_buffers.cj:103–112,132–142,151–207,214–265,276–309,318–367` | Runner；cache 命中先拒到期并保留 4 bytes，Direct 部分错延期报告一次，seek 已提交结果与 stop 区分，嵌套 drain 的真实 sink/flush 计数；不代表真实 OS 链路的所有注入组合。 |
| `async_composition.cj:28–54,69–87,100–142,189–263,269–374` | Runner；父子 scope identity、停止后目标尾哨兵与下一字节、真实文件不进入/进度，关闭升级与先发 program error 的身份；不推广到网络/文件以外的 provider。 |
| `async_memory.cj:14–42,72–106,114–141` | Runner；直接/异步 memmove 重叠内容/cursor，期望 domain 拒绝，byte queue 不越可见区间；首要缺独立终态检查，分配故障未见证。 |
| `async_text.cj:27–99,111–163,187–238,248–294,418–427` | Runner；严格 UTF-8 错量与保留对象、真实管道分块，停后可重试、writer 保留合法前缀，iterator 结束不复活；只限列举编码/分段而非全面 fuzz。 |
| `async_tools.cj:255–375,380–505,509–560,587–679,707–735,770–854,894–914` | Runner；copy 的双方计数/owned suffix 与 stop 后未 invoke，exact/剩余/limit/clock/slot 并测；多数为脚本化数据源，不是 native 错实际矩阵；测工具不把 counter 等同字节校验。 |
| `evidence_matrix.cj:1–46` | M25 watchdog；真正拦截后继续非原代 close，循环检查原代未完成、目标/bytes/acks 等；只证明缺记录观测区间，不证明永不故障/可无记录回收。 |
| `fs_matrix.cj:1–174` | Runner；ReadWrite 真实 open、ReadOnly 拒绝，切换 facade 后 position=4、Busy(0)、已知带量故障；FS-OPEN 的 7 字节夹具与另一文件同长，选错仍可 pass（需读区分字节）；FS-PROGRESS 只校 IOException 的 transferred，未校精确 errno/盘面；FS-CLOSE 漏实际 release 次数（上表）。 |
| `host_matrix.cj:48–161,203–287,314–435` | M6/M13/M14/M20；脚本 provider 分别构造错误代、已派发未调用、拒 attach、CallContext、禁 drain 时序；不作为真实 syscall，M20 已接纳未分发另依赖 core CASE。 |
| `main.cj:12–19,175–190,309–366,449–564,687–785,789–998`，另读其余入口/采样断言 | 分派及 M3/4/6/10/12/15/16/22/24/25/27/28/29/30/32/34/35 的主要文件/时钟桥。M29 清晰鉴别同槽，M25 两路径分开。普通 dispatch 有终态输出，但 Runner 未核；M36 reissue 的 completion 分派实际为 2。 |
| `native_matrix.cj:62–93,156–194,244–274,296–309,350–376,453–470,501–545,588–609,661–682,789–898,899–1047` | M1/2/5/6/7/8/19/23/24/28/31/36；stop 前无 syscall、通知合流、精确 errno/进度、stale 不复制、reserve 拒绝、两窗口 bytes；M24 明断 causes 空，仅 file lane；M36 不读封存时公开事件，上表。 |
| `ne12.cj:1–17` | M6/NE12；C FFI 返回正常才输出 joined/retired 详情，实际靠下表 `ne12_probe.c` 生命周期检查，不从常量句独立证明。 |
| `net_cleanup.cj:125–150,197–234,319–362,402–415` | NET-TCP；回调取消/观察/异常一次，connect 成功但清理故障不交付、既定 Closed 不被覆盖，reentrant close 真返回和 successor；不代表所有回调故障类型/每个 endpoint API。 |
| `net_decided_errno.cj:1–44` | NET-UDP；一次 `recvmsg` ECANCELED 是 Other(0) errno 125，哨兵完整，真实下一报 `xy`/source exact；仅这条注入和 IPv4 UDP。 |
| `net_delivery_witness.cj:61–83,116–204,239–342,350–443,447–484` | NET-TCP；connect/accept 在 adopt 前、commit 前、seal 前/后、commit 后以 raw-close/abort 差量 + peer EOF/双向、端口独立复用确认；失败原件证明限真实 loopback 连接拒绝 errno 111，不假定所有 errno。 |
| `net_hint_read_error.cj:20–84,92–118,132–191` | NET-UDP；消费真实 hint 后 IOException/Exception/Error 保留精确对象及字段；EOF/EPIPE precedence、二观察者，端口重新 bind；不外推到请求 lane/cross-engine。 |
| `net_loopback.cj:27–84` | NET-TCP/UDP；真实 IPv4 双地址、listener 独立关、FIN 后反向流、源/报文长/截断/零容量与后继；不证明托管 IPv6。 |
| `net_public_windows.cj:113–190,211–278,287–336,350–405` | NET-TCP/UDP；实际 shared clock domain、过期前后、等待中拒绝，close followers 和 shutdown 保留已交付 streams；按内建 loopback/定额，不证明真实系统多时钟环境。 |
| `net_registry_witness.cj:76–196,210–282` | NET-UDP；已提交未归返时实际 dispatcher registry 查到原代（相对 send 后基线 delta=1/1），额度占住、后继真字节；拒绝路径 delta=0 且同原代无 entry，不能证明多 engine 并发归属（qualification counters 全局）。 |
| `net_retiring_credit.cj:39–80` | NET-UDP；清理栅栏持额度，另一正常 receive Busy、超限仍 LimitExceeded，真实相邻 datagrams/source；同 socket/固定阈值。 |
| `net_settlement.cj:62–84,102–158` | NET-TCP；连接 adopt 失败时无交付、双向真实 payload、分开的 quota 与关闭，余 datagram 可用；只列举三 refusal。 |
| `net_shutdown_fence.cj:74–190,206–267` | NET-UDP；native hint 与 managed monitor 分开，stage 被撤/目标没改，断 completion fd 原生 EPIPE 保真及独立端口复用；单套 IPv4/固定竞争。 |
| `p1.cj:17–48,53–95,99–154` | M1/M23/M33；EINTR 有/无 stop 的 read/write 次数及光标，release errno/cause/实际调用数，预派发失败原对象 + 无 native 活动 + 销毁先于观察；不等价真实通用 ENOMEM 分配失败。 |
| `p2.cj:13–78,84–118,121–194` | M8/M10/M17/M31；Async 已完成失败 vs Direct 同步、pthread 与 plain pending 拒绝、completed 重读、seek range/native errno 分离、WriteZero 对比 EOF；只测所列 facade/options 组合。 |
| `process_arguments.cj:1–94` | PROC-ARGS；path、argv0、3 个后续索引、环境键和值逐项验证 IllegalArgumentException 和零 pipe2/spawn，正向核实 UTF-8 字节帧、实际 exit 127/ENOENT 与两级快照；NUL 构造路径共享 `ProcessCommand`，不把 capture 断言说成独立 start 调用覆盖。 |
| `process_capacity.cj:11–59,69–105` | PROC-ADMIT-IO；真实 6 并发方向与账 49152，重复/第三路未 pipe2/spawn，一个真实双满管 EAGAIN 并校验每字节尾码；限 4096 管容量和该资源配置。 |
| `process_capture_progress.cj:16–66` | PROC-CAPTURE/FAULT；真实 stdin accepted 总计（matrix 同 syscall 和聚合）、EPIPE 当代 0、stdout/stderr 精确前缀/退出，合并 stderr 在实满后前进；不等于文件或任意多进程 fanout。 |
| `process_commit.cj:45–134,144–181` | PROC-ATTACH[-STOP]；原 PID 已 spawn 后才停，分别验证手动/捕获胜序、早错误可保留、原子 EOF 与 fds 复用、reap 一次；较早故障优先只测已列 capture 轮。 |
| `process_exit_windows.cj:76–139,160–202,221–269,288–338` | PROC-EXIT；stdout/stderr 单边持有与双 EOF、真实 EAGAIN、sideband、原 PID 阶段和等待状态分离；fixture descendant 仅指定拓扑。 |
| `process_fault_signal.cj:20–59,66–145` | PROC-SHUTDOWN；真实 SIGPIPE/native EPIPE，兄弟仍阻塞、原 wait 真进入及隔离 TCP/engine 后继；不能以此证明无旁路所有信号。 |
| `process_matrix.cj:40–56,85–123,143–215,218–282,295–411,434–542,558–641,654–751` | PROC-{ADMIT,ATTACH,STOP,REAP,CAPTURE,SHUTDOWN}；实际零 cap/非零退出、捕获限制、fd/回收、故障叠加、额度保持、继承写端、原错误；`independentCaptureShutdown` 系其含参分派路径的一部分，结论限各自验证；退出值不证明回收。 |
| `process_observers.cj:87–152,164–214,230–306,319–362` | PROC-STOP/REAP/REAP-FAULT/SHUTDOWN；同原 PID 双观察者分组、收割前结果与已消耗/未出状态 ECHILD、健康兄弟保留且二位 shutdown 都等待；限制于被选 PID 和注入的两种所有权场景。 |
| `public_matrix.cj:134–222,290–335,351–366,370–511` | M18/M26/M33；有错/无错 provider 和真 Linux 对照，buffer drain 错误保持原身份且 release 一次，双 facade 终结和 native 释放事件；Linux M18 只断 count/cursor，不把该轮当精确 payload 见证。 |
| `resolver_fault.cj:14–81` | NET-SYSTEM-RESOLVER；stage 期限已至零 lookup、后继本机数值，EPIPE 保留先前 127.0.0.1:754，后续拒绝与原异常身份；非外部 DNS 互操作。 |
| `scope_matrix.cj:15–195,197–265` | M8/M9/M10/M11/M34，Runner-only `m11-seal/m36-reissue`；pthread context、TID 迁移、observer 私有 checkpoint、deadline quiet、下游已提交 seek cache。M11/M36 缺口上表。 |
| `stream_allocation.cj:1–106` | SR-ALLOC/SR-CLOSE-RESERVE；原异常、退原配额、前缀复制及半关重复不误释放重用 fd，allocation refusal 留给普通请求；限定 TCP read/OS write-end 这两个窗口。 |
| `stream_clock.cj:7–96` | SR-CLOCK；TCP/pipe 真读后已用 2 字节、定时前后 quiet、foreign domain 不 invoke、后继字节 `d`；只证受控 ManualClock 交错。 |
| `stream_e2e.cj:203–245,252–345,348–441,453–651,655–845,852–1007,1026–1175,1185–1309` 的入口/断言及结果 | SR-EOF/STOP/COPY/WRITE/HALF/CLOSE/CLOSE-RESERVE/EXIT；真实 TCP/pipe EAGAIN、前缀/EOF、stale/replay 不复制及真申请、半关/完整 close/复用 fd。多项靠 C 事件同 key 顺序支撑；`stream-re-admit` Runner-only，不能代替 SR 的两个 facade 继任案。 |
| `stream_matrix.cj:169–263,432–524,543–614,632–743,779–915` 的断言/入口 | SR-{BIND,OWNER,SURFACE,CONTEXT,SLOT,BUDGET,CLOSE-RESERVE}；脚本 Provider 明确独立 credit vs bytes 的拒绝、同方向与交叉方向、scope/clock/worker 故障保持身份；宿主层不证明真实 socket/pipe I/O，另有 mixed 与原生探针。 |
| `stream_mixed.cj:81–178,182–198,223–256,291–365,372–438,442–535` | SR-MIXED-* / SR-BUDGET-NATIVE；真文件与不同内核端点分开按 fd/载荷/计数，同 host 账的交叉胜序、互不关闭、回滚 flags 和 teardown；分开建两种 mixed 轮而非孤立测后相加，未覆盖两个 stream 种类再加 file 三者同局。 |
| `stream_permits.cj:17–85,88–148` | SR-STOP/SR-RETRY；可重复的 permit 点先后，错误类和哨兵/原数据/晚停止，核对 native attempt 次数；TCP/pipe 受控案，非所有内核 errno。 |
| `stream_protocol.cj:1–76,97–139,152–254,268–311` | SR-UNKNOWN/NOTIFY/LATE-CAUSE/STREAM-ISOLATION；原未知计数持账/未退；真 TCP、pipe 的故障/隔离；原因链顺序限 stream 每代，不外推 file；watchdog 尾窗上文。 |
| `stream_retirement.cj:30–93,101–119,141–210` | SR-AUTHORITY/OBSERVERS；真实 dropped read 的正常/异常 scope 退役、seal 账与原值、第四个 joined，四个 2、observer 停止隔离、下一代 `d`；不替代文件 M11。 |
| `stream_successors.cj:16–70,82–135,142–202,212–293` | SR-COMPLETE-ADMIT/RETRY/EXHAUSTED-SHUTDOWN；每 facade TCP 真短读、OS 真短写及带量取消后立即续发；EAGAIN/EINTR 和控制余量/关闭；不替代文件 M36；仅固定块和长度。 |
| `stream_terminal.cj:16–29,37–81,91–124,135–214` | SR-CLOSE/HALF[-STOP]；真实 release EIO 条件、顶层 stop 和原 cause 有别，abort 两人同对象、重复不再 dispatch、重用 fd/peer 仍开；不是所有 release errno。 |
| `sync_buffered_reader.cj:81–92`（入口关键断言） | Runner；construction/empty 零 read、peek 真实触发并校缓存；其余错误前缀/seek 顺序未深读。 |
| `sync_buffered_writer.cj:97–109,307–310`（入口/比较器） | Runner；空写不向 sink、填满与多一个字节触发策略、最终字节精确比较；其余异常/close 策略未逐个复核。 |
| `sync_memory.cj:6–23`（零容量/快照） | Runner；空容量复制/克隆与返回字节别名检查；其余恢复/增长边界未逐个复核。 |
| `sync_reader_combinators.cj:59–83`（入口关键断言） | Runner；空链 EOF、失败部分字节与下次重试、空读不触发 source；其余 wrapper 极值/故障位置未逐深读。 |

## `consumer/native` 文件账

| 文件：已读关键范围 | 对应判据 → 未证窗口 |
|---|---|
| `config_http_connect.c:1–75` | 应用组打包辅助；`dlsym` 调用真实 connect，独立控制 fd 记录 A/B/off-route 及 app 退出栅栏，协议失败 `_exit(125)`；不把 connect attempt 当成功或 HTTP 签收。 |
| `exit_probe.c:34–56,69–105,108–139,248–257` | exit-lane → SR-EXIT；原生 queued 原代记录校 key/字节及早 ack=Busy，独立阶段 + 总计真实 checks/failures，脚本还验 exit 0；“30”是门槛护栏，不是完整状态空间。 |
| `file_probe_surface.c:27–35,118–184,217–324,370–446` 的入口/见证 | Daily file-probe-surface 独立资格门；真文件读、保留实际 transferred、故障、phantom、恢复分配及 wake/engine 释放；`PROBE PASS` 前缀是无条件的，即使 failures>0 打印，脚本以退出与八条实际 `ok` 防止假 pass，不能单取汇总行。 |
| `foreign_min.cj:1–10` | 仅 foreign fail:139 诊断；纯 pthread FFI 回调返回 17 并读取实际值。不是作用域拒绝用例，无权给 M10 翻绿。 |
| `matrix_probe.c:10–99` | M23 wrapper 先调用原 `request_new`，只在既有 ENOMEM+readAt 拦下一次 storage policy；M25 只拦选 key 的原记录且其他原记录继续，未造结果；单次指令，不证全局内存极限。 |
| `ne12_probe.c:50–210` | M6/NE12；真实半 token、计数 consumed>0 和实际 joined，再用 peer EOF/reset、监听重连失败及 `free` 成功确认；重连失败未核 errno（不是独立证据能排除其他 connect/socket 错）。 |
| `net_receive_error.c:8–20` | NET-UDP `net-decided-errno` 的一次 `recvmsg` 值注入；下一调用走真实 recvmsg；不能外推无注入原生 ECANCELED 来源。 |
| `network_probe.c:197–283,293–319,428–448,525–549,675–700,760–815,895–918,955–987,1065–1088,1165–1195,1276–1301,1416–1546` 的入口、关键断言及完整 v6 路径 | network-kernel → NET-TCP/UDP；真实 IPv4、端口、datagrams、队列/ack 和外来句柄等并有矩阵逐行核。v6 对照可用后库拒绝仍 PASS（上表），地址读回只验首尾（未核中间 14 字节）。 |
| `notify_probe.c:27–40,43–115,119–264,267–374,377–418,439,529,566–568` 的入口/见证 | notify-lane → SR-COMPLETION-BRIDGE/NOTIFY；真桥认证/合流/暂不可写、断连保原记录和复用 fd，失败累计或提前非零；不能用 hint 流量代替 record 顺序，矩阵另查两个 source。 |
| `p1_probe.c:21–57,60–109` | M1/M17/M33 wrapper 的一次么 EINTR/zero-write 及限定 regular-file 真 close 再报 EIO；`close_attempts` 记目标 fd，不能当生产 API 自带 errno 注入证据。 |
| `pipe_probe.c:24–64,91–109,127–149,202–262,348–350` 的关键窗口 | pipe-lane → SR（半关、SIGPIPE、终结预留），实际 `PIPE_BUF`/填满/部分写和 last-writer EOF，释放 fd 复用；限定 Linux OS pipe，不是 managed pipe。 |
| `process_child.c:14–62,63–157,171–246,253–312` 的分支/载荷索引 | 进程场景和 native process probe 的真实子进程：实读写/特定退出、F_SETPIPE_SZ、EAGAIN+capacity 标志、FIFO、继承 fd；子进程独自返回码并非 app/public oracle，父侧须另验。 |
| `process_inheritance.c:107–178,232–260,345–377,426–511` 的关键窗口 | Daily `process-inheritance` 及打包正常 archive；实际 `/proc` fd/标准流、两 supervisor 模式正常 exit 0、signal mask 和原 PID 回收；仅宿主 fixture 配置，不证所有宿主 fd 状态。 |
| `process_observer_child.c:61–145,173–243` 的关键窗口 | `process-{observers,exit-windows,wait-fence}` 实 PID、侧信道标识、单边及双 EOF；子进程退出不能替代父侧 reap 对象身份。 |
| `process_probe.c:83–199,225–337,437–478,493–615,667–898,955–1107,1173–1195` 的门闩/时间/主要断言 | process-native → PROC-ADMIT/ATTACH-STOP/EXIT/REAP[-FAULT]；real spawn/wait/free 包装，full-pipe witness 与 relay 计数联接，故障选择后真实 ECHILD，真实 free 对照 clear-only；总 PASS 前拒任何 park timeout。未逐读所有 C case 的 API 顺序。 |
| `process_retirement_probe.c:23–120,122–181` | process-retirement → PROC-NATIVE-RETIRE；七模式故障点/最后计划/首胜序，实际 initializes/destroys/join 数及未 spawn；顶层对每模式保留 nonzero、matrix 验每模式独立见证。只测列举故障位置。 |
| `process_tool_child.c:15–42,50–104,113–118` | 应用打包夹具；独立 sideband O_EXCL，实 stdin/prefix、真实 pipe flood/exit gate，应用证据判定交另一组。 |
| `process_tool_reap.c:45–118` | 应用打包辅助；原始 spawn/write/waitpid 的实际 PID/status/字节/管 inode、退出 hold 区分 runtime return 和驱动回收；仅目标 interposition 路径和选中 pipe，不单独证明应用合格。 |
| `process_wait_gate.c:38–95,103–227` | Daily process wrapper；真实 waitpid/真实 waitid 原件，指定 PID 一次性 gate、实际消费产生 ECHILD、兄弟可回收和精确 fd 复用；非生产 wait 策略。 |
| `process_wait_probe.c:51–137,146–271` 的入口/关键见证 | process-wait → PROC-REAP/REAP-FAULT；分开退出观察与 wait 正消耗，注入前/后真 ECHILD 及额度/兄弟独立；无 raw-PID 普遍竞争结论。 |
| `resolver_probe.c:93–169,176–203,257–291,341–399,434–522,553–656` 的入口/关键见证 | resolver-kernel → NET-SYSTEM-RESOLVER；实际本机数字/localhost，before-claim 和 effect 后取消、真 lookup 计数、并发 record 身份/退出/断 hint；边界失效分支先记 check 再 early return；不证外网 DNS。 |
| `scope_probe.c:12–36` | M10/M34；`pthread_create` / join 与实际 `gettid`，桥本身不宣称 scope；Cangjie 验 caller rejection 和 owner/thread ID 跨 TID。 |
| `stream_probe.c:23–56,64–110,196–229,307–309` 的入口/主要证据 | stream-lane → SR，有实 socketpair、read/write 结果及空闲 no-prefetch syscall/poll 指标；socketpair 不作为 TCP RST 或 OS pipe 来用。 |
| `tcp_probe.c:25–58,67–116,145–179,191–216,317–319` 的入口/主要证据 | tcp-lane → SR-RST/TCP-LINGER/SIGPIPE 等；真实 IPv4 connected socket、RST 对照、linger/复用 fd，失败累计；非 IPv6 acquire/系统解析。 |

## `consumer/negative` 文件账（每个夹具已全文读取）

| 文件 | 实际 gate 判据 → 未证窗口 |
|---|---|
| `budget.cj:1–21` | D → M14/M21/SR-SURFACE；immutable nativeBytes、ProviderHost 无 `admit`、两个 constructor 诊断（额外含 `CallContext`），无需运行；不证明 ABI/其他可能的构造签名。 |
| `linux_probe_surface.cj:1–38` | K；两个旧 `probe:` 名称诊断、四 identifier 和单个缺成员，各实际调用；无全部 Linux exit/stream qualification 名称的同源正反 inventory 检查。 |
| `network_qualification_surface.cj:1–39` | D 同源码资格正编，K 正常 CJO 针对 endpoint、staging、hint、handoff 每个符号实际负编；仅 declared/source API，不宣称隐私或 ABI。 |
| `network_registry_surface.cj:1–32` | D 正编/K 负编且和 overlay 所有 `public func` 名匹配，真实不同 registry/hint/park/stage 调用；只证明符号不可见与参数夹具有效。 |
| `pipe_factory_clock.cj:1–12` | D；对既有 Async、Direct 工厂的 `clock:` 调用，聚合验两个 unknown/extra 及源行；严格绑定诊断到文件/行与退出类型仍有缺口，非已删除入口。 |
| `probe_surface.cj:1–34` | D → P0-02；两种类型、四类构造注入，聚合验 4 个 extra；矩阵对 `CompletionStorage`/`storage:` 有具体见证。后续未覆盖的新注入名不是这六个失败能排除的。 |
| `process_module_surface.cj:1–13` | K；真实外部引用 `StreamRelease`／`connectLinuxWake` 均 undeclared；无其他内部符号/ABI 断言。 |
| `process_not_selected.cj:1–7` | K 默认产品 CJO；`LinuxProcessEngine` undeclared，selected 正常 consumer 另验证，和未链接符号是两种门槛。 |
| `process_qualification_surface.cj:1–8` | K 只验 `armProcessQualification`/`parkProcessWakeFailure` 两个哨兵，尚未像网络两负夹那样逐个验证所有资格新增 public func。 |
| `qualification_surface.cj:1–11` | K 断言普通 IO CJO 两个 ledger/calls helper undeclared；不证明该 overlay 所有 public helper 都缺失。 |
| `stream_surface.cj:1–20` | D → SR-SURFACE；两 facade 各五个明确 member 不存在，非假参数；只证五种 file-only 操作和当前 SDK 的源级面。 |

## `consumer/qualification` 文件账

| 文件：已读关键范围 | 实际注入／观测 → 未证窗口 |
|---|---|
| `linux_exit.cj:1–170,180–253,266–309` 的 hook/oracle | 覆盖 `linux/src/exit_qualification.cj`；native callback 取真实 queue/barrier，startup/authority 同对象注入，stream 独立和 mixed teardown 的相位；全局 fixture 状态不是多引擎归属证明，SR-UNKNOWN 最终采样后窗口见上。 |
| `m23_completion_storage.cj:1–75` | 覆盖 `core/src/io/completion_storage.cj`；`prepare` 在 armed 时抛同一政策拒绝；发布后的 ledger 读真实 ProviderEngine 注册闭包，计数不是 hardcoded；全局最后注册 host 的观测，不能外推跨 host；不能声称真分配器故障。 |
| `network_qualification.cj:24–126,145–251,287–425,432–591` 的主要 hook/oracle | 覆盖 `linux/src/net/network_qualification.cj`；stage/hint/handoff gate、真实 acquire 前后、registry 的锁内实参，refusal 样本在本代回滚点；保证在受控隔离 scenario，不能用全局 census 当多引擎/代凭据。网络正/负 fixture 互证符号面。 |
| `probe_qualification.cj:48–158,169–325,331–458` 的 hook/入口 | 覆盖 `linux/src/probe_qualification.cj`；独立资格工厂，实际 ol_stream_submit＋记录键，native/managed 每 phase 区分 gate/timeout，出错仍走原实现。历史事件或 synthetic record 只为验证拒绝，非真实通过记录；普通 API 不因测试加注入参数。 |
| `process_qualification.cj:52–103,122–172,192–267,304–322,330–460` 的 hook/入口 | 覆盖 `linux/src/process_qualification.cj`；依真实原 fd/计数与 rollback/commit/follower 拦截，保原异常；`checkProcessChildrenAllocation` 是事前政策失败而非运行时 allocator 崩溃，hooks 不证生产符号全隐藏（K 仅两个源级哨兵）。 |
