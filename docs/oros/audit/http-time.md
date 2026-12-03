# P0–P3：HTTP、时钟、并发、测试支持独立静态审查

基线 `9e62e2ab5e67e83ae3db9335ee2a92402130d763`。结论：**不能以现有证据签收 TEST-SUPPORT、CONC-SCOPE/PIPELINE、HTTP 所有权/进度/语法或 P3 应用 preflight**。这里的反例是由控制流推出的公共调用，不是声称实测。未编译、未运行用例、未改仓库；历史 E 编号只用于定位断言。未扩展 TLS、升级协议或 P4。

## 逐文件覆盖

以下 17 个归属文件均逐行读完，共 8,385 行。范围是基线范围，无未读后缀。

|文件（`core/src/` 前缀）|读至|检查的不变量、断言和界限|
|---|---:|---|
|`http/model.cj`|323|方法 token、状态码、头名大小写、值控制字符、不可变副本、字段与总限额、禁止 trailer 字段。`HttpHeaders` 按规范化的整行（含 CRLF）记长度；与 trailer 编码不一致，见 H8。|
|`http/framing.cj`|237|逐值解析 CL、重复/冲突、TE+CL、响应优先级、HEAD/CONNECT/1xx/204/304、无长度直至关闭。全空白 TE 列表元素的边界见 H7。|
|`http/head_parser.cj`|799|分片、CRLF/裸 LF、预算、start line/Host、4 种 target form、IPv6/端口、失败封闭；origin-form 未使用公共 URL 组件语法，IPv4 在拒绝前做无界十进制累乘，见 H6。|
|`http/head_parser_test.cj`|487|逐切分、剩余字节、Host 等价、语法/限额、framing precedence。现有拒绝数组没有普通非法 pchar、过长数值组或全 OWS 的 coding。|
|`http/chunked.cj`|433|增量行、chunk size 溢出、扩展、正文/零块/trailer 边界、finish、终态、复制给调用方；trailer 行限制不能自往返，quoted-pair 字节集合过宽，见 H8。|
|`http/chunked_test.cj`|228|分片重组、错误分类、正文/行/计数、编码和剩余视图快照；缺恰好边界与少 1 的同配置 encode→decode。|
|`http/body_reader.cj`|486|固定/分块/关闭定界、原预读、暂存、调用级 `transferred`、累计 `bodyBytesRead`、超限单字节探测、重用判定。已解码但未向调用者交付的数据提前变成 complete/reusable；探测错误和 nativeStatus 见 H2/H3。|
|`http/body_reader_test.cj`|588|EOF、短读、停止、超限、转义 framing 与原 cause 均有行为断言；原 `FaultingReader` 只造 status=0，覆盖不到状态丢失；没有探测下层先写后错、分块一次解完但调用者只读一字节。|
|`http/connection.cj`|1,840|URL/authority 与路由→装配→会话→消息/池复用，GET/HEAD/CONNECT、请求/响应 framing、一次性与可重开正文、重定向、预检、读写/关闭异常、借用/拥有。H1–H7、H9；写头/读头/正文分层不能共用原始传输计数。|
|`http/connection_test.cj`|1,351|路由/无拨号、request-target、双工、真实 ProviderEngine 的部分路径、重定向、停止域、池单占、头/体错误、已关闭再 release。`release` 后实际结果不等价于提前读取 `isReusable`；基线无装配后分配失败、final 1xx、借用释放后读、opener 重入。|
|`time/clock.cj`|132|时钟按引用域比较/相减，系统共享域；定时等待、认领与取消等待分开。未发现自该文件单独构成的阻断；不把 `examples/time` 的手写时钟等同 `ManualClock`。|
|`concurrent/scope.cj`|365|停止源/订阅、回调锁外执行与 claim/quiet、线程上下文安装摘除、登记归还与退役、原异常、Limiter/Permit。预取消登记后分配失败、分配 Permit 后才能占额的顺序见 C1/C2。|
|`concurrent/scope_test.cj`|37|测试注入 Error 并比较原对象/等待退出；故障点在订阅之前，不能证明订阅同步调用 onStop 之后的失败原子性。|
|`concurrent/channel.cj`|86|硬容量、两侧 wait/notifyAll、trySend、关闭后先 FIFO 排空再 End、关闭唤醒。未找到公开语义要求 send 等待自动由 scope 唤醒；`ArrayList.remove(at:0)` 使积压排空最坏 O(n²)，见 A1。|
|`testing/manual_clock.cj`|118|双时钟域、显式起点、立即/未来唤醒、取消与正在执行的等待、deadline 先后和 pending；见 T1/T2。|
|`testing/scripted.cj`|222|短传输、peek/consume/readByte/read 混用、待报错误、写端接受量和 failAt；读夹具不能证明其对外宣称的真实前缀，见 T3。|
|`testing/scripted_retirement.cj`|653|attach/offer/委托/停止/封存/原权威退役/宿主退出，正向检查容量、未归还不发布、推进世代；`Delegating` 可见性与 attach 分配交接见 T4。|

