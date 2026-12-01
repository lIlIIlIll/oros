# Wirestack → Oros：接口与链接设计

`WS-02`（`P3-01`）：为 [D-011](../../DECISIONS.md#d-011采用-wirestack-实现由-oros-交付网络包组) 选择装配接口和制品边界。Wirestack 源路径以[盘点固定的树](wirestack-intake.md#来源锚点)为准；本页的接口名是实现候选，不是冻结的签名。源码准入、`P2-03` 和实施后的验收仍按[迁移清单](wirestack-migration.md)执行。

## 1. 包名、装配与制品

| 制品／源码位置 | 归属与依赖 | 显式选配 |
| --- | --- | --- |
| `core/` → 模块 `oros` | `oros.net`、`oros.http` 放在 `core/src/net/`、`core/src/http/`；复用 `oros.url`、`oros.io`、`oros.time`、`oros.concurrent`。同模块不等于共享 `internal`。 | 只含托管契约与协议实现。包导入不启动线程、不取系统信任、不查找原生库。不在根包重导出类型。 |
| Linux 网络后端 → 现有独立模块 `oros_linux` | 依赖公开 `oros.net` 装配接口及 `oros.io`；在 Linux 侧拥有 DNS 系统接入、地址转码、socket 建立和流装配。复用现有 stream engine，不新增一套 TCP 数据轮询。 | 应用显式构造后端；将 `ffi.c`／原生构建输入留在后端及其显式链接配置。`oros.net` 和 HTTP 均不反向依赖后端。 |
| `oros.tls`（P4）及独立 TLS provider 制品 | `oros` 内的 `oros.tls` 只保留 provider 无关的公开契约。TLS 执行、AWS-LC shim、原生构建配置、C 符号和 provider 选择进入独立 CJPM 模块，候选名 `oros_tls_awslc`。 | `oros.http` 不导入 `oros.tls`。应用显式把 TLS 装配到 HTTPS；适配器只依赖两侧的公开接口。不默认创建 provider，不在 `oros` 的 manifest 声明 TLS archive。 |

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

**`WS-03` 的实现前项：收拢 adopt 事务。** `LinuxStreamEngine.adopt` 当前先调用 `ol_stream_from_fd`，再建 binding 和调 `ProviderEngine.bindStream`；宿主在 `attach` 前就可拒绝，现路径没有收回 native 包装的 `finally`。进入 `attach` 后回滚会调 `LinuxStreamAdapter.shutdown`；`ol_stream_release` 释放包装引用，不是 POSIX `close`。另有宿主提交后才构建 `StreamViews` 的失败窗口。新连接获取路径不能把任意 adopt 抛错当作“fd 从未转交”。须在提交前准备可交付外观和包装，绑定成功前由装配方回收；提交后只走 provider 关停。验收须区分 attach 前拒绝、attach 后提交拒绝、提交成功与停止竞争；用一次关闭和 fd 复用断言防止双关。以上是待修的实现条件，不是现有 `adopt` 的保证。

## 3. HTTP 边界、TLS 选配及关闭

**客户端。** `oros.http` 接收 URL 与请求，复用 `oros.url` 做语法解析；HTTP 负责 scheme、authority、默认端口、请求目标及重定向政策，不新建第二个通用 URL。一个小的 HTTP 连接装配接口只接受已验证的 origin 与原操作预算，返回协议可用的有所有权双工能力（`DirectReader`、`DirectWriter`、`DirectResource`）。明文适配器注入 `TcpDialer`，用 `DirectStream` 的方向和终态方法实现该接口；现有 `DirectStream` 不是 `DirectResource` 的名义子类型，不做强转。默认仅配置明文路由；`https` 没有安全装配时在 DNS／拨号前拒绝，重定向后同样重新按 scheme 选择，不把 HTTPS 送给明文适配器。

**服务端。** HTTP/1.1 连接处理接收已接受、已转交的双工能力；监听、TLS 握手与协议选择留在外层装配。调用方在作用域内运行连接处理；连接由处理者或其连接池拥有，监听器独立关闭。HTTP 不要求读侧 shutdown 或 TLS 的 `close_notify`；TLS 的关闭政策由 TLS 层兑现。HTTPS 装配须在交给相同 HTTP 核心前完成证书／主机名检查；未启用 HTTP/2 时只协商受支持的协议，不将不认识的 ALPN 当 HTTP/1.1 使用。

**流式 body、所有权与进度。** 请求 body 以可读能力和长度／重放政策描述，明确一次性或可重开；多次尝试不偷用已经移交的一次性 body。响应 body 是连接池借用的释放点：读至消息末尾并验证 framing 后才可回池；提前关闭、截断、读错或无法在原预算下安全排空时终结自有连接，不误回池。借用的下层遵循 `leaveOpen=true`：只停止并收拢自己提交的请求，不关闭它以催醒；已显式转交的连接由新所有者在终态下释放一次。清理不吞原 `Exception`／`Error`。

**错误和预算。** TCP FIN、RST、空请求分别处理；暂不可读不会发布 EOF。保留 `IOException.transferred`、`nativeStatus` 和原原因，只在对应层对计数负责。HTTP body 计数不含 framing；TLS 明文计数不含密文或握手字节。TLS 适配若无法证明精确明文前缀、停止及真实退役，就不能提供此 `DirectWriter`／`DirectReader` 接口，也不能假造计数或把 TLS 包装成第二个 TCP 宿主。绝对截止时刻、取消令牌与宿主 scope 不被重试、重定向、解析和握手重置；额外阶段限额只能收紧同一 `ClockDomain` 的预算。trace／event 属于网络和协议层，不进 `IOOptions`。

## 4. 从固定 Wirestack 树拆出的接线

| 上游接线点 | Oros 改造 |
| --- | --- |
| `src/http/client.cj` 的 `StdNetTransportFactory()` 默认分支，`src/http/server.cj` 的 stdnet listener | 移除默认构造。HTTP 只用注入的连接能力；连接和监听按 §2 装配。 |
| `src/http/{server,tls}.cj` 直连 TLS engine，`src/internal/http1/{tls_client_pipeline,http2_connection_pool}.cj` 牵入 HTTP/2 | HTTP/1.1 核心不带 TLS config、TLS rotation、ALPN 或 HTTP/2 pool。保留协议中立的请求解析和连接复用，用 P4 侧装配 HTTPS。 |
| `src/http/websocket.cj` 借 TLS engine 的随机和哈希，`src/http/file_handler.cj` 直连 `http_files` | 两者都不参加首批明文 HTTP 构建。WebSocket 的密码能力后续单独显式选用；文件服务独立选择构建输入。 |

## 5. 链接证据与验收边界

`WS02-LINK`：Linux x86_64，Cangjie Daily `1.3.0-alpha.20261126001016`、CJPM `1.3.0-alpha.11`。基线为 Oros 提交 `8ca02c476ce0597d2de8345955549c01e896068d` 的 `core/src`；另加临时 `oros.net`／`oros.http`、一个独立 FFI 模块和三个消费夹具。这是本地一次性探针；源码树不含探针脚本或原始日志，不能仅从 checkout 复跑。取得留存的 `probe.sh` 后，可校验 SHA-256 `14edbc1bf92d1ad705d1d1f45b90f2361be5816c7239321e8aee91bda4032caf`，再复制脚本到空工作目录，用指定 SDK 运行 `bash <scratch>/probe.sh <oros-checkout> 8ca02c476ce0597d2de8345955549c01e896068d`。

| 探针 | 已观察结果 |
| --- | --- |
| 命名与可见性 | `cjpm init --type=static --name oros.tls` 拒绝点号根名；正例由 `oros.http` 调 `internal package oros.http.codec`，负例诊断明确拒绝同模块兄弟 `oros.net` 和模块外消费者导入它。 |
| 静态模块，未选／显式选配／缺归档 | 未生成探针 archive 时，独立消费者运行 `PASS plain`，`nm` 与 `readelf -d` 无探针或 TLS 相关符号／库。依赖独立 FFI 模块而缺 archive 时，构建明确拒绝 `ws02selected`。生成 archive 后，显式消费者运行 `PASS selected`，最终 ELF 定义 `ws02_selected_native`。 |
| 模块级 combined，独立二进制消费 | 以 `oros = "dynamic"` 生成 `liboros.so`，消费目录提供 `oros/liboros.so` 与同目录 `.cjo`，不提供源码和子包 `.a`；`bin-dependencies.path-option` 指向该 `oros/` 目录。消费者运行 `PASS plain`，最终 ELF 的 `DT_NEEDED` 含 `liboros.so`，未见探针／TLS 原生库。未过滤的根库确实包含 `oros.testing` 符号。 |
| combined 反例 | 仅给同模块新增无 HTTP import 的 FFI 子包 `oros.tls` 并配置 archive；再次构建后，`liboros.so` 的动态符号表出现 `ws02_selected_native`，证明不能把可选 provider 放进 `oros` 子包。 |

探针证明的是选配链接图和可见性，不是网络实现、TLS 明文进度或 combined 发布资格。生产 `WS-03`／`WS-04`／`WS-05` 仍须在同源码实际产物上重跑：明文端到端不带 TLS、已启用 HTTPS 使用真实 provider、缺 provider 时显式拒绝，并独立通过网络和平台资格。`WS-02` 不改变 `SUPPORT.md` 或发布清单。
