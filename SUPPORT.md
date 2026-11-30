# Oros 支持范围与制品资格

本页只记录**已经实测**的组合。清单里的 `cjc-version` 不是最低 SDK 承诺；未列出的 SDK、平台、架构或构建模式都没有证据，不能据推断为支持。证据组编号见 [PROGRESS.md](PROGRESS.md)，验收口径见 [ACCEPTANCE.md](ACCEPTANCE.md)。

## 1. 已验证的基线

| 项 | 值 | 证据 |
| --- | --- | --- |
| SDK | Cangjie Daily `1.3.0-alpha.20261126001016`（cjnative） | 每个证据组保存的 `sdk.txt` |
| 目标三元组 | `x86_64-unknown-linux-gnu` | `platform.txt` / `sdk.txt` |
| 主机 | Linux x86_64 | `platform.txt` |
| 构建方式 | `cjpm build`，兄弟路径依赖，无根工作区 | 各包 `cjpm.toml` |
| 原生工具 | C17 编译器、`ar`、Bash、GNU `timeout`、Python 3 | `validate.sh`、`validate_packaging.sh` |
| 说明 | 安装的 SDK 根目录属于本机环境，不进制品 | — |
| 制品可复现 | 同源码在任意目录构建得到逐字节相同的制品；不内嵌本机路径 | `E-P0-010` |

## 2. 纯库组合

这些包不加载原生 provider，也不启动线程。下表每一行都有独立的消费方可执行项目：`validate_packaging.sh` 当前 14 项，最终链接上均未出现 provider 符号。表中 `oros.fs` + `oros_linux` 适配器一行**需要** provider，属实验形态。

| 包 | 验证内容 | 证据 |
| --- | --- | --- |
| `oros.bytes` | 视图、重叠复制（含跨 2 GiB 分块）、存储缓冲、比较与搜索 | `E-P0-002`、`E-P0-003`、`E-P0-004` |
| `oros.time` | 时钟域身份、`MonotonicInstant` 运算与跨域拒绝、`SystemClock` | `E-P1-008` |
| `oros.path` | 22 行词法矩阵、11 行 join、NUL 拒绝 | `E-P0-005` |
| `oros.concurrent` | 取消两种胜序、作用域、限额、Channel | `E-P0-006` |
| `oros.text` | 码点切片、字节偏移、ASCII 转义 | `E-P0-006` |
| `oros.io`（同步部分） | 能力接口、`MemoryStream`、`BytesReader`、`ByteQueue`、整段工具、UTF-8 文本层 | `E-P1-010`–`E-P1-012` |
| `oros.testing` | 脚本化读写、假时钟 | `E-P1-013` |
| `oros.io`（内存管道） | `pipeAsync`／`pipeDirect`：背压、双槽、半关闭、异常终结、已发布 peek | `E-P1-014` |
| `oros.fs`（纯库面） | 后端选择、缺失后端可断言、未声明模式在打开前拒绝 | `E-P1-022` |
| `oros.fs` + `oros_linux` 适配器 | 打开既有文件、精确失败进度、跨 facade 共享游标、`Busy(0)` 同向拒绝、幂等关闭 | `E-P1-023` |
| `oros.binary` | 显式字节序定宽读写、规范 LEB128、位域、有界游标 | `E-P2-001` |
| `oros.text.fmt`／`text.parse` | 按码点宽度、溢出报错、定点；值加精确偏移与结构化问题 | `E-P2-001` |
| `oros.iter`／`algorithm` | 惰性组合、稳定排序不改写输入、分组与分块 | `E-P2-001` |
| `oros.env` | 值为快照的 `Environment`、`Args` 不切分 shell 字符串 | `E-P2-001` |
| `oros.encoding` | hex／base64／percent／form，严格拒绝非规范输入 | `E-P2-002` |
| `oros.serialization`／`json` | 插入有序值树、严格访问器、限额；严格 JSON 解析与保序渲染 | `E-P2-002` |
| `oros.cli` | 显式参数数组、长短选项、`--` 终止、类型化访问与派生用法 | `E-P2-002` |
| `oros.url` | RFC 3986 引用解析与回渲染、组件表、拒绝与「空 vs 缺失」 | `E-P3-003` |

以上是**库层**支持：构建和运行通过。它们不是 API 稳定性承诺。