**应用和外部断言也已读完**：`examples/http_core/{cjpm.toml,src/main.cj}`（25 行模型演示）；`examples/http_loopback/{cjpm.toml,src/main.cj}`（536 行，实际 TCP、服务和客户端两方向、状态与日志）；`examples/config_http/{cjpm.toml,src/main.cj,src/settings.cj}`（157/60 行，配置、退出优先级、预算/释放、有限正文）；`consumer/{http_interop.py,config_http_interop.py,native/config_http_connect.c}`（外部 HTTP 对端、收取 OS 退出码/比对数据/实际 connect 和 close，不根据应用自报代替）。`examples/{concurrent,time}/src/main.cj`、`examples/testing/src/{main,retirement}.cj`、`consumer/src/scope_matrix.cj` 全读，以区分真正的黑盒断言和仅流程经过。C 观察器只作测试进程内 interpose，不是 `oros.http` 的生产 FFI。应用输入/URL 由 PureData 联审，Linux socket 所有权和真实 FFI、ProviderEngine 内部、全仓打包由各自分区签收；这里没有将其未读部分算归属覆盖。

## 公共入口→状态所有者→外部结果

* `settingsFrom`→`oros.toml` 两来源、`oros.config` 按键优先级→`HttpOrigin.parse`/`withTarget`→`HttpRoute`→`CountingDialer.connect`→`TcpConnection.streams.direct`→HTTP→响应流→`withCleanup`→进程状态。`APP-SOURCES/BODY/TRUNCATED/CLOSE` 确有独立对端字节/退出状态断言；`APP-PREFLIGHT` 仍缺非法 target 组件。采用 PureData 提供的 `oros.url.validatePathAndQuery`，HTTP 只承担以 `/` 开头及方法/形式/错误分类；应用夹具由 PureData 修改，不重复做通用 URL 语法。
* `HttpClient.request`→route.assemble（完成时所有权已移交）→`HttpClientConnection`/`Http1MessageChannel`（scratch、余头、在途标记）→`Http1BodyReader`（逻辑消费量）→`Http1Response.release`→池或 `DirectResource.abort/close`。签收须同时观测路由次数、终态次数、解码后真实交付字节、原 cause/nativeStatus，而非只看 return code。
* `Http1ServerConnection.nextRequest`→current 请求+body→`sendResponse`→final wire / reusability / 终态。`examples/http_loopback` 把 typed parse/framing 异常归入单连接错误，意外普通异常不会走相同隔离路径。独立 Python 互操作证明若干实际示例，不能覆盖下列正常 API 序列。
* `spawnScoped`→任务上下文/TLS→`registerRetirement`→`CancellationState` 的订阅与 Scope 账本→`retired`（先回调静默）→`await` 返回原结果；`Channel` 和 `Limiter` 自有 monitor，退出不自动关闭二者。`SystemClock/ManualClock.scheduleWake`→WakeToken claim→停止意图→原权威退役；精确 clock-domain 在调用层拒绝，不能计为文件/TCP 全部路径的实测。
* `ScriptedRetirementBinding`→公开 `ProviderEngine`→带资格的 admitted invocation→授权停止/borrowed bytes/封存→原 authority return→同槽 quota/observer/scope。已有 `examples/testing/src/retirement.cj` 断言停止、封存、额度、退出分离；不能替代 T4 过渡状态、ScriptedReader 真实前缀或 ManualClock 取消测试。

