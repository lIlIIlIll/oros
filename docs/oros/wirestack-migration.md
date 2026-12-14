# Wirestack → Oros 迁移清单

[D-011](../../DECISIONS.md#d-011采用-wirestack-实现由-oros-交付网络包组) 决定实现来源；[包边界](packages.md) 和现有 I/O 规范继续定义目标契约。固定版本的 DNS 报文、HTTP/1.1 消息头及 chunked 成帧源码和回归已按[逐文件映射](wirestack-intake.md#首批纯协议源文件准入)迁入。其他组件仍须分别准入；迁入不等于授予发布资格。

**完整并入的执行范围**见[全能力矩阵](wirestack-matrix.md)和[逐文件及测试方法索引](wirestack-sources.tsv)。下列 WS-01 至 WS-06 保留首批交付的真实结论；“不在首批”不是删除其余能力的决定。完整迁移仅在目标制品可单独消费且原行为逐项取得 Oros 证据后签收。

## 恢复点与前置

- `P3-01` 负责 `oros.net`、`oros.url`、`oros.http`（`APP-NET`）。复用 `E-P3-003` 的 URL 解析／渲染。`P2-02` 已验收，`P2-03` 已按 `E-P2-059` 签收 Linux POSIX 流。DNS 编解码与 HTTP/1.1 消息头已准入，TCP／UDP 生产装配与移交退役已按 `WS-03` 取证（见下节勾选）。
- `P4-01-tls` 负责 `oros.tls` 与显式 HTTPS 集成（`EXT-PLATFORM`）。依赖已签收的网络及适用的 crypto／TLS provider 资格，不把 TLS 变成 `P3-01` 的前置。
- 固定来源、复用／改造范围及第三方许可见[源码与许可盘点](wirestack-intake.md)。下表的源路径以该 Wirestack 快照为准。

## 接口迁移对照

| Wirestack 来源 | Oros 目标／处理 | 不可丢失的行为 |
| --- | --- | --- |
| `src/byte_span.cj`：`ByteSpan`、`MutableByteSpan` | 写入使用 `oros.bytes.ByteView`；读取遵循 Oros 的 `Array<Byte>` 契约。协议层如需子区间，把可写区间留在实现内部 | 非零偏移、别名与前后缀不被越界写入；核对实际复制量，不把 staging 当作零拷贝，也不为迁移增加公共可写视图 |
| `src/cancellation.cj`、`src/deadline.cj`、`src/operation_context.cj` | 取消与时钟复用 `oros.concurrent`、`oros.time`；受管流用 `IOOptions`。追踪和事件留在网络层 | 绝对截止时间不因重试、重定向或握手步骤重置；跨域时刻在状态变更前拒绝；注销等待已进入回调退出，不把取消通知当作原请求退役 |
| `src/transport.cj`、`src/internal/transport_stdnet/` | 以公开 `oros.io` 受管流为 TCP 数据入口；只在协议实施侧适配所需的双工接口。`TcpSocket.write` 及 `StdNetTransport` 不获得精确 Writer 资格 | 非空读取的 FIN、RST、暂不可读可区分；短传输与失败的真实前缀、半关闭、停止与退役顺序不变 |
| `src/network_error.cj`、`src/network_event.cj` | 底层保留 `oros.io.IOException` 的精确进度和原因；网络阶段、端点及重试属性由协议边界表达 | 不用网络异常替换底层原因或补造未知进度；不把 TCP 传输字节直接当成 HTTP body／TLS 明文进度 |
| `src/http_url.cj`、`src/http_body.cj`、`src/http/package.cj`、`src/tls/package.cj` | 通用解析复用 `oros.url`，HTTP(S) 的 authority、request-target 和重定向规则归 HTTP。请求／响应与 TLS 类型各归所属包；迁移 body 与所有调用方，删除旧根包转发别名 | 保留 URL 准入校验、body 有界流式读写、重放资格及关闭所有权；不用全量缓存冒充流式 |

## 执行与验收

- [x] **WS-01｜本批源码和授权。** [准入清单](wirestack-intake.md#首批纯协议源文件准入)逐文件绑定固定 Wirestack 源、上游摘要、Oros 去向及 Apache-2.0 声明；RFC 3986 示例另行标注。仅覆盖本批 DNS 与 HTTP/1.1 材料，后续提取仍需单独准入。
- [x] **WS-02｜审查模块布局和接口（`P3-01`）。** [接口与链接设计](wirestack-interfaces.md)已通过[独立设计评审](#ws-02-独立设计评审)；不替代实际网络制品验收。
- [x] **WS-03｜接入 `oros.net`。** `E-P3-030` 在指定 Daily 验证数值 TCP 移交、取消、失败回滚和唯一关闭；UDP 独立验收报文、截断和取消，不走 `bindStream`。显式解析与未选配链接分别验证；共享文件／流账本另见 `E-P2-059`。
- [x] **WS-04｜明文 HTTP/1.1。** `E-P3-024` 用独立客户端与服务器验证固定和分块消息边界、截断及一条坏连接不影响后续接纳；`E-P3-025` 独立复核 87 项协议断言与三项定向回退，纯 HTTP 核心不链接网络或 TLS。HTTP/2、push、代理、CookieJar、multipart、文件服务及 Unix socket 的来源与未选范围见[逐项清单](wirestack-intake.md#明文-http11-不包含的接口ws-04)。
- [ ] **WS-05｜迁移选配 `oros.tls` 与 HTTPS（`P4-01-tls`）。** 评审 `src/tls/`、`src/internal/tls_engine/` 和 `native/tls/aws_lc/`，独立装配 provider 并核对 ABI、信任、握手和收尾。验证无 TLS 的 HTTP 构建不需要 AWS-LC；显式启用的 HTTPS 做证书、主机名和失败路径验证；provider 不可用时明确失败，不回退明文。ALPN／HTTP/2 等只有在目标组合取证后才列为支持。
- [x] **WS-06｜所选明文范围的消费与资格。** `E-P3-030` 的同源 Daily／生产打包复核了外部数值 HTTP 对端、显式解析、未选配链接和正常 CJO 边界；见[发布账本](release-ledger.md)与[支持范围](../../SUPPORT.md)。网络结果不并入文件 M1–M36，不授予 WS-05。

## WS-02 独立设计评审

`WS02-REV1` 签收设计稿 `cccfb9e2135231ca87697a591870e1836a770080`，未发现需要修改后复审的问题。两位未参与设计的审阅者分别核对：

- **接口与所有权（`APP-NET`、`ARCH-PUBLIC`、`ARCH-EXACT`）**：对照同版本 Provider、Async／Direct 与作用域契约、现有 `bindStream`／`adopt` 及 Wirestack 固定源码，核对接收与拨号的所有权移交、退役、HTTP body 归还连接的条件、各层精确进度与 HTTPS 显式选配。
- **包布局与链接（`ARCH-PUBLIC`、`ARCH-OPTIONAL`、`REL-SCOPE`）**：对照现有 CJPM 布局及 [WS02-LINK](wirestack-interfaces.md#5-链接证据与验收边界) 的原始日志、符号表和脚本摘要，核对静态选配、兄弟包与外部可见性，以及 combined 把未导入的 FFI 子包链接进根库的反例。

本轮复用探针证据，未重跑；签收范围为设计。该设计随后由 `WS-03`／`WS-04`／`WS-06` 的实际网络实现与限定平台资格补齐；TLS 精确进度属 `WS-05`，native combined 发布资格仍未取证。
