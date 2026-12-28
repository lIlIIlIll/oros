# Oros 支持范围与制品资格

本页各 E 组只记录对应冻结输入**已实测**的组合。限定平台交付的范围与入口见[首版交付](docs/oros/first-delivery.md)。清单里的 `cjc-version` 不是最低 SDK 承诺；未列出的 SDK、平台、架构或构建模式都没有证据，不能据推断为支持。证据组编号见 [docs/engineering/PROGRESS.md](docs/engineering/PROGRESS.md)，验收口径见 [docs/acceptance/ACCEPTANCE.md](docs/acceptance/ACCEPTANCE.md)。

当前仓库的 Daily 和发布验证脚本要求 Python 3.11+（使用标准库 `tomllib`）。下表仅述历史基线。

## 1. 已验证的基线

| 项 | 值 | 证据 |
| --- | --- | --- |
| SDK | Cangjie Daily `1.3.0-alpha.20261126001016`（cjnative） | 每个证据组保存的 `sdk.txt` |
| 目标三元组 | `x86_64-unknown-linux-gnu` | `platform.txt` / `sdk.txt` |
| 主机 | Linux x86_64 | `platform.txt` |
| 构建方式 | 兄弟路径依赖、显式静态 provider；纯库另验 `[profile.build.combined]` 动态制品的二进制消费 | `E-P0-015` |
| 原生工具 | C17 编译器、`ar`、Bash、GNU `timeout`、Python 3 | `scripts/validate.sh`、`scripts/validate_packaging.sh` |
| Linux 静态进程后端 | 显式选择 `orosProcess=enabled`，使用 glibc 2.34 起提供的 `posix_spawn_file_actions_addclosefrom_np`；不外推 musl 或旧 glibc | `E-P2-087` |
| 说明 | 安装的 SDK 根目录属于本机环境，不进制品 | — |
| 制品可复现 | 同一冻结输入在两个不同目录独立打包，81 项制品逐字节一致；包括纯库的 26 个 `.cjo`、`liboros.so` 和两条应用的可执行文件 | `E-P0-015` |