## 缺陷和可判定验收（均静态确证；没有执行）

**H1 高，已取得的 owned duplex 泄漏，及错误关闭吞掉释放能力。** `core/src/http/connection.cj:673–679,1519–1524,1593–1605`：`HttpClient(route,readSize:0).request(正常 URL,GET)` 先 assemble，随后会话构造拒绝，缓存和回滚都无该 duplex；合法正数遇 scratch 分配失败同理。最低修复：构造客户端时拒非正数，所有权转移后在连接构造 Exception/Error 时对新 duplex 一次 best-effort abort，保留原错误和旧池。`:1430–1436,1795–1799` 均先置 closed 再调用下层 close；真实 provider `core/src/io/engine.cj:1232–1235` 先验 deadline。正常传入其他时钟的 deadline，底层仍开，上层已关；再用正确 deadline 关闭将无效。修复先验域再碰状态；断言错域无终结、随后正确 close 一次。`:1775–1792` 正常 `Connection: close` 的成功分支也走 `terminateBestEffort`，吞掉真正 close 失败；无先行错误时必须交付原 Exception/Error，有先行写错才屏蔽次生异常。

**H2 高，正文“已解码”冒充“已消费”，可错误回池。** `body_reader.cj:149–157,172–176,418–432`、`connection.cj:1400–1428,1484–1500,1758–1776`。一个完整 chunk+尾行可在一次填充解出 `abc`，调用者只读 1 字节，尚留 `bc`，`response.release()` 却 Reusable。按 wirestack-interfaces:36，应仅当 wire 边界和向调用者交付都完成才允许回池；提前释放 Owned 应终结，Borrowed 不关闭。固定长度与完全读完的分块控制分别保持可复用；若已 close/abort，响应自己的 `isReusable` 在 release 之前也必须 false，而不是只有 release 返回 Discarded。

**H3 高，HTTP progress/nativeStatus 跨层错位。** `connection.cj:802–808,819–851,910–920,1026–1029`、`body_reader.cj:353–365,456–484`，规范 wirestack-interfaces:38。读响应头下层向 scratch 填了 2 字节后错；调用者尚未收到正文，却得 transferred=2。短写部分头后零写，WriteZero 的 transferred 是头长度。请求正文来源先在 scratch 写入 2 字节后错，此 2 字节根本没送 writer，却加到“已发送”前缀。关闭定界正文恰到限，再 probe 时下层写 1 字节后错，调用者目的数组未变，却报 1。chunked error 新建带 message 的 IOException 使底层非零 nativeStatus 变 0（见 io/contracts.cj:44–58）。修复在每个容量/单位边界重映进度、保留原 kind、status 和 cause；测试同时查底层 raw count、caller buffer / wire bytes、`bodyBytesRead` 和原 nativeStatus。

**H4 高，期中响应错误结束请求。** `connection.cj:1116–1134,1370–1379,1730–1777`。服务端正常收到 GET 再 `sendResponse(103)`，返回终结性 release 并清空 current，随后发送真正 200 失败；客户端会正常等待非 1xx，双方状态分歧。101 也不应在当前仅 HTTP/1.1、不支持协议升级的表面伪成功。保守边界：`sendResponse` 明确只接最终状态，1xx 在输出前拒绝、保留 current，101 为 UnsupportedUpgrade；若需实际发送 interim，需独立非终结 API，而不能称为 Reusable。本次不引入升级协议。判定：拒绝后 wire 没有 1xx 且可在同一 request 写且仅写一个正常 final。

