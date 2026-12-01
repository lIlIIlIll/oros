# Wirestack 源码与许可盘点

[WS-01](wirestack-migration.md#执行与验收) 的盘点基线。状态：**来源已固定，尚未准入源码**。本文的「复用」「改造」表示迁移候选，不是复制清单、发布资格或对 Oros 自有代码的授权声明。

## 来源锚点

- 采用公开 [Wirestack `main` 快照](https://github.com/lIlIIlIll/Wirestack/tree/d496a242fec98cc3271f8f71b5a79a3aba60feea) `d496a242fec98cc3271f8f71b5a79a3aba60feea`，Git tree `7f2b70689a95545625a0bd762eacb4519889ef05`。`git ls-remote` 确认公开 `main` 指向该提交；按 SHA 获取的 `cjpm.toml` 和 `LICENSE` 与该树逐字节一致。后续按 SHA 取材，不跟浮动分支。
- 原参照 `d7b193351fb9572aa2fa931a7cd8e53bc7ed67f5` 与公开快照已分叉，其 SHA 的公开原始 `cjpm.toml` 返回 404。选公开树还保留了已合入的[请求限额与 HPACK 工作量约束修订](https://github.com/lIlIIlIll/Wirestack/commit/35fda9b09af6bb4cfe1c2428145502625369e4c0)；不为减少迁移量而回退旧实现。公开 `0.1.0` 标签落在 `196b2f1c16d9c0a55a6c1a4b3eb647555e39b8b8`，不是本盘点的源码版本。
- 所有 Wirestack 路径均相对于固定树。用 `git ls-tree -r --name-only d496a242fec98cc3271f8f71b5a79a3aba60feea -- src native third_party examples fuzz` 复核逐文件归属。固定树无子模块或符号链接。未使用工作区改动或生成制品。

## 源码和回归映射

`src/` 共 318 个 `.cj` 文件；下表按文件名区分非 `_test.cj` 与 `_test.cj`，不是测试用例数。组内仍须在提取提交逐文件指明去向，不能整目录复制。

| `src/` 来源（互不重叠） | 非测试 | 测试 | 去向与取舍 |
| --- | ---: | ---: | --- |
| 根目录 `.cj` | 23 | 0 | **改造／替换**。网络值和事件、HTTP 请求与 body、TLS 契约按所属包拆出；不用根包门面、平行共享字节／时钟／取消类型或整套旧 transport。 |
| `net/`、`internal/{common,connector,resolver}/` | 18 | 20 | **复用协议，改造后端**。迁移地址、DNS 编解码与解析策略、连接尝试的实现和对应回归。TCP／UDP／Unix 分开核对；重点映射 `dns_wire_test.cj`、`dns_resolver_test.cj`、`happy_eyeballs_test.cj` 和 socket 回归。 |
| `internal/{transport,transport_stdnet}/` | 18 | 25 | **改造／不直接导入**。作用域、精确进度与退役以 Oros 为准；内存与 `std.net` 适配器不是生产精确 TCP 路径。读写、停止和生命周期断言移植到公开 Oros 接入路径；原 `std.net` 实现专属断言仅作参考。 |
| `http/`、`internal/{http1,http_model}/`、`internal/` 根目录 `.cj` | 52 | 49 | **复用 HTTP/1.1 协议，改造组合层**。从 `head_parser_test.cj`、`chunked_test.cj`、`response_reader_deadline_test.cj`、`connection_pool_test.cj` 与 facade 测试选回归。拆出 TLS、HTTP/2、默认 transport 与文件服务接线；CookieJar／PSL、multipart、Upgrade、WebSocket、代理独立选用。 |
| `internal/http2/` | 25 | 26 | **单独评审与验收**。保留 frame／HPACK／流控的回归映射；RFC 表的通知见许可表。不能通过搬入 HTTP/1 pool 文件隐式把 HTTP/2 纳入首批。 |
| `internal/http_files/` | 1 | 0 | **按能力选用**。C FFI 只跟文件服务；测试在 `http/file_handler_test.cj` 和 `tools/tests/fixtures/http_files/`，不进入 HTTP 基础链接。 |
| `tls/`、`internal/{tls_engine,identity,trust,platform}/` | 20 | 16 | **P4 选配，改造 transport 与 provider 装配**。复用握手、证书身份、信任及 pump 的公开行为回归；按目标选择平台实现，不据平台目录授予资格。 |
| `gzip/`、`sse/`、`observability/` | 11 | 14 | **不纳入首批**。保留回指；分别评审数据限额、流生命周期和日志所有权。上游 notices 将 gzip 标成 Apache-2.0 自有实现，不引入 zlib。 |

`examples/` 有 51 个文件，可选取明确映射的消费测试；`fuzz/` 有 10 个语料文件，逐条核对出处和再分发范围后才允许提取。上游发布工作流、任务和证据日志、基准工具、预编译归档与测试私钥不随源码导入。需要的 TLS 测试身份用来源明确的测试夹具；keylog 测试路径不得进入生产 provider。上游 STS 1.1.3 的运行记录只作回归线索。

## 原生构建与依赖

根 `cjpm.toml` 的 `[dependencies]` 与 `cjpm.lock` 的 `[requires]` 都为空。这只说明没有 CJPM 包依赖；Linux 清单仍显式链接三套 FFI 归档及 `stdc++`、`pthread`、`dl`、`m`。`build.cj` 在构建、测试和发布等入口通过 `tools/build_native_dependencies.py` 分派；Oros 按能力新建构建输入清单，不移植整套 hook。

| 上游输入 | 构建来源和归档 | Oros 准入边界 |
| --- | --- | --- |
| `native/resolver/{linux,windows,apple}/` | `tools/build_resolver.py` 及平台脚本，系统解析接口，`libwirestack_resolver.a`；Windows 清单另链 `ws2_32` | 由 `oros.net` 按平台选用；仅审 Linux 首个目标，Windows／macOS／iOS 模拟器配置不转移资格。 |
| `native/http_files/` | `tools/build_linux_http_files.py`，Linux C shim，`libwirestack_http_files.a` | 文件服务单列；默认 HTTP 不带此归档。 |
| `native/tls/aws_lc/` | `tools/build_tls_provider.py` → `tools/build_linux_tls_provider.py`；C/C++、CMake、`ar`、`ranlib`。shim 与 AWS-LC `libssl.a`、`libcrypto.a` 合入 `libwirestack_tls_provider.a` | 仅作为 `P4-01-tls` 的 Linux 候选。构建时另验证 clean source tree、ABI、编译选项和最终 archive；不导入测试 keylog 开关到生产配置。 |
| `.github/workflows/clean-cangjie-build.yml`、`tools/docs/`、`tools/tls_provider_poc/` | 前两者的文档链外取 cjdoc／yjson；PoC 清单另列 Mbed TLS 与 OpenSSL | 不导入上游工具链、补丁和 PoC；它们不是上述三个生产归档的依赖。 |

## 已识别许可证与再分发材料

| 对象与一手来源 | 本轮核对 | 导入／再分发要求 |
| --- | --- | --- |
| Wirestack 自有代码、原生 shim 及自有测试：[根 `LICENSE`](https://github.com/lIlIIlIll/Wirestack/blob/d496a242fec98cc3271f8f71b5a79a3aba60feea/LICENSE)、[第三方声明](https://github.com/lIlIIlIll/Wirestack/blob/d496a242fec98cc3271f8f71b5a79a3aba60feea/THIRD_PARTY_NOTICES.md) | Apache-2.0；根未见独立 `NOTICE`。第三方文件不能按根许可一并归类。 | §4：向接收方提供许可全文，显著标明修改过的文件，保留适用的版权、专利、商标和归属声明；随发行保留适用第三方声明。导入记录绑定上游 SHA、源路径和 Oros 目标路径。 |
| AWS-LC [v5.5.0](https://github.com/aws/aws-lc/tree/991e67ff4cf04df4dd89e407f8b920c6936cb56a) | 标签指向 `991e67ff4cf04df4dd89e407f8b920c6936cb56a`；上游 tree `ae54cd9455f9630451d505855afe808a9f028b25` 与 `provider.json` 相符。已重算构建脚本对 `commit\n`、`tree\n` 的身份摘要；它不是归档摘要。`third_party/aws-lc/{LICENSE,NOTICE}` 两文件与该提交上游字节一致。 | `Apache-2.0 OR ISC` 只覆盖 AWS-LC 自有新文件，不能代替 BoringSSL、OpenSSL 等材料的许可。随含 AWS-LC 的源码包或静态链接制品保留完整 `LICENSE`、`NOTICE` 和适用的嵌入声明；按实际编入的材料复核。 |
| [Public Suffix List](https://github.com/publicsuffix/list/blob/3955e3ec29b94c3cca7bd4509c5f14a7c0959e26/public_suffix_list.dat) 及 `src/internal/http_model/public_suffix_data.cj` | [MPL-2.0](https://www.mozilla.org/en-US/MPL/2.0/) 覆盖快照和生成表。快照除发行添加的 `VERSION`／`COMMIT` 注释块外与上游提交字节一致；固定树上的 `generate.py --check` 通过，元数据、许可摘要与生成表相符。 | 保持 MPL 文件独立，不把生成表混入自有文件；如采用，随分发提供快照、元数据、生成器、生成源和完整 MPL 声明。只发可执行形式时仍提供对应的 MPL 源码并告知取得方式（§3.1–3.4）。首批不选 CookieJar 时，不带入 PSL 或其生成表。 |
| HPACK 静态表和 Huffman 表：`src/internal/http2/hpack_{core,huffman}.cj` | 源码明确引用 [RFC 7541 Appendix A／B](https://www.rfc-editor.org/rfc/rfc7541.html)；Wirestack 第三方声明未列该项。 | HTTP/2 提取前确认表和测试向量的衍生范围；提取的 RFC Code Components 依 RFC 版权告知及 [IETF Trust §4](https://trustee.ietf.org/documents/trust-legal-provisions/tlp-5/) 保留 IETF 归属与适用 BSD 条款，不由 Apache-2.0 声明覆盖。 |

## 导入前还要关闭什么

1. Oros 当前 Git 树没有仓库级许可文件。先明确 Oros 自有代码的许可及第三方目录、逐文件修改标记和制品声明的放置方式；本盘点不替 Oros 选许可证，也不把两项目重新授权为同一许可。
2. 首批提取 PR 须给出精确的源文件／测试／目标路径清单和随附声明。出处不明的语料、证书、RFC 摘录不随迁移；在各自能力启用前补证。AWS-LC 静态制品许可、PSL 对应源码、HPACK 归属各按实际进入的交付物核验，不阻塞不含该材料的切片。
3. 本轮只核源码树、元数据和许可字节；未构建 Cangjie 或 AWS-LC。`WS-02` 的接口与链接设计可以继续；`P2-03` 签收、目标 SDK 的实测与发布证据仍分别按[迁移清单](wirestack-migration.md)执行。