**注入面现状（`P0-02` 记 partial）：** `EngineProbes` 与全部 test-only 构造参数已移除，负编译场景 `probe-surface` 锁定“命名钩子不存在”。完成存储的拒绝能力仍可达：`CompletionStorage.prepare()` 在分配点调用，外部实现抛错即复现旧钩子的效果。该接缝同时是有意义的生产策略（有界池可以拒绝），因此按 `partial` 记录：命名注入面已关闭，分配点接缝保留并在本页明示。

**已知代价：** M20 的“已接纳未派发”窗口不再可固定，矩阵如实标为 `partial`。

`oros.json` 当前只表示整数：带小数或指数的 JSON 数字会被拒绝，而不是四舍五入到最近的整数。这是一个刻意的范围限制，不是缺陷。

## 3. Linux 文件 provider（实验）

`linux` 模块仍是原型名 `oros_linux`，原生归档由 `linux/build_native.sh` 单独构建，消费方必须显式链接。

| 项 | 状态 | 证据 |
| --- | --- | --- |
| 正常归档只含 `ol_native.o`，真实引用 `pread`／`pwrite`／`close` | 通过 | `E-P0-001` |
| 缺显式 archive 时构建失败 | 通过 | `E-P0-001`、`E-P0-007` |
| Async／Direct 定位短传输、共享游标、关闭 | 通过 | `E-P0-001` |
| 注入回归 M1–M36 全绿 | 通过（指定 Daily） | `E-P1-006`、`E-P1-007` |
| NE06 单桥“暂不可写 → 对端断连” | 已验证：同一 engine 上两个独立 completion 在暂不可写期间同时排队并各结算一次，随后真实 `EPIPE`，binding 退役且 `Joined=1` | `E-P1-016` |
| NE12 初始化中途停止与监听退役次序 | 已验证（`E-P1-017`） |
| libuv、TCP、OS pipe、process | **未实现** | [ROADMAP.md](ROADMAP.md) |
| Linux 以外平台或架构 | **无证据** | — |
| STS 1.1.3 | **不批准**（外部线程收尾崩溃） | `docs/oros/native-io.md` §12 |

## 4. 不支持或未定义的行为

- 未在本表列出的 SDK 版本；`cjc-version` 字段不是支持声明。
- 未启用 `oros.io.native` 时，不得期待任何原生 I/O 路径可用；纯库路径不受影响。
- `oros.testing` 只用于测试；生产包依赖它属于违约。
- 本页不覆盖尚未实现的包（`oros.fs`、`oros.process`、`oros.net`、`oros.url`、`oros.http`、`oros.csv`、`oros.toml`、`oros.config`、`oros.log`、`oros.term` 及全部 `P4` 包）。
- 没有任何 CLOSED-libuv／TCP／OS pipe／process 证据；这些属于 `P2-03`–`P3-01`，当前不应被当作可用。

## 5. 制品资格记录（`P0-03`）

每条证据组的 `evidence/` 目录保存同一份源码对应的清单与制品摘要；下面的对应关系来自本轮实际运行，而不是推断。

| 项 | 记录 | 值 |
| --- | --- | --- |
| 编译器 | `evidence/sdk.txt` 第一行 | `Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)` |
| 目标 | `evidence/sdk.txt` | `Target: x86_64-unknown-linux-gnu` |
| 平台 | `evidence/platform.txt` | `Linux x86_64` |
| 构建工具 | `evidence/cjpm.txt` | `cjpm` 随该 SDK 提供 |
| 源码绑定 | `evidence/sources.sha256` | 清单摘要写入 `PROGRESS.md` 的证据行 |
| 制品绑定 | `evidence/artifacts.sha256` | 归档、各消费方二进制与 `cjpm.lock` 的摘要 |
| 未选配路径 | `missing-native.log` | 缺显式 archive 时构建失败，错误文本被断言 |
| 已选配路径 | `linux-file` | 显式链接 archive 后构建运行 |

**未选配与已选配必须分别验证。** `validate_packaging.sh` 先构建纯库消费方并断言最终链接中不含 provider 符号，再在缺 archive 时要求构建失败，最后用 archive 构建 Linux 消费方并检查 `ol_engine_take` 存在。三者跑在同一轮里，任何一步失败都不会产出摘要。

**什么才算支持。** 只有同时满足以下条件的组合才列为支持：`sdk.txt` 与 `platform.txt` 与声明一致；`sources.sha256` 能被 `sha256sum -c` 验证；`artifacts.sha256` 覆盖归档与二进制；外部消费方实跑。`cjpm.toml` 的 `cjc-version` 只是清单字段，不是支持声明。Linux 以外平台、STS 1.1.3、未启用的构建模式都没有证据，因此不在支持范围内。