**H5 高，Borrowed 释放后保留读能力；opener 可重入。** `connection.cj:1336–1366,1399–1444,1488–1500,1730–1762,1780–1808`、`body_reader.cj:190–217`。取得 response.body、未读完 release（Borrowed），旧 body 仍能从已经归还给外部所有人的 reader 取字节；同理服务端提前 sendResponse 后的旧 request.body。不是“应该帮调用者关掉借用流”；应撤销自身读取，后续非空操作 Closed(0)，真实 borrowed 资源仍可供原所有者读取。另，`Http1MessageBody` opener 是任意普通函数；客户端在 `inFlight=true` 之前执行，服务端在清 current 之前执行，回调可同步再次发起同连接交换（不需多线程），越过本有的单在途检查。应先 claim 交换，纯构造/打开失败时恢复、不动 wire，对外部 opener 不持 monitor。验收：同一 opener 内第二次 send 必须立即 typed 拒绝，外层仅有一个请求/最终响应，且后续正常交换可用。跨线程并发的保证需另外明定；不能把单线程重入缺陷误称为已证并发安全。

**H6 高，origin-form / 数值 host 的拒绝类型及两入口不一致。** `connection.cj:215–217,243–282,297–319`、`head_parser.cj:406–435,554–605`。正常调用 `HttpOrigin.parse(有效 origin).withTarget("/a[")` 和请求头解析器均接受 path 不允许的裸 `[`；症结是自写字符黑名单，并非应用没有再验证。HTTP form 保留 `/` 约束，组件语法用 `oros.url` 的唯一实现；错必映成 `InvalidOrigin`/`InvalidRequestTarget`，配置失败前零 dial/accept。`validateIpv4LiteralOr` 在检查每段最多 3 位前做乘 10，较长的纯数标签可能先算术溢出，不是预期 typed parse error；带尾点的四段数字又被当成纯 IPv4。这是公开 parser 对普通非法地址文本的分类，不提供网络攻击复现。客户端 origin 的“数字 host 必须真实地址”注释与 `IPAddress.tryParse` 失败即回退任意 DNS 标签不符，例如 `999.0.0.1`；应复用 HTTP authority 规则而非再写 DNS/IPv4 校验；验收两入口分别给约定的 typed 错误，合法文档 IPv4/括号 IPv6 持续通过。

**H7 中，TE 空白列表项以错误异常退出。** `framing.cj:157–173`：`trimOwsStart`、`trimOwsEnd` 都由原 span 计算，只有 OWS 的项可 left>right，`left == right` 检查漏失，随后负长度 slice/array；调用 `resolveRequestFraming` 传多个元素中间只有空格的 TE，期望 `AmbiguousTransferEncoding`，不应抛数组异常。以 left 作为 trimEnd 下界；加入中间空白与全空白两例。

**H8 中，chunk/trailer 边界实现分歧。** `chunked.cj:200–218,298–305`；同一 limits，`X: aa` 含 CRLF 共 7 字节，编码按 5 判断而解码 `HttpHeaders` 按 7 判断。两端必须采用同一公开 header model 规则：上限 7 自往返，上限 6 拒绝。该文件 quoted-pair 分支（`:337–345`）允许在反斜杠后出现非 HTAB、SP、VCHAR、obs-text 的控制值；改为和 quoted-pair 正规集合一致。测试本地 codec 的合法 HTAB 和普通被转义字符及一个无效控制，invalid extension 分类准确。

**C1 高，登记失败可已发送 onStop。** `concurrent/scope.cj:147–165`：对已 requestCancel 的当前作用域再 register，`subscribe` 可以同步调用 `onStop`；随后才分配 `RetirementRegistration`，一旦失败（如 OOM）catch 只偿还 remaining，不能撤回 callback。违反 foundations:312–314。先预建返回凭据和可能失败的分配后再将回调置为可交付，保留失败回滚。用已取消 scope 在最后分配点注入同一 Error，原对象、onStop=0、退出不挂；移除故障后注册，应先调一次再返回。

**C2 高，Limiter 分配失败丢额度。** `concurrent/scope.cj:308–326`：在两入口均 `inUse++` 后 `Permit(this)`，分配拒绝不返回 permit 却永久减少 available，容量 1 可使下一 acquire 完全停滞。先在同一锁内成功建 permit 后再 ++；两入口分别注入分配拒绝后验证额度恰等原值且一次正常获取/归还恢复。

