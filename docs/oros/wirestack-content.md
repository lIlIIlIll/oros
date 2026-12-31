# SSE 与 gzip 内容层

固定来源为 [Wirestack `d496a242`](https://github.com/lIlIIlIll/Wirestack/tree/d496a242fec98cc3271f8f71b5a79a3aba60feea)。SSE 和 gzip 可独立使用；编解码器接收 `DirectReader`，不自行拨号。HTTP 接入显式借用调用方的客户端和路由，消费的是按消息截断的正文，不把消息结束猜作 TCP 关闭。

| 来源与目标 | 已运行的公开行为 | 未签收 |
|---|---|---|
| `src/sse/{model,decoder,encoder,session,writer}.cj` → `src/core/src/http/sse/` | 增量编解码；历史 D-011 测试中 EOF 不派发残块但保留其已处理的 `id:`，现由 [D-078](../../DECISIONS.md#d-078sse-在事件块结束空行提交续传游标) 改为仅保留完整块游标。`oneShot` 保留方法、正文与调用者的 `Last-Event-ID`；`eventSource` 只发 GET，可显式启用有限重连。`SseWriter` 为 HTTP/1.1 和 HTTP/2 共用有界生产者；H2 的 `attach` 只接管一条流，不自动重投。 | TLS 上的 H2 SSE、持续吞吐与制品资格。 |
| `src/gzip/` → `src/core/src/http/gzip/` | `GzipDecoder` 验证 stored/fixed/dynamic DEFLATE、成员 CRC32 和 ISIZE、可选头、串联成员、绝对上限及按成员的扩张率。原始输入字节、已经解码字节与实际交付的明文字节分别记账。 | `Accept-Encoding` 与响应头的协商、池化正文和早关的端到端回收、吞吐及长运行资格。 |

[整合 Daily A 的用例](../../evidence/wirestack/wirestack-d011-integrated-a/unit-cases.txt)含 SSE 32 项和 gzip 14 项。定向重放：在 `src/core/` 分别运行 `cjpm test src/http/sse` 和 `cjpm test src/http/gzip`，SDK 见 [Daily 记录](../../evidence/wirestack/wirestack-d011-integrated-a/sdk.txt)。这是内容层资格，不代表 W6 的 WebSocket、multipart、文件服务或观测已独立验收。

**SSE 一次请求。** `oneShot` 不跟随重定向、不重发。开始时固定总期限；可为每次实际正文读设置更短的 idle cap，消费者处理事件的时间不算正文读空闲。会话关闭和原始 I/O 错误不伪装成 EOF；`204` 的关闭失败也不报告成功。客户端仍可用于普通 HTTP 请求。网络与定向回归分别使用 `tests/consumer/interop/sse_interop.py` 和 `cjpm test src/http/sse`。

媒体类型参数按 [RFC 9110 §5.6.6](https://www.rfc-editor.org/rfc/rfc9110.html#section-5.6.6) 和 [§8.3.1](https://www.rfc-editor.org/rfc/rfc9110.html#section-8.3.1) 解析：允许空参数槽和合法带引号值；拒绝重复字段、逗号拼成的类型列表和无值的具名参数。`204` 不要求 `Content-Type`。

**SSE 显式 GET。** `SseSession.eventSource` 默认不重连；启用后保留绝对期限，在上一响应或失败请求退役后才等待重连。重连使用最近完整块在空行提交的 ID（包括纯 ID 块，不是应用确认）；空 ID 不发送请求头。退避有上限，服务端 `retry:` 也不能突破该上限。无事件进展的字节配额跨响应累计。已明确的 HTTP 语法错误、未经验证的失败读尾字段、TLS 缺关闭告警、调用停止及失败退役不触发重投。历史 [HTTP/1.1 对端](../../evidence/wirestack/wirestack-d011-daily-by/sse.txt)、[TLS 1.2／1.3 对端](../../evidence/wirestack/wirestack-d011-daily-by/https-sse.txt)及[定向断言](../../evidence/wirestack/wirestack-d011-sse-reconnect/unit-cases.txt)不证明新游标契约。真实 TLS 未证明“同次读取交付部分明文后失败”；这种组合由受控 I/O 测试覆盖。

### 服务端写入验收（W6）

| 义务 | 判据 |
|---|---|
| 生命周期与调用限制 | 构造只认显式的生命周期 token／绝对时刻；read/write/comment/flush/complete 保留调用的 `IOOptions` 父停止，再叠加固定限制。分别触发两个 token、较早期限、相等期限及已登记／尚未登记的停止；构造任务退出不代替这些协议通知。 |
| 完成与排空 | `complete` 可带未读数据返回；读完才返回 EOF。`flush` 必须等实际读取，局部取消不清空队列。同一时钟可查询队列，不得在锁内回调。 |
| 独占与精确失败 | 编码前取得唯一生产者权限；非法事件未发布时仍可写。短写后的失败只报告已经确认的 SSE 字节，两个端点终结且不重投；不能用 HTTP／TLS／TCP 进度补算。 |
| 关闭 | 主动关闭与读写子请求的结果分别排序，保留已经胜出的取消与主错误；仅在本端关闭赢时报告 `Closed` 而非 EOF。两端都须退役，活跃调用和并发关闭不自等；一端清理失败不跳过另一端。 |

HTTP/1.1 的[73 项 SSE 定向测试](../../evidence/wirestack/wirestack-d011-sse-writer/unit-cases.txt)、[6 个独立 TCP 请求](../../evidence/wirestack/wirestack-d011-sse-writer/server-peer.txt)及[九项旧 writer 断言映射](wirestack-assertions.tsv)分别核对。真实 reset 分别断言 9 字节 HTTP 正文、16 字节 SSE 入队前缀、0 字节失败 TCP 写入，不混算。HTTP/2 在[定向用例及真实双向对端](../../evidence/wirestack/wirestack-d011-h2-sse-fd/peer.txt)中验证同一 TCP 上兄弟流和 HEAD 在两事件之间结束、HEAD 无 DATA、结束帧已写入；主动关闭只取消该流。未取证 TLS 上的 H2 SSE 或长期吞吐。

HTTP/2 对端复位和终帧失败有[独立 TCP 和定向证据](../../evidence/wirestack/wirestack-d011-h2-sse-fh/run.txt)：对端收到 32 字节事件后取消，发送调用在没有新事件的情况下返回 `BrokenPipe(32)`，同一条 TCP 上的兄弟流仍结束；定向故障在终帧实际写入 3 个帧头字节后拒绝，外层保留已发送正文进度、原生状态和底层异常，不把这 3 个帧头字节算进 SSE 正文。

**gzip 取消及进度。** [18 项 gzip 定向用例](../../evidence/wirestack/wirestack-d011-stream-progress/unit-cases.txt)覆盖调用方取消、本地关闭、借用与转交源。关闭通过 `IOOptions` 通知已进入的读取，待它退役后才回收；迟到的一个压缩字节或源报告的两个部分传输字节不计入未交付的明文。已经交付的前缀只归属于该次读取，重复读取同一失败的进度为零。原读取异常优先；转交源的关闭异常由显式 `close()` 重放，源只关闭一次。这里的阻塞源是受控 `DirectReader`，不代替上游的原生网络及池预留断言；该条仍为 `candidate`。

**RO：gzip 原始语料。** [28 项定向回归](../../evidence/wirestack/wirestack-d011-gzip-corpus-ro/run.txt)保留十种坏树／坏历史、合法空距离树和空块限额。单个解码器先准确交付第一成员的 10 字节，再拒绝第二成员跨窗口引用，无新增明文。固定种子的 96 对原始输入和预期逐字核对；独立 zlib 核验 52 个准确输出、44 个拒绝。转交的限块内存源在成功和失败均关闭一次，不能代签原生 HTTP 租约。
