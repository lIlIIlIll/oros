# Wirestack → Oros 迁移清单

[D-011](../../DECISIONS.md#d-011采用-wirestack-实现由-oros-交付网络包组) 决定实现来源；[包边界](packages.md) 和现有 I/O 规范继续定义目标契约。本页是实施清单，不新增规范页、冻结签名或授予发布资格。当前只完成路线决策，以下事项均未验收。

## 恢复点与前置

- `P3-01` 负责 `oros.net`、`oros.url`、`oros.http`（`APP-NET`）。复用 `P3-01` 已有的 URL 解析／渲染，不重做该切片；其证据见 `E-P3-003`。已验收的 `P2-02` 不需重开；`P2-03` 未签收，TCP 后端实施与 P3 网络验收仍受原前置约束。可先完成来源盘点和接口设计。
- `P4-01-tls` 负责 `oros.tls` 与显式 HTTPS 集成（`EXT-PLATFORM`）。依赖已签收的网络及适用的 crypto／TLS provider 资格，不把 TLS 变成 `P3-01` 的前置。
- 参考源码：[Wirestack](https://github.com/lIlIIlIll/Wirestack) 提交 `d7b193351fb9572aa2fa931a7cd8e53bc7ed67f5`。下表路径以 Wirestack 仓库为根。该提交是盘点参照，不是已审批的导入版本；导入前先完成 `WS-01`。

## 接口迁移对照

| Wirestack 来源 | Oros 目标／处理 | 不可丢失的行为 |
| --- | --- | --- |
| `src/byte_span.cj`：`ByteSpan`、`MutableByteSpan` | 写入使用 `oros.bytes.ByteView`；读取遵循 Oros 的 `Array<Byte>` 契约。协议层如需子区间，把可写区间留在实现内部 | 非零偏移、别名与前后缀不被越界写入；核对实际复制量，不把 staging 当作零拷贝，也不为迁移增加公共可写视图 |
| `src/cancellation.cj`、`src/deadline.cj`、`src/operation_context.cj` | 取消与时钟复用 `oros.concurrent`、`oros.time`；受管流用 `IOOptions`。追踪和事件留在网络层 | 绝对截止时间不因重试、重定向或握手步骤重置；跨域时刻在状态变更前拒绝；注销等待已进入回调退出，不把取消通知当作原请求退役 |
| `src/transport.cj`、`src/internal/transport_stdnet/` | 以公开 `oros.io` 受管流为 TCP 数据入口；只在协议实施侧适配所需的双工接口。`TcpSocket.write` 及 `StdNetTransport` 不获得精确 Writer 资格 | 非空读取的 FIN、RST、暂不可读可区分；短传输与失败的真实前缀、半关闭、停止与退役顺序不变 |
| `src/network_error.cj`、`src/network_event.cj` | 底层保留 `oros.io.IOException` 的精确进度和原因；网络阶段、端点及重试属性由协议边界表达 | 不用网络异常替换底层原因或补造未知进度；不把 TCP 传输字节直接当成 HTTP body／TLS 明文进度 |
| `src/http_url.cj`、`src/http_body.cj`、`src/http/package.cj`、`src/tls/package.cj` | 通用解析复用 `oros.url`，HTTP(S) 的 authority、request-target 和重定向规则归 HTTP。请求／响应与 TLS 类型各归所属包；迁移 body 与所有调用方，删除旧根包转发别名 | 保留 URL 准入校验、body 有界流式读写、重放资格及关闭所有权；不用全量缓存冒充流式 |

## 执行与验收

- [ ] **WS-01｜固定源码和授权清单。** 从可取得的上游提交确定导入 SHA，记录文件与测试映射（复用／改造／不导入及理由），核对 `LICENSE`、`THIRD_PARTY_NOTICES.md`、原生构建输入、第三方版本及许可义务。AWS-LC 和 MPL-2.0 Public Suffix List 各自保留适用的许可证、通知和来源；许可或来源不清的文件不得导入。Wirestack 的 STS 1.1.3 历史结果只用来追溯行为；若需重跑上游基线，只用已选 STS。不得把工作区快照、构建产物或本机日志纳入导入清单。
- [ ] **WS-02｜审查模块布局和接口（`P3-01`）。** 按上表标定公共类型归属、内部依赖与错误／所有权映射；盘点 `src/http/client.cj`、`server.cj` 对默认 transport 的引用，以及 `server.cj`、`tls.cj`、`websocket.cj` 对 TLS engine 的引用。先验证仓颉包名、可见性和实际 `cjpm` 静态／适用 combined 构建闭包，再定物理目录与制品。设计评审须能说明 HTTP 无 TLS 时如何构建和运行，生产包不依赖 `oros.testing`，不借兄弟包 `internal`；不把上游整份 FFI 清单或构建钩子带进纯 `oros`。
- [ ] **WS-03｜接入 `oros.net`（`P3-01`；实施须 `P2-02`、`P2-03` 通过）。** 盘点 `src/net/`、`src/internal/resolver/` 与 `connector/`；DNS 策略、地址和 TCP 连接／监听归 net。现有 `LinuxStreamEngine.adopt` 只接收已有端点，不实现 connect／accept；新路径经公开 provider 接入，验证装配移交、失败回滚与唯一关闭。用真实 TCP 验收双工、半关闭、取消后精确前缀与退役；UDP 独立验收报文边界、空报文、截断和取消，不走 `bindStream`。若声明共享宿主，须在同一账本混用真实文件和真实流。
- [ ] **WS-04｜迁移无 TLS 的 `oros.http`（`P3-01`）。** 从 `src/internal/http1/`、`http_model/` 和 `src/http/` 迁移 HTTP/1.1 请求／响应及流式 body，经 `oros.net` 跑独立明文客户端和服务端。复用可区分的协议回归：消息边界、截断、限额、取消和连接复用。对 `src/internal/http2/`、WebSocket、push、代理、cookie／multipart、文件服务及 Unix socket 分别记录接口、实现／测试来源和验收范围；新增能力须评审并单独取证，不凭迁入代码宣布与 Wirestack 等价。
- [ ] **WS-05｜迁移选配 `oros.tls` 与 HTTPS（`P4-01-tls`）。** 评审 `src/tls/`、`src/internal/tls_engine/` 和 `native/tls/aws_lc/`，独立装配 provider 并核对 ABI、信任、握手和收尾。验证无 TLS 的 HTTP 构建不需要 AWS-LC；显式启用的 HTTPS 做证书、主机名和失败路径验证；provider 不可用时明确失败，不回退明文。ALPN／HTTP/2 等只有在目标组合取证后才列为支持。
- [ ] **WS-06｜切换消费方并登记资格。** 将迁入的测试、示例和文档切换到所属 Oros 包；检查制品不导出旧公共别名。按 [验收标准](../../ACCEPTANCE.md) 对适用义务登记「规范 → 实现 → 断言 → 证据」，先跑定向回归，再在 Oros 指定 Linux x86_64 Daily `1.3.0-alpha.20261126001016` 上以同一源码运行网络场景和打包消费验证。网络义务独立于文件 M1–M36；历史 Wirestack 日志不计为通过。证据记录源码／制品摘要、SDK、平台、provider 和链接闭包；每项切片独立评审签收后才更新 [发布清单](release-ledger.md) 与 [支持范围](../../SUPPORT.md)。