**T1/T2 中，手工时钟公开入口不成立、取消不摘队。** `testing/manual_clock.cj:17,23–27`：`ManualClock(existing.now())` 比较刚 new 且从未暴露的 domain，恒抛；明确定义“起始原始读数+新域”或让显式域成为该实例域，配合单独 foreign deadline 测试。`:40–47,55–77,107–112`：取消远期闹钟后 `pending` 仍 1，若未来不推进到 D，clock 永久留强引用；一次跨越多个截止会按登记而非先到期顺序触发。正常 API 验收：取消后当下 pending=0、后面无回调；逆序登记两个不同绝对时刻并一次 advance，应按到期先后，等时刻保持 FIFO。真实运行中已领取回调的 cancel 仍等它退出。

**T3 高，ScriptedReader 暴露虚假 EOF/虚假失败进度。** `testing/scripted.cj:68–74,94–104,117–121,136–166`。新建 `Emit([0x41])` 的 peek 返回空；混合两个 Emit 后 `read` 恰好填满，再 `readByte` 遇 Fail，残留上一调用标志令其返回 None 而非错误；正数 `Fail(kind,n)` 不向任何数组交付却报告 n（负数也未拒绝）。违反同步接口 §3.12、3.15、3.16。peek/byte/read 使用统一填充状态，实前缀先交付、错误只在下一非空入口以 0 报、原 count 留 cause；不按任意大 n 分配数组。黑盒分别核对初次非空 peek 不前移、跨入口 consume、实际字节、下一异常及一次性 EOF，见定向补丁。

**T4 中，测试退役过渡与 attach 失败不原子。** `testing/scripted_retirement.cj:248–257,298–309,508–525`：`awaitStage(Delegating)` 可在状态变化前已 wait；写入 Delegating 后不 notify 即进入可阻塞的 beforeDelegate。若控制方等待该状态才放开栅栏，则双方都等，对应确定性夹具的正常用法。状态写入后锁内 notifyAll；测试让观察者在进入阶段前确已等待（不靠 sleep）再连接两个方向栅栏。`attach` 设置 host/Attached 后才 `ScriptedRetirementAdapter(host,this)`，失败不能重新 attach；先准备适配器后再提交状态，注入构造 Error 后可重试同一实例。

## 证据强弱与未决边界

* A1 Channel FIFO 头删数组为 O(n)，积压 n 个连续 receive 为 O(n²)；`channel.cj:31–70` 锁内搬移影响生产者延迟。没有现行每步 O(1) 的规范文字，因此是可维护/伸缩性风险，不冒充功能阻断。可以用环缓或队列；`examples/concurrent` 的阻塞 send 测试未明确钉住已停在 wait 的时刻，不能拿作正在等待时一定被 close 唤醒的确定性证明。
* `Http1Response` 不存起始 request IOOptions。调用者对 body.read/release 留空时默认新 IOOptions，不能自动继承已超时 token/deadline；示例显式在正文循环传原预算，现有测试仅证明“显式传给 body 的预算被尊重”。约束文字 wirestack-interfaces:36/38 对重试/重定向明确，对独立 public body.read 是否可重设应在发布前固定。若要求单一交换预算，需要保留发起预算并与单次调用只取更紧约束；不单以猜测新增跨 scope/token 合成 API。
* `Channel` 无取消等待、scope 无普通 spawn 自动继承、TLS/HTTP2、不支持 WebSocket 隧道、native file M1–M36 和 TCP/pipe 资格独立，均按当前合同边界；不列作缺陷，不用历史 pass 換结论。APP-CLOSE 的 cleanup/scope 和 HTTP `isReusable` 是不同断言，不能互相替代。
* 预定义 UTF-8/ASCII 类型、进度 Int64 和 `chunked.cj` 的短期 `unsafe { text.rawData() }` 是本分区实际低层检查；未引入 fd、provider 内部 ABI 或假证据。`head_parser` 与 `Http1BodyReader` 是有界按限额推进，但 chunk 每次 feed 复制数据/余量、`HttpHeaders` 生成归一模型；未测量不得宣称吞吐。发布规程、产物及治理（包括现有 E 号）只按上述 tracing 定位，最终重新资格需主代理同源定向运行。本分区没有任何绿色实测声明。
