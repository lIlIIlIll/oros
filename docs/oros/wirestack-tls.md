# `oros.tls`: 迁移切片、可复跑证据与未决项

状态：**待审候选，未签收**。本页记录已提交工作树的实现、可复跑入口和明确未解决项。§3、§5 的真实归档与真 TCP 证据由主线程负责，本页不重复声明。

## 1. 范围与来源

固定来源：Wirestack `d496a242fec98cc3271f8f71b5a79a3aba60feea`（只读副本在任务私有目录，不进工作树）。AWS-LC 固定 `991e67ff4cf04df4dd89e407f8b920c6936cb56a`／tree `ae54cd9455f9630451d505855afe808a9f028b25`（`v5.5.0`）。

| Wirestack 源（固定 SHA-256） | Oros 目标 |
| --- | --- |
| `src/hostname_verifier.cj` `a0d06b89…`（SAN 匹配半部） | `src/core/src/tls/identity.cj` |
| `src/internal/trust/{hostname,trust}_test.cj` `af8c24a4…`／`ef79ec13…` | `src/core/src/tls/identity_test.cj` |
| `src/internal/tls_engine/context.cj` `6948fd27…` | `src/core/src/tls/context.cj` |
| `src/internal/tls_engine/engine.cj` `84401dd3…` | `src/core/src/tls/engine.cj`、`connection.cj` |
| `src/internal/tls_engine/connection.cj` `8640dff3…` | `src/core/src/tls/connection.cj`、`session_lifecycle.cj`，关闭与截断回归在 `context_test.cj` |
| `src/tls_contract.cj` `1cbeb940…`、`src/trust.cj` `f64b49d8…` | `context.cj`／`engine.cj` |
| `native/tls/aws_lc/wirestack_tls_provider.{h,c}` `89bfa537…`／`6ef17497…` | `src/providers/tls/native/aws_lc/oros_tls_provider.{h,c}`（`oros_tls_`／`OROS_TLS_`） |
| `src/internal/tls_engine/package.cj` `1a6b9544…` | `src/providers/tls/src/{ffi,provider}.cj` |

首轮未包含会话恢复、SNI 选择、外部密钥和系统信任。后续的系统信任、mTLS 与 HTTP/2 ALPN 以各自证据为准，见 §5 和[分项矩阵](wirestack-matrix.md)。

## 2. 独立模块边界

- `src/core/src/tls/` 只含 provider 无关契约：无 `foreign`、无 archive、无默认 provider。
- `src/providers/tls/` 是独立 CJPM 模块 `oros_awslc`。消费者显式选择它和 `oros_tls_awslc` 原生链接项。两者使用不同库名，避免链接器把托管 `.a` 误作 AWS-LC 归档；缺归档明确失败。
- `oros`、`oros.http` 不导入 `oros.tls`；`SecureRouteUnavailable` 行为未改。

## 3. 会话并发与进度契约

两条真实单持有资源：密文输入 `DirectReader` 与密文输出 `DirectWriter`。明文读写可同时进行，但**不共享**任何单持有资源或暂存。

| 义务 | 实现 |
| --- | --- |
| 密文输入单持有 | `TlsRecordInput` 带 generation：一方已 feed 后另一方 re-check 即返回，不会逆序读或重复阻塞；`feed` 成功才 publish |
| 密文输出单持有且保序 | `TlsRecordOutput.tryOwn` 永不阻塞；已交付明文的 read 立即返回，需要 flush 的步骤按 generation 等 owner 发布进展，绝不误报 “no progress”；`shutdown` 用阻塞 `acquire` |
| 锁不跨阻塞 I/O | `engineLock` 只包非阻塞引擎步骤；`writer.write`／`reader.read` 只在持有相应 record 所有权时执行，任何 monitor 都不跨它们 |
| 原子准入 | `TlsLifecycle.admit` 与终止同一 monitor 判定：调用要么在终止前准入，要么被拒 |
| 关闭等待真实归还 | `active` 计数；engine 与双工由最后一个真正返回的方向释放一次；`close` 先取回两侧所有权再 shutdown |
| 终止唤醒阻塞方向 | 内部失败与公开 `abort` 走同一 `terminate`：停准入、terminate 两个 record 所有者、关闭双工以打断阻塞调用 |
| 停止失败可观察 | `stopDuplexOnce` 区分「已请求」与「成功」；失败记录在 `transportStopFailure`，`abort` 抛出原始异常且不宣称已退役；真正释放时重试一次 |
| 进度分层 | `Data`／`Consumed` 出现即计入本方向并归属调用方；`IOException.transferred` 只有本次明文；传输异常原样进 `causes`，其 `transferred` 不被改写；`transport.read` 的真实前缀在任何 stop 检查前计入 |
| 句柄租约 | provider 与 engine 各自 `ProviderLease`／引擎租约：原生调用持租约，`close` 等最后一个租约返回后才 destroy |

