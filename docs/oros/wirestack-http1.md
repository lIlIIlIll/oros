# Wirestack → Oros：HTTP/1.1 扩展能力切片

本页记录 `HttpExtensions` 切片的**设计**、**逐文件来源映射**与**尚未解决项**。它与 [首批准入](wirestack-intake.md#首批纯协议源文件准入) 同样绑定固定树 `d496a242fec98cc3271f8f71b5a79a3aba60feea`，只覆盖 Cookie/PSL、代理纯策略、multipart、WebSocket 握手与帧、以及文件服务处理器。这是**待审候选**：不替代独立评审结论，也不构成发布资格。审查范围见[接口与链接设计](wirestack-interfaces.md)与 [D-011](../../DECISIONS.md#d-011采用-wirestack-实现由-oros-交付网络包组)。

未改动既有连接接口：`HttpOrigin`、`HttpDuplex`、`HttpConnectionAssembly`、`HttpClient`、`Http1ServerConnection` 的签名与行为保持原样；本切片只新增同包文件。

## 1. 设计边界

| 能力 | 目标文件 | 关键决定 |
| --- | --- | --- |
| Cookie jar + PSL | `src/core/src/http/cookie.cj`、`public_suffix.cj`、`public_suffix_data.cj` | 以既有 `HttpOrigin` 为 origin 类型；jar 不做 I/O，故删除 Wirestack 中从未读取的 `OperationContext` 参数；PSL 独立成 MPL 文件对，与 Apache-2.0 自有文件分离 |
| 代理策略与 CONNECT 装配 | `src/core/src/http/proxy.cj` | endpoint 用 host 拼写或 `std.net.IPAddress`；解析归网络装配层。`authorization` 仅以 `None` 表示无凭据；钩子异常或非法头在获取连接前终止请求 |
| multipart | `src/core/src/http/multipart.cj` | 部体是既有 `Http1MessageBody`，源是 `oros.io.DirectReader`；增量编码器实现 `DirectReader`，解码器把调用方 `IOOptions` 逐次下传 |
| WebSocket | `src/core/src/http/websocket.cj` | 传输是既有 `HttpDuplex`；随机与 SHA-1 来自注入的 `WebSocketCrypto`，包内不含任何密码算法；无 HTTP/2 extended CONNECT；upgrade 时把预读前缀交给会话且只交付一次 |
| ws/wss URL | `src/core/src/http/websocket_url.cj` | 只做 `ws→http`/`wss→https` 投影，其余交既有 `HttpOrigin` 校验；保留原始 authority 拼写，不做折叠 |
| 101 升级 / CONNECT 隧道 | `src/core/src/http/http_upgrade.cj` + `connection.cj` 的 ServerConnection 段 | 成功响应完整写出后才原子 detached；预读取自请求 body reader 的 remainder；detached 后 HTTP 入口全部拒绝、旧 owner 不再终止 duplex |
| 文件服务 | `src/core/src/http/file_service.cj` | 经注入的 `HttpFileRoot` 访问存储；HTTP 核心不含 FFI、不链接任何原生归档 |
| 可选原生制品 | `src/platforms/linux/http_crypto/`（`oros_linux_http_crypto`）、`src/platforms/linux/http_files/`（`oros_linux_http_files`） | 各自独立 CJPM 模块 + 独立 archive + 独立构建脚本；默认 `oros`/`oros_linux` 构建不含它们 |

链接规则：`oros.http` 不 `import` 上述两个 Linux 模块。`liboros_http_crypto_native.a` 需要 `libcrypto`，该依赖只写在它自己的输出目录（`link-options.txt`），不进入常规流。WebSocket 会话在没有 provider 时以 `CryptoFailure` 失败，不降级为弱随机或伪造摘要。

## 2. 逐文件映射与断言保留

上游路径均相对固定树。表中「保留」表示逐条断言移植，「改动」列明唯一的语义替换。

### 2.1 Cookie / PSL

| Wirestack 源 | Oros 目标 | 保留的断言 | 改动 |
| --- | --- | --- | --- |
| `src/http/cookie.cj` | `src/core/src/http/cookie.cj` | 名称/值/域/路径/属性字节上限；`Set-Cookie` 序列化；host-only 与 Domain 的 DNS 边界；PSL 普通/通配/例外；Default-Path 与 `/a`、`/a/b`、`/ab` 路径边界；Max-Age 优先与非正值删除；Secure 在明文下既不发送也不可写入/覆盖；容量与替换顺序（长路径优先、同长按创建序）；`remove`/`removeCookies`/`clear`/`snapshot` | origin 由 `HttpUrl` 改为 `HttpOrigin`；去掉未使用的 `OperationContext`；PSL 调用改到同包 `cookieDomainCrossesPublicSuffix` |
| `src/internal/http_model/public_suffix.cj` | `src/core/src/http/public_suffix.cj` | 例外规则优先、更长后缀优先、无匹配时隐式 `*`、按字节二分查找 | 包名；表文件分离 |
| `src/internal/http_model/public_suffix_data.cj` | `src/core/src/http/public_suffix_data.cj` | 生成表内容逐字节相同（仅 `package` 行不同） | 由本地生成器产出 |
| `src/http/cookie_test.cj` | `src/core/src/http/cookie_test.cj` | 12 个用例全部保留，含 `M8005_FUZZ target=set-cookie` 变异语料 | URL 类型替换；夹具辅助函数加 `@When[test]` |
| — | `third_party/public_suffix/{public_suffix_list.dat,source.json,generate.py,LICENSE.MPL-2.0}` | 快照字节与上游一致（SHA-256 `4b673689…`） | 生成器输出路径改为 `../../core/src/http/public_suffix_data.cj`，`package` 改为 `oros.http`；`source.json.generated` 同步。离线 `generate.py --check` 通过 |

PSL 许可：数据与生成表保持 MPL-2.0 单文件归属，不与 Apache-2.0 自有文件混写；随分发保留快照、`source.json`、生成器与许可全文。构建与运行都不下载列表。

### 2.2 代理

| Wirestack 源 | Oros 目标 | 保留的断言 | 改动 |
| --- | --- | --- | --- |
| `src/http/proxy.cj` | `src/core/src/http/proxy.cj` | NO_PROXY 的 DNS 边界与可选端口；类型化 IP 精确匹配；`*` 显式通配；endpoint 身份串；`routeFor` 不调用授权钩子；非法模式与零端口拒绝 | `HttpUrl`→`HttpOrigin`；`IpAddress`/`HostName`→`std.net.IPAddress`/`String`；移除 `resolver` 成员；`authorization` 不再接收 context |
| `src/http/proxy_test.cj` | `src/core/src/http/proxy_test.cj` | 5 个用例全部保留 | 去掉 `StaticResolver` 夹具；新增 1 个用例覆盖字面量端点名拒绝、钩子异常传播和非法头拒绝 |

范围声明：不读环境变量、PAC、WPAD。客户端装配层负责拨号，`assembleHttpProxyTunnel` 在已取得的连接上完成 CONNECT 握手。

### 2.3 multipart

| Wirestack 源 | Oros 目标 | 保留的断言 | 改动 |
| --- | --- | --- | --- |
| `src/http/multipart.cj` | `src/core/src/http/multipart.cj` | 边界/元数据文法；增量编码的精确字节；每 part 逐次打开；KMP 边界搜索与回退一字节；单活跃 part（提前 `next` 得 `ActivePart`）；`close` 只丢弃当前 part；各级字节上限在流中检查；失败关闭自有源 | `RequestBody`/`HttpBodyStream`/`ResponseBody`→`Http1MessageBody`/`DirectReader`；`OperationContext`→`IOOptions`；源长度由调用方单独传入；关闭借用源仅在其实现 `DirectResource` 时进行 |
| `src/http/multipart_test.cj` | `src/core/src/http/multipart_test.cj` | 8 个用例全部保留，含 chunk-independent 变异语料与限额语料 | 夹具改为 `DirectReader & DirectResource`；`M8005` 断言同等保留 |

**流式证据边界**：本包只证明「未攒整包」——测试用远小于缓冲区的读取粒度（1/2/5/7 字节）验证跨块边界与单活跃 part。它不构成内存曲线测量；曲线证据需另行取证。

### 2.4 WebSocket

| Wirestack 源 | Oros 目标 | 保留的断言 | 改动 |
| --- | --- | --- | --- |
| `src/http/websocket.cj` | `src/core/src/http/websocket.cj` | 角色掩码方向；RSV 拒绝；控制帧 final/125 上限；非规范长度编码拒绝；分片推进与跨帧 UTF-8；关闭状态文法与回显；`1010` 服务端禁令；自动 Pong；payload 所有权；单读单写各一等待位；失败关闭 | `DuplexTransport`→`HttpDuplex`；TLS engine 的随机/SHA-1→注入 `WebSocketCrypto`；`OperationContext`→`IOOptions`；`Monitor`→`Mutex`/`Condition`；移除 HTTP/2 CONNECT 分支 |
| `src/http/websocket_handshake.cj` | 并入 `src/core/src/http/websocket.cj` | 受管握手头拒绝；重复/过多子协议；accept 校验；扩展拒绝；未提出子协议被选中拒绝 | 只做 HTTP/1.1；拒绝时中止 duplex 并报 `HandshakeFailed` |
| `src/http/upgrade.cj` | 同上（`connectWebSocket`） | 101 状态、可读拒绝响应 | Wirestack 的 `HttpUpgradedConnection` 换成 `WebSocketSession`；**不冒充**通用 HTTP upgrade 入口 |
| `src/http/websocket_url.cj` | 未迁移 | — | 见 §4：WebSocket URL 需要独立的 ws/wss 解析入口，本次未建 |
| `src/http/websocket_test.cj` | `src/core/src/http/websocket_test.cj` | 分片 UTF-8、自动 Pong、取消不做 I/O、消息上限、角色掩码/非规范长度、无效续帧、优雅关闭、payload 所有权、握手 RFC 向量形状 | `MemoryTransport`→`oros.io.pipeDirect` 对；随机/摘要由夹具 provider 提供 |
| `src/http/websocket_handshake_test.cj` | 同上 | 无效握手响应只清理一次 | HTTP/1.1 路径保留；HTTP/2 extended CONNECT 用例未迁 |
| `src/http/websocket_lifecycle_test.cj` | 未迁移 | — | 依赖 `OperationContext` 的读空闲阶段与 HTTP/2 兄弟流，见 §4 |

证据边界：仓库内测试用确定性 provider 验证帧与握手逻辑；`src/platforms/linux/http_crypto` 的 RFC 向量由独立 C 程序验证（`s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`）。两者都**不**证明真实网络上的升级取证。

### 2.5 文件服务

| Wirestack 源 | Oros 目标 | 保留的断言 | 改动 |
| --- | --- | --- | --- |
| `src/http/file_handler.cj` | `src/core/src/http/file_service.cj` | 下载仅 GET、路径安全（绝对/`..`/反斜杠/控制字节）；上传仅 POST、恰好一个带 filename 的 part、先暂存后发布、拒绝覆盖；`application/octet-stream` + `nosniff`；错误状态映射 | 直连 `http_files` FFI→注入 `HttpFileRoot`；去掉 `OperationContext`，改用 `IOOptions`。**处理器不再返回响应值**：`handle(request) -> Http1ServerResponse` 换成 `sendResponse(connection, request, options:) -> Http1Release`，因为打开的下载流必须有确定归属。`HttpFileReader.content` 收紧为 `HttpFileStream <: DirectReader & DirectResource`；根获取方法与 `commit` 增加 `options!`。帧长度只由连接写入 |
| `src/http/file_handler_test.cj` | `src/core/src/http/file_service_test.cj` | 下载流式交付与声明长度；非 GET 的 405+`Allow`；不安全配置路径拒绝；根拒绝→404；超界→413；上传成功发布字节；被拒上传不产生任何文件；不安全 filename 在暂存前拒绝 | 内存 `HttpFileRoot` 取代原生夹具 |
| `native/http_files/wirestack_http_files.{c,h}` | 下载：`src/platforms/linux/native/ol_file_worker.h`；上传：`src/platforms/linux/oros_linux_http_files/native/oros_http_files.{c,h}` | 实际打开的根、单次查找、原 errno、暂存后不覆盖 | [D-032](../../DECISIONS.md#d-032选配文件下载经单次内核解析限制在已打开根内) 与 D-033：同一 File worker 接纳下载；`openat2` 拒绝链接且无回退，增长不扩展捕获长度。上传从同一根获得租约并在独立暂存后只用 `renameat2(RENAME_NOREPLACE)` 发布；`upload_prepare` 不消费，`upload_publish` 仅成功时消费 |
| — | `src/platforms/linux/oros_linux_http_files/src/http_files.cj`、`src/platforms/linux/src/rooted_upload.cj` | — | 选配门面接收类型化 `LinuxDirectory`。根关闭先封新租约，最后一个现有租约把原终结接回控制队列；对已独立暂存或已经交付的子文件不做连带关闭。删除原同步下载入口与 C ABI |

**帧与归属契约。** 处理器从不在响应里写 `Content-Length`：下载把打开长度放进 `Http1MessageBody`，`201`/`400`/`404`/`405`/`413` 无正文，由 `Http1ServerConnection` 写唯一帧字段。应答走 `sendPrepared`：先按**请求身份**（不是方法或路径）预留待答请求，再把 writer 置为 `PreparingFinal(当前线程)`，使上传首个正文读能拿到同线程 `100 Continue`；获取、发送、退役都在同一个既有 exchange lease 内，退役先于 lease 离开。主失败优先，清理失败只在无其他失败时上报；超界分支也关闭被拒的读流。

**WebSocket 服务端握手。** `acceptWebSocket` 与文件服务共用同一类「单一请求身份事务」：`Http1ServerConnection.negotiateUpgrade` 先按身份认领待答请求，**认领之后**才运行 `decide`；`decide` 在任何字节之前给出 `Switch(protocol, fields)` 或 `Refuse(status, reason, headers, advertised)`，前者按显式选中的协议 token 写 `101` 并 detach，后者走普通最终响应并留在 HTTP。因此外来或过期 head 既不运行摘要／随机数，也不产生针对他人请求的拒绝。所有语法、摘要与子协议检查都在 `decide` 内完成；`101` 之后的会话构造失败会中止已升级 duplex。`Connection` 的每个非空选项与 `Upgrade` 的每个非空成员都按既有 token 文法校验（`Connection: Upgrade, bad name` 是 `400`）（`websocket, bad name` 是 `400`，不是 `101`），列表内大小写不敏感的 `websocket` 被选中，`101` 只写该规范 token 而非回显字段；无空格元素、非 token 元素或重复项的 `Sec-WebSocket-Protocol` 提议、以及不符合 §9.1 语法的 `Sec-WebSocket-Extensions` 提议均为 `400`（合法扩展提议不选中、不写响应字段；`1#extension` 的成员计数按整个提议跨字段计算，`Sec-WebSocket-Extensions: ,` 加 `Sec-WebSocket-Extensions: permessage-deflate` 等价于 `, , permessage-deflate`，但引号值反转义后必须是非空 token）；版本不符的 `426` 由内部拒绝路径写 `Upgrade` 与 `Connection: upgrade`，并在可复用时按 `sendFinal` 语义把解析器预读的后续 HTTP 字节交还通道（一读三请求、末尾 EOF 且无重复消息的回归）。定向用例覆盖：真实待答请求单次 `101` 与 RFC 示例 accept 摘要、外来／过期 head 零字节且摘要调用为零、`version 8` → `426` 且带 `Upgrade`/`Connection`、`POST`／带正文 → `400`、非规范或重复 key → `400`、扩展提议合法时被忽略且不出现扩展响应字段、非法扩展语法 → `400`、`Upgrade: WebSocket` 与列表内 token 可选中、畸形／重复子协议 → `400`、`101` 后构造失败只 abort 一次、未提供的子协议选择抛错且零字节、摘要失败零字节。

**已证明（本切片新增）。** `tests/interop/websocket` 增加 `files-http` 真实回环场景：经 `Http1ServerConnection` 的精确 GET 与单一 `Content-Length`、`nosniff`、可复用释放；`../` 越界、目录目标、缺失目标的逐项拒绝；精确 POST `201` 与磁盘字节一致；同名二次发布会话 `409` 且原字节不变；发布后无 staging 残留。`files` 场景改为根自身暂存创建夹具，并证明符号链接/目录/越界拒绝、冲突不覆盖、中止不出现、原生大小上限。

**服务端独立对端（新增）。** `tests/interop/websocket` 增加 `ws-serve` 纯服务端场景：Oros 只监听并接受，握手与帧全部由独立 Python 客户端写入（`tests/consumer/interop/websocket_server_interop.py`），不再出现 Oros 客户端与 Oros 服务端互测。对端断言 RFC 示例 accept 摘要、选中 `chat`、无扩展响应字段、服务端帧不掩码、文本与二进制回显字节一致、Close 1000 应答后 TCP EOF；`version 8` 得到带 `Upgrade: websocket` 与 `Connection: upgrade` 的 `426`；`Sec-WebSocket-Protocol: "chat"` 得到 `400`。

**W6 行 193／197（新增夹具）。** 独立文件 `src/core/src/http/websocket_wire_conformance_test.cj` 绑定上游同一摘要 `d496a242…`（Apache-2.0，见 `THIRD_PARTY_NOTICES.md`）：行 193 保留「不完整文本分片 + 非法 UTF-8 续帧」在消息边界以 `InvalidPayload`／关闭码 1007 结束，首个分片仍交付、失败帧不交付，且 0 字节与 1 字节读取调度下结论一致；行 197 逐字保留上游 seed 8005、27 个锚点、876 个变异（替换／位翻转／删字节／前缀）、调度 1／2／7／64、帧与消息上限 128、单次读预算与每锚点期望结局，并要求同一 wire 在四种切分下帧轨迹、错误码、关闭码、输出字节与终止动作完全一致、失败关闭只发生一次。语料未扩增；固定装置同时恢复上游边界：输入 ≤192 字节、读尺寸必须为正、读调用 ≤ `wire.size + 8`、输出 ≤256 字节，读／写两侧共享同一终端（退役后读得 EOF、写被拒绝），任何越界先记账再抛错，末尾与 finally 各复核一次，因此即使生产把固定装置异常转成传输失败也不会被吞掉。

**原生路径证据。** [`validate_native.sh`](../../src/platforms/linux/oros_linux_http_files/validate_native.sh) 经真实文件 worker 重验原 [SL](../../evidence/wirestack/wirestack-d032-confined-download-sl/run.txt) 的中间和末端链接拒绝、嵌套二进制精确字节、原 `ENOENT`／`ENOTDIR`、内核不可用与无回退，还验证根路径替换不会改变下载／暂存身份，且根关闭后已独立的上传仍能发布。

**上传所有权。** [`validate_upload_lifecycle.sh`](../../src/platforms/linux/oros_linux_http_files/validate_upload_lifecycle.sh)仅在复制的资格包链接并发探针，保留 [SN](../../evidence/wirestack/wirestack-d011-upload-owner-sn/run.txt) 对 `Busy(0)`、真实不覆盖发布、等待实际清理和成功后不再触碰句柄的断言。选配 ABI 已升至 2；SN 的原封存只证明 ABI 1 对应源码。

**选配下载路径限制。** 构建需支持 `openat2` 的 Linux UAPI 头，运行需 Linux 5.6 或兼容回移植。中间或末端的符号链接均拒绝为 HTTP `400`，真正缺失或非目录前缀为 `404`。路径须满足 Linux 单次查找长度限制；中间目录只要求搜索权限。内核不支持或不能确认从根开始的查找时不回退；原 errno 留在 C ABI，HTTP 层按存储错误处理。

### 2.6 请求正文

上游 `src/http/body_test.cj` 的 43–44 由[九项定向回归](../../evidence/wirestack/wirestack-d011-http-body-rm/run.txt)落实：空正文通过非空目标验证 EOF；UTF-8 的「仓颉」计为 6 字节；一次性正文拒绝第二次认领且不再调用工厂。307／308 另验证线上精确重送和阻止一次性重投。42 仍为候选：调用方先复制可变数组，两个读取器独立推进，但 `bytes(ByteView)` 仍借用原视图，不替调用方建立快照。

**RQ：正文取得快照。** [D-030](../../DECISIONS.md#d-030请求正文可显式取得字节快照)新增 `Http1MessageBody.snapshot`；[18 项定向与外部纯库消费](../../evidence/wirestack/wirestack-d030-http-snapshot-rq/run.txt)验证同一可变范围中快照保持原字节、借用读取新字节，两次打开相互独立。42–44 用该源码重验。`MultipartPart` 的字节数组构造现在兑现已有副本承诺；原基线在两处线缆输出泄漏调用方修改。

45–48 未签收。借用的 `DirectReader` 不承诺在工厂打开时报告长度或让 HTTP 关闭；固定长发送只读声明范围，短输入按实际进度报告。纯字节读取器没有关闭能力。文件重放须用独立拥有的文件句柄，在实际打开后比较初始长度，并退役不匹配的句柄；下载处理器的已运行用例不能替代这些请求正文义务。

## 3. 独立可复跑证据入口

以下命令均可单独复跑，无需整套 `scripts/validate.sh`：

```bash
# 1) PSL 生成表与快照、元数据一致（离线，无需网络）
python3 third_party/public_suffix/generate.py --check

# 2) 本切片的定向协议用例（各自独立过滤）
#
#    并行工作期间工作区可能无法整体编译；把本切片的以下文件叠加到已裁决
#    快照的私有副本后再跑（切勿改动 current-base 原目录）：
#      src/core/src/http/{cookie,cookie_test,public_suffix,public_suffix_data,
#                     proxy,proxy_test,multipart,multipart_test,
#                     websocket,websocket_test,websocket_url,
#                     http_upgrade,http_upgrade_test,file_service,file_service_test}.cj
#      src/core/src/http/connection.cj      # ServerConnection 段的 detached 状态
cd src/core
cjpm test --filter "HttpCookieJarTest"           --no-progress --no-color
cjpm test --filter "HttpProxyPolicyTest"         --no-progress --no-color
cjpm test --filter "MultipartTest"               --no-progress --no-color
cjpm test --filter "WebSocketFramingTest"        --no-progress --no-color
cjpm test --filter "WebSocketHandshakeTest"      --no-progress --no-color
cjpm test --filter "WebSocketUrlProjectionTest"  --no-progress --no-color
cjpm test --filter "Http1TakeoverTest"           --no-progress --no-color
cjpm test --filter "HttpFileHandlerTest"         --no-progress --no-color

# 3) 可选原生制品（各自独立，不进入默认构建）
bash src/platforms/linux/oros_linux_http_crypto/build_native.sh "$TMPDIR/http-crypto"
bash src/platforms/linux/oros_linux_http_files/build_native.sh "$TMPDIR/http-files"
```

从仓库根执行两条原生构建命令。文件选配归档用 `nm` 要求恰好是 ABI 2 头文件的 7 个导出；默认 HTTP 不带该归档，系统 `libcrypto` 仍跟随单独选择的 WebSocket crypto 制品。

### 3.1 本轮实际观察到的结果

| 入口 | 观察 |
| --- | --- |
| `python3 third_party/public_suffix/generate.py --check` | 通过（离线，无网络） |
| `cjpm build`（`src/core/`） | 通过；本切片新文件无警告 |
| `cjpm test --filter HttpCookieJarTest` | 15 通过 / 0 失败（含 `M8005_FUZZ target=set-cookie`） |
| `cjpm test --filter HttpProxyPolicyTest` | 6 通过 / 0 失败 |
| `cjpm test --filter MultipartTest` | 8 通过 / 0 失败（私有基线） |
| `cjpm test --filter WebSocketFramingTest` | 10 通过 / 0 失败（私有基线） |
| `cjpm test --filter WebSocketHandshakeTest` | 5 通过 / 0 失败（私有基线） |
| `cjpm test --filter WebSocketUrlProjectionTest` | 4 通过 / 0 失败（私有基线） |
| `cjpm test --filter Http1TakeoverTest` | 6 通过 / 0 失败（私有基线） |
| `cjpm test --filter HttpFileHandlerTest` | 7 通过 / 0 失败（私有基线） |
| 既有回归 `HttpOriginTest` / `Http1ClientConnectionTest` / `Http1ServerConnectionTest` / `HttpDuplexCapabilityTest` / `HttpReviewRegressionTest` | 3 / 9 / 5 / 1 / 18 通过，0 失败 |
| `bash src/platforms/linux/http_files/build_native.sh` | 构建成功；`nm` 导出恰为头文件 11 个符号 |
| `bash src/platforms/linux/http_crypto/build_native.sh` | 构建成功；独立 C 程序验证 RFC 6455 向量 `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=` 与 RAND 非零输出 |

**复跑基准**：以上结果在私有副本 `$HOME/.cache/agent-tmp/http-ext-verify/base`（取自已裁决快照 `current-base`，只叠加本切片文件）上取得。工作区 `src/core/src` 在并行改动期间无法整体编译测试，因此不以工作区结果为准。

**已修复的夹具缺陷（非生产代码）**：WebSocket 用例原先借用 `oros.io.pipeDirect`，需要 `TaskScope`；客户端用例喂了带掩码的帧；file_service 上传用例的 `\\` 在 quoted 参数中被反转义。三处均为夹具问题。

## 4. 真实未解决项

1. **HTTP/1.1 WebSocket 客户端。** `connectWebSocket(route, url, crypto, …)` 在解析／拨号前拒绝没有 secure assembly 的 `wss`。[明文对端](../../evidence/wirestack/wirestack-d011-close-peers/websocket.txt)与 [TLS 1.2／1.3 对端](../../evidence/wirestack/wirestack-d011-close-peers/https.txt)分别验证升级及关闭。WSS 可显式选择 `oros_awslc.websocket.AwsLcWebSocketCrypto`，与 `HttpsAssembly` 使用同一 AWS-LC 归档。WebSocket Close 后若缺失 TLS `close_notify`、已取消或已到期，关闭保留底层失败。[并发关闭回归](../../evidence/wirestack/wirestack-d011-daily-ar/close-regression.txt)验证收到有效对端 Close 后，由一个调用者收尾；其他握手关闭调用等待同一结果，自己的取消不接管清理。这两条回归使用受控 Direct 双工；不替代真实网络上的并发关闭资格，不覆盖 H2 extended CONNECT 或立即 abort 抢占。
2. **通用 101 升级与 CONNECT 隧道已实现，但只用于握手/隧道移交。** `completeUpgrade`/`completeConnect` 不等于一个自动协议选择器：调用方必须自己判定协议并驱动后续字节。`CONNECT` 的 2xx 之外分支仍走 `sendResponse`（连接留在 HTTP），这条路径没有自动重试或代理语义。
3. **`websocket_lifecycle_test.cj` 未迁。** 其断言依赖 `OperationContext` 的读空闲阶段预算、`NetworkEvent` 计数与 HTTP/2 兄弟流，`oros.http` 目前没有这些概念。当前会话只接受 `IOOptions` 的绝对截止与取消。
4. **文件服务仍在调用线程直调系统调用，未按 Direct/FFI 契约转换。** `openat2`/`openat`/`read`/`write`/`fsync`/`renameat2` 都可能越过 `IOOptions` 预算。下载按 [D-033](../../DECISIONS.md#d-033描述符相对获取使用既有文件-provider-的普通仲裁)迁到原 Linux 文件 worker 上：独立普通命令、先预留关闭记录、在提交前允许停止胜出、直接读的打开长度围栏；`LinuxEngine.openExisting(path)` 重开字符串路径，不能作为根隔离适配器。上传创建、持久化和不覆盖发布另循同一 worker 做定向验证。选配文件 shim 的取证不签收 worker 工作包；核心 HTTP 不强制选配。见[动态依赖对照](../../evidence/wirestack/wirestack-d011-wss-peers/optional-libs.tsv)。
5. **`libcrypto` 为系统 OpenSSL。** 该制品记录的是本机 `pkg-config --cflags libcrypto` 与 `-lcrypto`；OpenSSL 版本、静态链接可行性、分发性与安全审查都未在本切片取证。
6. **PSL 版本随快照固定。** 更新流程是替换 `public_suffix_list.dat` 后运行 `generate.py --update`，本轮只验证了当前快照的 `--check`；没有测试更新流程本身。
7. **multipart 的内存曲线未测量。** §2.3 说明的证据边界仍然有效。
8. **`Monitor` 弃用警告属既有代码。** 本切片新文件使用 `Mutex`/`Condition`；`connection.cj` 等既有文件的弃用警告未在本切片处理。

## 5. 许可与归属

| 材料 | 许可 | 处理 |
| --- | --- | --- |
| 上述 `.cj` 源与 Linux `.c/.h`/构建脚本（Oros 自有新增部分） | Apache-2.0 | 文件头标注上游来源与改动范围；随分发保留根 `LICENSE` 和 `THIRD_PARTY_NOTICES.md` |
| `public_suffix_list.dat`、`source.json`、`generate.py`、`LICENSE.MPL-2.0`、`public_suffix_data.cj` | MPL-2.0 | 独立文件，不与 Apache-2.0 文件混写；分发时提供快照、元数据、生成器与完整 MPL 声明 |
| OpenSSL `libcrypto`（运行期依赖） | Apache-2.0（OpenSSL 3.x） | 只由 `oros_linux_http_crypto` 链接；不随 Oros 源码分发，分发者按实际链接的 OpenSSL 版本自行核对 |
| RFC 6455 accept-key GUID | 规范常量 | 仅作为协议常量使用 |
