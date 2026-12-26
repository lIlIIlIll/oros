# 选配 AWS-LC：Linux x86_64 原生交付证据

`src/providers/tls/build_native.sh` 接受离线 AWS-LC 源码和一个新产物目录。验证和编译使用同一份私有复制品：重算完整 Git 树，脏树或已有产物直接拒绝。`liboros_tls_awslc.a` 合并 Oros shim、静态 SSL 与 crypto。`licenses/` 含 Oros 和 AWS-LC 的许可与通知。不分发测试共享库、证书、私钥或 keylog。构建信任 Linux 加载器、`/usr/bin` 和 Oros checkout；直接运行入口，不通过未清理的第三方 launcher。

入口只清理**启动后的**构建环境，不是对恶意加载器的隔离机制。调用方必须从可信外层进程以干净的 loader 环境启动；入口见到 `LD_PRELOAD`、`LD_AUDIT` 或 `LD_LIBRARY_PATH` 即拒绝，已被加载进进程的代码不能靠 Bash 撤销。

| 证据 | 实测 |
|---|---|
| [来源与选项](../../evidence/wirestack/wirestack-d011-awslc-linux-x86_64/build-inputs.txt) | `0058686c…` 是 `commit\ntree\n` 的 SHA-256；`85e1d285…` 是六个固定 CMake 开关、来源与两份 shim 输入的构建指纹，不是归档摘要 |
| [制品字节](../../evidence/wirestack/wirestack-d011-awslc-linux-x86_64/SHA256SUMS) | `liboros_tls_awslc.a` SHA-256 为 `2f661736eb72b90f557fa6a9ebdfa6d7d2ae0006765c50befce3767120d8af75`，404 个成员。独立 C 程序校验 ABI 1、v5.5.0、来源与构建指纹、随机能力、禁用 keylog 和实际 ClientHello；最终 ELF 的 `DT_NEEDED` 只有 `libm.so.6` 和 `libc.so.6` |
| [真实 TCP 互操作](../../evidence/wirestack/wirestack-d011-awslc-linux-x86_64/interop.txt) | Python 系统 TLS 服务端与 Oros native 客户端分进程；TLS 1.2 (`http/1.1`) 和 TLS 1.3 (`h2`) 各六组：DNS/IP 正确时精确二进制回显；错根、错 DNS、错 IP 在握手时分类拒绝；相同完整载荷后区分双方 `close_notify` 和无通知的 TCP EOF |
| 发布门拒绝 | 注入无效 `PATH` 工具、`BASH_ENV`、`PYTHONPATH`、编译器和 CMake 配置仍由干净环境构建；现存目标、错误源树、非 ELF、系统 `libcrypto`、制品与内置清单一同被换、外部清单缺许可证均拒绝 |

复跑：先对照[同轮 Oros 输入](../../evidence/wirestack/wirestack-d011-awslc-linux-x86_64/sources.sha256)，再在磁盘工作目录执行：

```bash
src/providers/tls/build_native.sh "$AWS_LC_SOURCE" "$WORK/tls-release"
python3 tests/consumer/interop/tls_native_interop.py "$WORK/tls-release" evidence/wirestack/wirestack-d011-awslc-linux-x86_64/SHA256SUMS
```

互操作检查以独立保留的清单为准，不信任归档自报的摘要。不同工具链的产物须建立自己的可信清单。截断结果证明 native 仍需输入而 TCP 已结束，不是 native 错误码或 Cangjie 传播的资格；协商出 ALPN 不证明 HTTP 协议可用。受管会话另见 [TLS 切片](wirestack-tls.md)。

**自适应 ALPN（ABI 2）。** [正式离线构建](../../evidence/wirestack/wirestack-d011-awslc-alpn-linux-x86_64/build.txt)重新验证固定 AWS-LC 树。[归档清单](../../evidence/wirestack/wirestack-d011-awslc-alpn-linux-x86_64/SHA256SUMS)绑定 C 头、库及许可证。严格 ALPN 仍是默认；可选入口只用于客户端，TLS 票据按该策略分区。使用新入口需同版 managed FFI 和 ABI 2 归档，不能与 ABI 1 混装。[12 个 native 对端场景](../../evidence/wirestack/wirestack-d011-awslc-alpn-linux-x86_64/interop.txt)与[22 个选值用例](../../evidence/wirestack/wirestack-d011-awslc-alpn-linux-x86_64/alpn.txt)区分真正遗漏 ALPN 与对端发出 `no_application_protocol`；无第二次握手、明文回退或证书拒绝后的 HTTP 字节。自适应连接池和代理内的自适应接管不在这份证据内。

**增加内存信任快照入口后的归档。** 旧清单仅适用于旧 ABI 输入。带 `oros_tls_engine_import_system_pem` 的同源[清单](../../evidence/wirestack/wirestack-d011-awslc-ca-linux-x86_64/SHA256SUMS)中归档摘要为 `3a1e54d199ec213989a293d03a4ca5f1b1bed2108a2f211c4642cc3f9bf72577`；[shim 输入](../../evidence/wirestack/wirestack-d011-awslc-ca-linux-x86_64/build-inputs.txt)、[12 项原生回归](../../evidence/wirestack/wirestack-d011-awslc-ca-linux-x86_64/interop.txt)、[受管 CA 对端](../../evidence/wirestack/wirestack-d011-system-trust/https.txt)分别绑定，不用新清单验证旧归档。

**服务端候选预检。** [两轮离线构建](../../evidence/wirestack/wirestack-d011-awslc-native-jn/run.txt)使用同一固定 AWS-LC 树，独立 ABI 探针与全部七项交付摘要一致；归档、头、构建清单及许可证逐字节相同。该轮只复现 AWS-LC 原生选配制品，不代签托管／Linux combined 的生产装配。匹配的[真实 TLS 1.2/1.3 对端](../../evidence/wirestack/wirestack-d011-proxy-tickets-jj/tickets.txt)验证无效候选不影响旧票据、新代不接收旧票据；不是运行中服务端配置发布证据。