定向断言示例（`src/core/src/tls/context_test.cj`）：`plaintextAccountNeverAbsorbsACiphertextOrTransportFailure`、`transportBytesAreCountedBeforeAnyStopCheck`、`concurrentReadAndWriteDoNotShareASlotOrAScratch`、`refusedTransportStopIsReportedAndRetriedOnRealRelease`、`terminalTransitionWakesABlockedReaderAndDefersReleaseToIt`、`closeSendsCloseNotifyAndAbortNeverDoes`，以及上游 context／pump 规则迁移用例。

仍未授予：`TlsSession` 不实现 `DirectReader`／`DirectWriter`；三层计数的对外资格与 HTTPS 装配另需取证。

## 4. 可复跑的独立证据入口

不链接任何 provider 的构建：

```bash
mkdir -p "$TMP/cj" && cp -r src/core "$TMP/cj/core" && rm -rf "$TMP/cj/core/src/http" "$TMP/cj/core/src/net"
( cd "$TMP/cj/core" && cjpm test --timeout-each=25s )
```

已观察：`PASSED: 44, FAILED: 0`（`oros.tls` 44 项：identity 9 + context 35）。仅证明纯契约、脚本化 pump 与委派簿记，**不**证明 native 握手、证书链或真实 TCP。

注：该隔离运行只保留 `src/core/src/tls` 的测试文件；其他包的 `_test.cj` 正被并行修改，不参与本切片判定。

`src/providers/tls/` 模块 `cjpm build` 通过，只是**编译**通过；manifest 未声明 archive，故不链接 AWS-LC、不证明任何握手。

## 5. 扩展实现状态

| 能力 | 已实现 | 仍缺 |
| --- | --- | --- |
| 系统信任 | 显式捕获 PEM bundle 或哈希目录；AWS-LC 在引擎发布前导入快照。系统根与 custom 根可并用；捕获后不再打开来源路径 | 未验证 CRL 吊销执行、自动发现发行版默认路径；显式来源无隐式 fallback |
| mTLS | 客户端 `identity()`、服务端 `ClientAuthentication.{Optional,Required}`、`clientTrust` 接到 AWS-LC；TLS 1.2、1.3 均由独立服务端／客户端验证 | 应用身份授权不在链验证证据内 |
| 票据／恢复 | `TlsSessionCache`（有界 LRU、TTL、单次使用、字节上限），可选 provider 的私有实例缓存，服务端 context 代次隔离 | [TLS 1.2／1.3 双向真实 TCP](../../evidence/wirestack/wirestack-d011-ticket-peers/https.txt)，不含 0-RTT、跨进程保存或密钥轮换验收 |
| SNI | `TlsSession.accept(provider, selector, …)` 在真实 ClientHello 上选择同一 provider 实例的完整 context；无默认证书 | [TLS 1.2／1.3 对端及低层竞争](../../evidence/wirestack/wirestack-d011-route-peers/https.txt)；不证明线上路由表动态热替换 |
| 外部签名／解密 | 固定上下文／SNI 的不透明身份绑定、`NeedSignature`／`NeedDecryption` 原生接线、托管回调与原始预算。[九条独立 TLS 连接](../../evidence/wirestack/wirestack-d011-key-gt/external-key.txt)覆盖 SNI 服务隔离、静态 RSA 与仅签名对照、外部签名客户端 mTLS；[两次原生停止](../../evidence/wirestack/wirestack-d011-key-gt/tls-pending-key.txt)确认签名前停止拒绝同一待决请求 | 尚无原生非零待刷密文窗口、装机制品及正式性能证据 |