> 注：上表与下文 E 组记录对应各自历史实测版本（`1.3.0-alpha.20261126001016`）；依 [D-062](DECISIONS.md#d-062接受最新-130-cjnative-daily-sdk)，后续验证使用最新 Linux x86_64 GNU `1.3.0`（`cjnative`）Daily（如 `D-060` 实测的 `1.3.0-alpha.20261221001010`），以各证据组 `sdk.txt` 为准，不外推未测版本。

## 2. 纯库组合

导入纯库不加载原生 provider，也不启动后台任务；使用闹钟或异步管道等能力可以启动托管任务。`scripts/validate_packaging.sh` 的纯库消费方最终链接不含 provider 符号；显式选择 `oros_linux` 的 File／Stream 消费独立验证。`E-P0-012` 在常规打包之上覆盖 `combined-bytes` 和 `combined-pure-io`，共 18 个目标。

| 包 | 验证内容 | 证据 |
| --- | --- | --- |
| `oros.bytes` | 视图、重叠复制（含跨 2 GiB 分块）、存储缓冲、比较与搜索 | `E-P0-002`、`E-P0-003`、`E-P0-004` |
| `oros.time` | 时钟域身份、`MonotonicInstant` 运算与跨域拒绝、`SystemClock` | `E-P1-008` |
| `oros.path` | 22 行词法矩阵、11 行 join、NUL 拒绝 | `E-P0-005` |
| `oros.concurrent` | 取消两种胜序、作用域、限额、Channel | `E-P0-006` |
| `oros.text` | 码点切片、字节偏移、ASCII 转义 | `E-P0-006` |
| `oros.io`（同步部分） | 能力接口、内存介质、整段工具、UTF-8 文本层；五类视图的有效期及两类容器实际增长拒绝后的原实例恢复 | `E-P1-011`、`E-P1-012`、`E-P1-025`、`E-P1-050` |
| `oros.testing` | 脚本化短传输、假时钟；经真实宿主驱动的单请求晚完成、先封存后退役、作用域释放。仅用于静态测试消费，不在纯库 combined 制品中。 | `E-P1-013`、`E-P1-051` |
| `oros.io`（内存管道） | `pipeAsync`／`pipeDirect`：背压、双槽、半关闭、异常终结、已发布 peek | `E-P1-014` |
| `oros.fs`（纯库面） | 后端选择、缺失后端可断言、未声明模式在打开前拒绝 | `E-P1-022` |
| `oros.binary` | 显式字节序定宽读写、规范 LEB128、位域、有界游标 | `E-P2-001` |
| `oros.text.fmt`／`text.parse` | 按码点宽度、溢出报错、定点；值加精确偏移与结构化问题 | `E-P2-001` |
| `oros.iter`／`algorithm` | 惰性组合、稳定排序不改写输入、分组与分块 | `E-P2-001` |
| `oros.env` | 值为快照的 `Environment`、`Args` 不切分 shell 字符串 | `E-P2-001` |
| `oros.encoding` | 内存 hex／base64／percent／form，严格拒绝非规范输入 | `E-P2-002` |
| `oros.serialization`／`json` | 插入有序值树、严格访问器、限额；内存 JSON 解析与保序渲染 | `E-P2-002` |
| `oros.cli` | 显式参数数组、长短选项、`--` 终止、类型化访问；`usage(program, command)` 从显式声明生成帮助，不需要派生宏 | `E-P2-002` |
| `oros.url` | RFC 3986 引用语法（显式十进制端口限 0..65535）、渲染、相对解析和规范化；静态及纯库 combined 外部消费 | `E-P3-003`、`E-P3-022` |

以上为历史库层验证，不是 API 稳定性承诺。

**当前源码入口（不附加发布资格）。** 编码的 `…Stream` 入口基于 `Reader`／`Writer`，收独立的输入和输出字节预算；JSON 的 `parseFrom`／`renderTo` 读写整份 UTF-8 文档，仍使用 `Value` 树及结构限额。显式 `ValueMapping`／`Field` 不需宏。CLI 另外提供子命令与补全。CSV／TOML 使用整段文本；TOML 渲染另有输出字节限额。见 [API 手册](docs/oros/api.md) 和[独立消费示例](examples/README.md)。

新增编码流／JSON 流示例是静态独立消费入口，与第 5 节的四个具名 combined 消费者分开；旧工具应用整段读取文件不代证流式 API。

**注入面现状（`P0-02`，`E-P0-011`／`E-P1-029`／`E-P2-038`）：** 公开 `ProviderEngine` 构造只接受 limits 与 clock。正常消费不能命名 `CompletionStorage`、传入 `storage:` 或调用资格构建的 `hostLedgerForQualification`／`hostCallsForQualification`。拒绝注入和账本观察只编入 core 单测或独立验证构建；普通制品不链接对应 native 探针。

**M20：** `E-P2-037` 以 `@When[test]` 栅栏固定已派发／未发布与已接纳／未派发两个窗口；矩阵在文件资源范围内 `pass`，不增加生产公共钩子。

首版签收的 `oros.json` 采用整数剖面，拒绝小数、指数和超 `Int64` 整数。[D-018](DECISIONS.md#d-018json-保留合法十进制数字的原字面) 的扩展数字契约、宏、算法及原生后端在 [Y08](docs/engineering/PROGRESS.md#yjson-独立恢复点) 另行签收。

**Y08 yjson 归档，已签收。** 限[归档 `3ab24bc8…`](evidence/yjson/yjson-cursor-regression/native-dom-export.tsv)及其冻结源码，Linux x86_64 GNU、Cangjie Daily `1.3.0-alpha.20261126001016`。原生 JSON 制品与 `oros_linux` I/O provider 单独选择；IDN 仅在选择 `oros_json_schema_formats` 时需要 `libidn2`。

| 组合 | 已验证 |
| --- | --- |
| Pure `oros.json`／`Value` | 文本、单字节 Reader、DOM view；短写、预算、异常身份、精确窄化；[数值与流证据](evidence/yjson/yjson-number-and-stream/events.tsv) |
| `ExactNumber` 浮点转换 | [Float32 直接舍入](evidence/yjson/yjson-float-width/events.log)的中点、次正规数和溢出；Float64 的 4,594 个独立数值向量 |
| 编译期宏 | 搬迁后的 `@JsonCodec`／`@Json` V1 与格式中立 `@DeriveValue` 分别实跑；运行时不需要宏动态库 |
| `oros_json_algorithms`／IDN | [Pure](evidence/yjson/yjson-standards/pure.tsv) 2,741 项、[显式 IDN](evidence/yjson/yjson-standards/formats.tsv) 333 项标准向量；两种依赖闭包分别验证 |
| Custom Native／yyjson／加速 | 单独搬迁消费与实际组合均实跑；[C 检查](evidence/yjson/yjson-native-audit/results.log) 区分标量、SIMD、双版本 co-link 与差分 |

该签收不追溯修改首版，也不扩展 Wirestack 或其他平台。发布与复测证据见 [Y08 记录](docs/engineering/PROGRESS.md#yjson-独立恢复点)。

### D-051：归档索引与查询

范围以[修订输入](evidence/p4/p4-d051/accepted.sha256)、[依赖清单](evidence/p4/p4-d051/inputs.sha256)和[逐项裁决](evidence/p4/p4-d051/acceptance.tsv)为准。Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016`。原提交 `914d32ead0` 的 PCRE2 在关闭叠加输入超限时误报 `LimitExceeded`；RX5 只适用于修订后的独立模块，不能把旧二进制标为通过。

| 组合 | 限定范围 |
|---|---|
| 纯库静态及重定位 combined | `oros.numeric` 的精确有理数、整数统计，`oros.db`、`oros.os`、`oros.regex` 的公共协议和值类型；无选配适配符号或系统 SQLite、PCRE2 直接动态依赖 |
| 显式静态 `oros_linux_sqlite` | 系统 SQLite 3.55.0、受信绝对文件名和 SQL；匿名位置参数、逐行消费、事务与池化会话。停止只约束借用，不中断执行中的 SQL |
| 显式静态 `oros_linux_os` | Linux libc `statvfs` 与本地普通文件的咨询锁；非阻塞只指锁争用，不保证路径解析或元数据查询不等待 |
| 显式静态 `oros_linux_pcre2` | 系统 PCRE2-8 10.49、UTF/UCP 解释器。引擎使用两字节内部链接，可能早于适配器设置的 1 MiB 编译上限拒绝。关闭后两个匹配入口均先报 `IllegalStateException` |

[应用与限制](docs/oros/api.md#归档索引与查询d-051)。上述动态依赖结论针对非测试应用和纯库，不是对 SDK 内嵌实现的排除声明。不含 native combined、远程锁语义、其他平台或正式性能。

### D-050：资源复用与指标

[专项输入](evidence/p4/p4-d050/selected.sha256)及[依赖清单](evidence/p4/p4-d050/inputs.sha256)限 Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016`、纯库源码静态和重定位 combined 消费。[接口与限制](docs/oros/api.md#资源复用和指标d-050)及[逐项裁决](evidence/p4/p4-d050/acceptance.tsv)。

- `oros.cache`：按条数限容的 LRU，写入 TTL 惰性过期，不接管值。
- `oros.pool`：同步工厂和销毁，显式租约、有界 FIFO、可停止的借用与排空。取得槽位和出队一起生效；不抢占已接纳的工厂或租约。
- `oros.metrics` 和 `oros.metrics.prometheus`：整数采集、固定桶、有界注册和快照到 Prometheus 0.0.4 文本。应用负责传输与采集周期，不含动态标签、HTTP 服务或监控后端；独立解析器仅用于验证。

不扩展首版、其他平台、native 组合或性能资格。

### D-049：版本化打包

[独立验收](evidence/p4/p4-d049/acceptance.tsv)限 Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016` 和[冻结输入](evidence/p4/p4-d049/selected.sha256)。[使用方式及格式限制](docs/oros/api.md#版本化打包与抽样d-049)。

| 组合 | 通过范围 |
|---|---|
| 纯库源码静态及重定位 combined | `glob`、`semver`、`uuid`、`random`、`hash`、`compress` 协议与限额、`archive` 普通文件 USTAR 和 ZIP32 Store。纯库不拉入系统 zlib。 |
| 源码静态显式选配 | `oros_linux_zlib` 静态适配器动态链接系统 `libz.so.1`（实测 zlib 1.4），同步单成员 gzip、zlib、裸 DEFLATE 和 ZIP32 方法 8。`bundle` 的 UUID v4 另选 Linux 熵源。 |

不含 native combined、其他格式、平台或正式性能结论；不追溯改变首版。详见[验收记录](docs/engineering/PROGRESS.md)。

## 3. Linux 显式静态后端

`linux` 模块名固定为 `oros_linux`，原生归档由 `src/platforms/linux/build_native.sh` 单独构建，消费方必须显式链接。

| 项 | 状态 | 证据 |
| --- | --- | --- |
| 生产归档含 `ol_native.o` 和 `ol_stream.o`，真实引用 `pread`／`pwrite`／`close`，无测试探针符号 | 通过（归档形状，不授予流资格） | `E-P2-053` |
| 缺显式 archive 时构建失败 | 通过 | `E-P0-001`、`E-P0-007` |
| Async／Direct 定位短传输、共享游标、关闭 | 通过 | `E-P0-001` |
| `oros.fs` + `oros_linux` 适配器 | 打开既有文件、精确失败进度、跨 facade 共享游标、`Busy(0)` 同向拒绝、幂等关闭 | `E-P1-023` |
| 注入回归 M1–M36 全绿 | 通过（指定 Daily） | `E-P1-006`、`E-P1-007` |
| NE06 单桥“暂不可写 → 对端断连” | 已验证：同一 engine 上两个独立 completion 在暂不可写期间同时排队并各结算一次，随后真实 `EPIPE`，binding 退役且 `Joined=1` | `E-P1-016` |
| NE12 初始化中途停止与监听退役次序 | 已验证（`E-P1-017`） |
| Linux TCP 与 OS pipe stream | P2-03 技术资格通过；Linux x86_64、指定 Daily、显式正常静态 archive | `E-P2-059`，[逐义务证据](docs/oros/provider-resource-kinds.md#7-义务实现断言证据) |
| Linux 进程管线 | `P2-04` 通过，限本表 Daily 与正常静态选配；启动、退出、捕获、回收及制品资格分别核对 | `E-P2-087`，[逐项义务](docs/acceptance/TRACEABILITY.md#p2-04-进程管线义务) |
| Linux 工具链应用 `process_tool` | 有界文件／JSON 到两段真实进程；实际退出与回收分开；不选 `oros.term` | `E-P2-089` |
| Linux 网络栈 | 正常静态数值 TCP、UDP 报文、显式系统解析、明文 HTTP/1.1；HTTP 核心可无网络或 TLS 独立消费 | `E-P3-030`；不含 HTTPS 或 native combined |
| 配置与网络应用 `config_http` | 显式 TOML 来源、数值 IP 明文客户端、65536 字节解码上限；不使用系统解析或 TLS | `E-P3-031` |
| libuv | 未取得后端资格 | [ROADMAP.md](ROADMAP.md) |
| Linux 以外平台或架构 | **无证据** | — |
| STS 1.1.3 | **不批准**（外部线程收尾崩溃） | `docs/oros/native-io.md` §12 |

## 4. 不支持或未定义的行为

- 未在本表列出的 SDK 版本；`cjc-version` 字段不是支持声明。
- 原生 I/O 由调用方显式依赖 `oros_linux` 并链接 `liboros_linux_native.a`；进程另启用 `orosProcess=enabled`。未选 provider 时仍可使用纯库。
- `oros.testing` 只用于测试；生产包依赖它属于违约。

## 5. 制品资格记录（`P0-03`）

每条证据组的 `evidence/` 目录保存同一份源码对应的清单与制品摘要；下表记录所列历史运行中的对应关系，不适用于未重新冻结、验证的候选输入。

| 项 | 记录 | 值 |
| --- | --- | --- |
| 编译器 | `evidence/sdk.txt` 第一行 | `Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)` |
| 目标 | `evidence/sdk.txt` | `Target: x86_64-unknown-linux-gnu` |
| 平台 | `evidence/platform.txt` | `Linux x86_64` |
| 构建工具 | `evidence/cjpm.txt`、`evidence/cc.txt` | 本次为 CJPM `1.3.0-alpha.11`、GCC `16.2.1 20260810`；三门记录均经核对 |
| 源码绑定 | `evidence/sources.sha256` | 清单摘要写入 `docs/engineering/PROGRESS.md` 的证据行 |
| 制品绑定 | `evidence/artifacts.sha256` | 归档、各消费方二进制与 `cjpm.lock` 的摘要 |
| 规范交付 | `evidence/daily/oros-specification.tar`、`evidence/specification.sha256` | 十四篇提案按原相对目录交付，另附六篇补充页、许可与第三方声明；解包逐文件复核 |
| 发布复核 | `release-anchor.json`、`daily-pass.sha256`、两份 `packaging-pass.sha256` | 由 `scripts/release_runner.py` 记录三个实际退出码为零的门；独立复核原始事件、重算矩阵与两份制品字节。签发方式见[发布账本](docs/oros/release-ledger.md#4-复现方式)，使用者须信任并保管外部锚点。 |
| 漏装归档 | `linux_file-missing-native.log`、`process-missing-native.log` | 显式选择 provider 但缺 archive 时构建失败；这不是未选择 provider 的纯库路径 |
| 已选配路径 | `linux-file`／`linux-mixed` | 显式链接 archive，同一外部消费方同时操作实际文件与 OS pipe |
| 纯库 combined | `combined-bytes`、`combined-pure-io`、`combined-url`、`combined-http-core` | 四个独立消费者均实际链接 `liboros.so`；26 个公共 `.cjo`，无 `oros.testing` 或 native provider |

**未选配与已选配必须分别验证。** `scripts/validate_packaging.sh` 先验证纯库消费方无 provider 链接，再验证缺 archive 拒绝构建，最后显式链接 archive，检查文件与流原生符号并运行外部消费方。任一步失败都不会产出制品清单。

**什么才算支持。** 只有同时满足以下条件的组合才列为支持：`sdk.txt` 与 `platform.txt` 与声明一致；`sources.sha256` 能被 `sha256sum -c` 验证；`artifacts.sha256` 覆盖归档与二进制；外部消费方实跑。`cjpm.toml` 的 `cjc-version` 只是清单字段，不是支持声明。Linux 以外平台、STS 1.1.3、未启用的构建模式都没有证据，因此不在支持范围内。