并发与错误身份的证据（见 §7.6）已落地为断言：`abortReportsRefusedStopWhileTheReaderIsStillBlocked`（资源拒绝停止且 reader 确实阻塞）、`programErrorDuringStopKeepsItsIdentity`、`recordInputGenerationIsRecheckedAfterTheEngineStep`。

## 6. 未解决项

- 密文写失败时的显式私钥拒绝已有托管回归；真实 AWS-LC 停止证据不包含非零待刷密文或对拒绝后的引擎继续推进。证书热替换、票据密钥轮换和长期性能未签收。
- HTTPS 与协商 `h2` 已接到生产会话。真实 DNS/IP 验证、错根、ALPN、`close_notify` 与截断分别见[独立对端](../../evidence/wirestack/wirestack-d011-system-trust/https.txt)和[原生协议证据](wirestack-tls-native.md)。

## 7. 扩展设计（系统信任／mTLS／票据／SNI／外部密钥）

原生归档、ABI 链接与真实对端证据见 [wirestack-tls-native.md](wirestack-tls-native.md)。托管契约区分已接线能力与未选择或未实现的能力；不静默跳过验证。

### 7.1 系统信任：调用方选定的快照

`TlsSystemTrustSource.caBundle(path)` 和 `.hashedDirectory(path)` 在调用时捕获字节；调用方须在捕获期间保持来源稳定。每次捕获取得独立身份，不能以路径、大小或时间戳充当根集合的身份。`fromEnvironment()` 只读取 `SSL_CERT_FILE`／`SSL_CERT_DIR`，均未设置则返回 `None`。目录只认顶层连续编号的 subject-hash 条目，校验文件名与证书 subject（或 CRL issuer）哈希，不递归扫入其他根。

`systemSnapshot(source)` 与 `systemPlusCustomRoots(source, chain)` 在每个新 AWS-LC 引擎发布前加载捕获的证书；PEM、DER、哈希或上限错误使整个引擎构造失败。不依赖平台的默认搜索。`fromManifest` 只有显式平台能力才报告系统信任可用。

默认的 `TlsTrustPolicy.system()` 不含快照。上下文构建器先检查系统信任能力（缺失报 `UnsupportedCapability`），再检查调用者是否提供快照（缺失报 `MissingTrust`）。

[独立 Python ssl 对端](../../evidence/wirestack/wirestack-d011-system-trust/https.txt)覆盖同尺寸替换、删除原路径、旧快照保留自己的根、新快照使用新根、错根不进入应用层，以及 mTLS 双向选择。另有[纯 TLS 定向用例](../../evidence/wirestack/wirestack-d011-system-trust/unit-cases.txt)；坏索引与坏 DER 不得发布部分成功的引擎。此证据不证明会话票据可跨进程使用。

### 7.2 mTLS

`TlsClientContextBuilder.identity()` 要求 `ClientCertificate` 能力。服务端配置 `ClientAuthentication.{Optional,Required}` 时须提供 `clientTrust`。AWS-LC 在握手前装入身份与证书链，并按服务端配置要求客户端证书；见[真实 mTLS 对端](../../evidence/wirestack/wirestack-d011-mutual-tls/https.txt)。

### 7.3 会话票据／恢复

`openAwsLcProvider(enableClientSessions: true)` 为一个 provider 实例启用一个有界缓存，默认为关。低层 `TlsSession.connect` 必须显式提供非零服务端口才使用缓存；HTTPS 使用 origin 端口，不使用本地临时端口。匹配键区分 DNS/IP、引用身份、服务端口、SNI、ALPN 顺序、信任、客户端身份、provider、安全配置及 context 代次。独立构建相同配置也产生新代次。

客户端在握手前尝试提交票据；只有对端确认的握手结果才算恢复。已验证握手后，泵在后续明文读前和 TLS 关闭步骤中只收集已到达引擎的票据，不为缓存额外阻塞网络。单次使用票据在提交前移除。TTL 按单调时钟计，同一仍在缓存中的票据不能刷新旧到期点。服务端在握手前设置当前 context 的 session ID context。

TLS 1.3 服务端握手后即使没有应用数据，也用 `SSL_write(ssl, NULL, 0)` 刷出待发票据。锁定版本的 [AWS-LC 服务端](https://github.com/aws/aws-lc/blob/991e67ff4cf04df4dd89e407f8b920c6936cb56a/ssl/tls13_server.cc#L1229-L1237)明确要求这一步；[`SSL_write_ex` 的零长度分支](https://github.com/aws/aws-lc/blob/991e67ff4cf04df4dd89e407f8b920c6936cb56a/ssl/ssl_lib.cc#L1051-L1099)直接返回，不能等价替换。

两个协议版本各跑 18 条新 TCP：[真实票据回合](../../evidence/wirestack/wirestack-d011-ticket-peers/https.txt)。其中客户端 12 条验证同代重新连接、同配置不同代、改端口、改 provider、未启用、未给端口以及关闭 provider 后原引擎继续读写；服务端 6 条要求 mTLS，验证换代后确实收到旧票但执行完整握手，原代仍能恢复。仅观察正常库生成的 ClientHello，不保存票据或测试密钥；不将对端行为计作 0-RTT 或全部缓存分区的线上证明。

### 7.4 SNI 选择

`TlsServerContextSelector` 保存最多 256 条精确路由的不可变快照，拒绝混合 provider 实例。`TlsSession.accept(provider, selector, …)` 创建无默认证书的引擎。`NeedServerSelection` 时，`selectServerContext()` 在引擎锁内读取本次 native 请求的名称并从原表选择；调用方不能替换名称或 context。选定的版本、证书、客户端认证、ALPN 和会话分区一起生效。选择失败终止本次握手。

- 启用后**不存在**“回落默认证书”路径：缺失或未匹配即失败。
- [真实对端](../../evidence/wirestack/wirestack-d011-listener-peers/https.txt)：TLS 1.2／1.3 各十条连接，检查证书 DER、ALPN、两套客户端根、最低版本，以及缺名、未知名和额外子域在握手阶段被拒后仍能接纳下一条连接。低层并发选择只能有一个成功，关闭后不再使用原引擎。

### 7.5 外部签名／解密

`TlsPrivateKey.external` 将实际 provider 实例、SPKI DER、有序签名方案及借用服务绑定成一个钥匙引用。实际 provider 在构造 `TlsLocalIdentity` 时验证它与叶证书匹配；上下文快照复用同一已校验组合，不在每次拨号后重做比对。同一个钥匙引用配对不同叶证书时须重新核对。固定上下文不得用握手参数改换服务；SNI 选择完整上下文后确认绑定，不按证书名称再次搜索服务。

- `NeedSignature`／`NeedDecryption` 只暴露本次待决请求；握手所有者在两次原生调用之间运行回调，传递原 `IOOptions`。普通回调失败和原生状态分别报告，仓颉 `Error` 不编码为 native status。
- provider 同步接受外部结果不代表握手已完成。取消发生在提交前则拒绝；发生在提交成功后不再拒绝该结果，但阻止会话发布。回调真实退出前不宣告退役。raw RSA 返回块必须等长，并在原生复制或拒绝后清除。
- [FY 独立证据](../../evidence/wirestack/wirestack-d011-key-fy/run.txt)证明同证书不同回调、双向收尾、建身份时拒绝错配 SPKI，并以原有密码策略实测一次静态 RSA 解密、两条仅签名对照及两种 TLS 版本的客户端 mTLS。外部消费者不能读取绑定中的 signer／decryptor。纯库及普通 HTTP 不依赖 AWS-LC。

### 7.6 并发与错误身份的补充证据

- 双方同时争用密文：一个方向持有 `DirectReader`，另一个方向在 `WantRead` 上等待 generation，交换顺序后仍各自拿到正确明文。
- 资源 `abort` 抛错且 reader 确实仍阻塞：`abort()` 报原始错误、`transportStopFailure` 可观察、engine 不宣称已退役；reader 之后被唤醒并 join。
- generation 竞态：引擎 step 返回 `WantRead` 与其订阅之间存在第三方 feed，泵必须发现 generation 变化并重新评估，而不是二次阻塞。
- 原始 `Error` 身份：`throw` 的 `Error` 经 `IOException(Faulted)` 包装时保留 `message` 与链；`abort` 抛出的仍是可匹配的原始 `Exception` 类型。

以上均为**定向断言**，不构成本包整体资格，也不宣称 `DirectReader`／`DirectWriter` 可用。
