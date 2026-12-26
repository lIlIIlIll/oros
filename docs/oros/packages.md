# Oros 包边界与依赖

> 设计记录（冻结输入）。本文面向库设计者、实现者与评审者，只确定职责、依赖和布局；公开签名以 [API 手册](api.md) 和源码为准，本页不虚构完整签名。

入口：[全库设计与阶段出口](design.md)、[平台接入依据](platform.md)、[共享基础契约](foundations.md)。

## 1. 生产包职责与阶段

所有名称均带 `oros.` 前缀。依赖列只表示设计中的直接 Oros 生产依赖，`—` 表示无此类依赖，不表示不用 std。
首期八项的依赖以[基础依赖图](design.md#2-基础依赖图)为唯一图示；其他项在表中列出。
P1 为首期主线，P2 为工具开发链及纯库支撑，P3 为网络和应用配置链，P4 按需求启用。

| 包 | 固定职责与分工 | 直接 Oros 生产依赖 | 阶段 |
| --- | --- | --- | --- |
| oros.bytes | ByteView、存储层可增长／分段缓冲、字节比较搜索；不含流状态与关闭 | [见基础依赖图](design.md#2-基础依赖图) | P1 |
| oros.time | 单调时钟、绝对截止时刻、Duration 互操作、可注入时钟 | [见基础依赖图](design.md#2-基础依赖图) | P1 |
| oros.path | 纯路径解析、组合、词法规范化；不解析真实文件或符号链接 | [见基础依赖图](design.md#2-基础依赖图) | P1 |
| oros.text | 标准 String 上的纯扫描、Unicode／UTF-8、转义和视图工具 | [见基础依赖图](design.md#2-基础依赖图) | P1 |
| oros.concurrent | 取消通知、任务作用域、Channel、背压、并发限额和通用完成设施 | [见基础依赖图](design.md#2-基础依赖图) | P1 |
| oros.io | Sync／Direct／Async 能力、短传输、精确进度、流缓冲与生命周期 | [见基础依赖图](design.md#2-基础依赖图) | P1 |
| oros.fs | 文件的 `oros.io` 能力实现及可信父目录内的单文件读取、发布；目录管理、真路径、`FileInfo`、临时目录直接用 `std.fs`；watch／mmap／锁按后端声明。设计见 [fs.md](fs.md) | oros.path、oros.io、oros.bytes | P1 |
| oros.testing | 脚本化 I/O、错误／短传输注入、fake clock、退役和资源断言 | [见基础依赖图](design.md#2-基础依赖图) | P1 |
| oros.io.native | 可选 Native Engine provider：OS 等待、命令与完成队列、通知桥、native buffer 与原请求退役 | oros.io、oros.bytes、oros.time、oros.concurrent | P1，可选 |
| oros.binary | 大小端、定宽数、varint、位字段和二进制游标；不管理存储所有权 | oros.bytes | P2 |
| oros.text.fmt | 格式化策略，不承担输出或全局终端状态 | oros.text | P2 |
| oros.text.parse | 数值解析、解析位置和结构化错误 | oros.text | P2 |
| oros.collection | 有明确收益的容器与只读视图（已交付 `LinkedHashMap`、`Vector`、`LinkedHashSet`、`BitSet`、`PriorityQueue`、`BoundedDeque`、`MultiMap`、`MultiSet`、`BiMap`；[API 手册](api.md#集合容器与算法增量d-061)），复用标准 Iterable；[专项设计及契约](collection.md) | — | P2-01-collection（D-060 已签收；D-061 C1–C5 95/103 pass、1 partial、7 stale） |
| oros.iter | 标准迭代协议上的组合 | — | P2 |
| oros.algorithm | 搜索、排序、一次分组／计数及集合算法（含 D-061 C4 增量 `distinct`/`groupBy`/`countBy`/`union`/`intersect`/`difference`），不要求专用容器 | oros.iter | P2（D-061 C4 `stale`：2026-12-25 分派变更待复审） |
| oros.env | 环境变量、启动参数、系统目录及可注入环境视图 | — | P2 |
| [oros.process](process.md) | 子进程、标准流、管线、捕获限额、退出结果和取消 | oros.path、oros.env、oros.bytes、oros.io、oros.time、oros.concurrent | P2 |
| oros.encoding | hex／base64／URL 编码，内存和流式转换 | oros.bytes、oros.io、oros.text | P2 |
| oros.serialization | 格式无关的精确值、类型映射、字段策略和编码／解码协议 | oros.bytes、oros.io | P2 |
| oros.json | 共享 Pure JSON 文法、类型化 codec、DOM、位置、限额和流式接入 | oros.serialization、oros.io、oros.bytes、oros.binary | P2 |
| oros.cli | 子命令、类型化参数、帮助、错误和补全；参数输入可显式提供 | oros.text、oros.text.fmt、oros.text.parse | P2 |
| oros.term | 终端样式、显示宽度、提示和进度；由应用选择启用 | oros.text、oros.text.fmt、oros.io | P2，可选 |
| oros.net | 地址、DNS、TCP／UDP、连接策略、socket 选项；UDP 保留报文边界 | oros.io、oros.time、oros.concurrent、oros.bytes、oros.binary、oros.text、oros.fs.capture | P3 |
| oros.url | URL 值、解析和操作 | oros.text、oros.text.parse、oros.encoding | P3 |
| oros.http | 请求／响应、流式 body、客户端和服务端基础 | oros.net、oros.io、oros.url、oros.time、oros.concurrent、oros.bytes、oros.binary、oros.encoding、oros.text、oros.text.parse、oros.text.fmt、oros.crypto；gzip 使用 oros.hash | P3 |
| oros.csv | CSV 解析生成、位置与限额 | oros.text、oros.serialization、oros.io | P3 |
| oros.toml | TOML 解析生成、位置与限额 | oros.text、oros.text.parse、oros.serialization、oros.io | P3 |
| oros.config | 来源合并、显式优先级、类型转换、校验与来源追踪 | oros.text、oros.serialization | P3 |
| oros.log | 小型结构化日志契约、字段与上下文；sink／格式器分离 | oros.time、oros.text.fmt | P3 |
| oros.os | 文件系统空间、咨询锁的公共协议，不公开原生句柄 | oros.path | P4 |
| oros.crypto | 成熟 provider 的摘要、密钥与安全随机接口；不自创密码算法 | oros.bytes | P4 |
| oros.tls | TLS provider、连接与资源生命周期；由 HTTPS 等显式启用 | oros.crypto、oros.net、oros.io、oros.time、oros.concurrent、oros.bytes、oros.text、oros.env、oros.fs.capture | P4 |
| oros.random | 可复现随机源、采样、分布和 shuffle；不冒充安全随机 | — | P4 |
| oros.uuid | UUID 值、解析和格式化；安全生成显式接入，不用普通 random 回退 | oros.bytes、oros.binary、oros.text、oros.crypto（仅协议） | P4 |
| oros.semver | 版本解析、比较和格式化 | oros.text | P4 |
| oros.hash | 非密码散列、校验和和增量计算 | oros.bytes、oros.binary | P4 |
| oros.numeric | 规范有理数和精确整数统计，复用 BigInt 和标准排序 | — | P4 |
| oros.cache | 线程安全 LRU、按条数限容、可选写入 TTL，使用标准集合 | oros.time | P4 |
| oros.pool | 实物及等待容量、租约、空闲过期、封存和排空 | oros.time、oros.concurrent | P4 |
| oros.glob | 路径匹配，不隐式遍历文件系统 | oros.path | P4 |
| oros.regex | 受限 UTF-8 模式、字节区间和捕获快照 | — | P4 |
| oros.compress | 压缩／解压流及成熟 native provider | oros.io | P4 |
| oros.archive | USTAR／ZIP32 容器与条目语义，不与压缩算法合并 | oros.binary、oros.bytes、oros.path、oros.io、oros.hash、oros.compress（仅协议） | P4 |
| oros.db | 同步驱动、作用域会话、事务、位置参数和逐行结果；驱动单独发布 | oros.pool、oros.time、oros.concurrent | P4 |
| oros.metrics | 整数计数、仪表、直方图、有界注册和快照 | — | P4 |
| oros.metrics.prometheus | 纯快照到 Prometheus 文本，不负责传输 | oros.metrics | P4，显式导入 |

采用 `oros.text.fmt`／`oros.text.parse`，原建议的根级 fmt／parse 名称映射至这两个 text 子包，不保留根级别名。

DNS 与 TLS 共用模块内 `oros.fs.capture`，按普通文件大小及调用方预算读取并探测增长；不引入 Linux I/O 宿主。WebSocket 与 SSE 共用模块内 `oros.text.utf8` 的首字节分类，分别拒绝和替换非法序列。`oros.crypto` 只定义能力；Linux 熵源、系统 libcrypto 与 AWS-LC 均须显式选用。
平台公开包固定为 `oros.os`；平台实现细分属于后端内部组织，不为它另列一组公开包。

网络包组采用 Wirestack 实现，公共职责和选配关系仍按本表与下节划分；参见 [D-011](../../DECISIONS.md#d-011采用-wirestack-实现由-oros-交付网络包组) 和[迁移清单](wirestack-migration.md)。

## 2. 非核心依赖与可选集成

下列边不计入纯库默认依赖闭包。应用选择某项集成后，才接入相应 provider 或适配层；本轮不命名尚未设计的集成包。

| 主包／能力 | 可选 Oros 集成 | 第三方／系统 provider | 宏构建依赖 | 测试依赖 |
| --- | --- | --- | --- | --- |
| oros.config | fs／env／cli／json／toml 来源，调用方显式指定优先级 | 由来源实现声明 | config.deriving，P3 可选 | oros.testing，仅测试 |
| oros.log | io sink，独立格式器 | 由 sink 声明 | — | oros.testing，仅测试 |
| oros.http | tls，用于显式 HTTPS 能力 | 经资格验证的 TLS provider | — | oros.testing，仅测试 |
| oros.archive | ZIP Deflate 条目显式传入编解码器 | `oros_linux_zlib` 选配系统 zlib；Store 不链接 | — | oros.testing，仅测试 |
| oros.uuid | v4 显式传入安全随机源 | 具体熵源独立选配 | — | oros.testing，仅测试 |
| oros.metrics.prometheus | 应用取得文本后自行选择传输与采集周期 | — | — | oros.testing，仅测试 |
| oros.crypto／oros.tls | 应用显式启用 | 成熟密码／TLS provider，如 OpenSSL；ABI 和许可单独验证 | — | oros.testing，仅测试 |
| oros.compress／oros.regex／oros.db | 应用显式选择 provider／驱动 | `oros_linux_zlib`、`oros_linux_pcre2`、`oros_linux_sqlite` 分别选配，不假定 ABI 通用 | — | oros.testing，仅测试 |
| oros.os | 应用显式选择文件系统能力 | `oros_linux_os`，仅 libc | — | oros.testing，仅测试 |
| oros.serialization／oros.cli | 无强制宏依赖 | — | serialization.deriving／cli.deriving，P2 可选 | oros.testing，仅测试 |
| oros.json | 纯算法、显式 Native 后端、Schema 扩展格式分别选配；见 [准入索引](yjson-intake.md) | 仅所选 Native 后端或系统格式依赖 | 独立 `oros_json_macros` 的 JSON 宏，Y05 | oros.testing，仅测试 |
| oros.fs／oros.net／oros.process | 按能力选择原生后端；可显式选择 oros.io.native | 系统调用与自有 C FFI，受平台资格约束 | — | oros.testing，仅测试 |
| oros.http 文件服务 | `HttpFileRoot`／`HttpFileUpload` 由应用实现；Linux 可选 `oros_linux_http_files` + `liboros_http_files_native.a` | 无第三方依赖；本地文件系统系统调用 | — | oros.testing，仅测试 |

下表为带 `oros.` 前缀的三个通用派生宏包；依赖是可选构建边，不是主包的生产反向边。JSON 专用 `@JsonCodec`／`@Json` 通过独立宏制品提供，只调用 `oros.json` 公开的版本化生成契约，不代替格式无关的字段映射。

| 宏包 | 职责 | 构建期使用的公共能力 | 阶段 |
| --- | --- | --- | --- |
| oros.serialization.deriving | 按字段策略生成序列化映射 | std.ast、oros.serialization 的公共契约 | P2，可选 |
| oros.cli.deriving | 生成类型化参数与子命令绑定 | std.ast、oros.cli 的公共契约 | P2，可选 |
| oros.config.deriving | 生成类型化配置映射与校验绑定 | std.ast、oros.config 的公共契约 | P3，可选 |

运行时主包不反向依赖宏包；定义宏的包不消费自身宏。普通派生宏可用不代表 stdx.effect 的编译器机制可由纯库替代。

`oros_json_algorithms` 依赖 `oros.json`，在公开视图上提供 Schema、Path、Pointer、Patch 与 Merge Patch；Path 和 Pointer 的整数通过 `oros.text.parse` 读取。`oros_json_backends` 定义高级后端契约，原生原语、显式加速安装、Custom Native、yyjson 和依赖 `libidn2` 的扩展格式为各自制品。任何选项都不由导入 `oros.json` 自动启用；它们不链接进 `oros_linux` 的文件／流引擎，也不把上游 yjson 包作为运行时依赖。具体支持由 Y05–Y08 独立验收。

**文件服务的可选制品。** `oros.http` 只定义 `HttpFileRoot`／`HttpFileUpload`／`HttpFileStream`，不链接文件归档。Linux 使用组合或独立文件 Provider 打开可信根；显式选配 `oros_linux_http_files` 时在整个依赖闭包设置 `--cfg=orosProcess=disabled,orosHttpFiles=enabled`（若另选进程则同时开启），链接 ABI 2 的 `liboros_http_files_native.a` 与既有 `liboros_linux_native.a`。默认构建不选择上传桥接或选配归档；`tests/interop/websocket` 示范选择与真实 HTTP 消费。

**实施边界。** 下载已切换到 [D-033](../../DECISIONS.md#d-033描述符相对获取使用既有文件-provider-的普通仲裁) 的文件 worker，采用普通接纳、原权威退役及保留的关闭。上传开始从同一根取得真实租约，取得独立描述符后不再延长根的生命周期；暂存创建、写、`fsync`、发布仍由选配归档在调用线程执行，不宣称获得 Direct worker 的停止上界。支持范围及独立签收见 [SUPPORT.md](../../SUPPORT.md)。

### 2.1 纯值操作的依赖成本

本版保留已声明的生产依赖，接受以下包级闭包成本：

- `oros.url → oros.encoding → oros.io → oros.concurrent／oros.time`。
- `oros.config → oros.serialization → oros.io → oros.concurrent／oros.time`。

它们表示纯 URL 解析或内存配置合并也会引入 I/O 基础包，不意味着执行这些操作就创建线程或加载原生 provider。
本轮不把 encoding／serialization 的内存核心与流式适配拆成新包；
若要缩小这一闭包，须另行修订核心协议与上层流式接入的分工，不能把当前依赖描述成不存在。

### 2.2 可选 provider 的发行门槛

可选性须在实际构建和最终制品中成立，不能只以源代码没有 import 为证据。
发布前须核对 cjpm 的打包及链接模式，包括 combined 等模式对子包产物的合并，
并用以下独立消费场景验收：

1. 只导入 `oros.bytes`，在没有 OpenSSL、zlib 和数据库驱动的环境中仍可构建。
2. 使用 HTTP 核心而不启用 TLS，不强制链接 TLS provider；P3 不因此声称已提供完整 HTTPS。
3. 引入一个外部 provider 或数据库驱动，只使用公开接口即可接入，不使用兄弟包 internal 或特殊测试权限。
4. 使用 bytes 与纯内存 io 而不启用 `oros.io.native` 时，制品不链接 libuv；只有显式选择该 provider 才引入原生制品。
   `oros.io.native` 依赖 io／bytes／time／concurrent，绝不出现 io 或基础包反向依赖 native 或 testing 的边。

这些是实施及发行前置条件，不是已经完成的构建或链接验证。

## 3. 包布局与公开接入

### 3.1 存储、文本与流

ByteQueue、MemoryStream、BytesReader 与 UTF-8 流包装器继续归 `oros.io`，不在 bytes／text 复制第二套生命周期。
bytes 的缓冲只提供存储抽象，text 以标准 String 为基础提供纯操作。I/O 既有严格 UTF-8、EOF、错误、关闭、seek 与 peek 语义不改。

### 3.2 标准类型增强与可见性

面向 String／Array 的增强导出为自由函数或 Oros 自有视图／包装类型，不依赖导入后生效的外部直接扩展。
外部类型实现 Oros 接口优先使用拥有类型的包装器；若使用接口扩展，应放在类型或接口所属包，并核对全部继承接口。
“同模块”不是孤儿规则豁免，兄弟包也不能共享 internal。

`oros.fs`／`oros.net` 等与 io／concurrent 依赖明确的公共提供者契约，不能调用兄弟包 internal。
[异步接入责任](../oros-io/async/interfaces.md#27-提供者与宿主接入责任)列出归属登记、停止通知、完成发布、注销和退役能力，
[Native Engine 协议](native-io.md)给出实现这些能力的可选后端路线，
[Provider 接入规范](provider.md)给出注册／完成钩子所属的公共扩展面。
该扩展面已实现，并由 Linux 文件、流、进程与网络后端实际使用；新后端仍须逐项满足该契约，未取证者不得宣称合规。
`oros.io.native` 的 provider 跨包能力同样只走公共接入契约：`internal` 不跨兄弟包，C ABI 与 libuv 类型不向应用暴露。

### 3.3 官方复用与测试

普通包只依赖公开标准能力；不设平行的 String／Array／Option／Range／异常根、GC／弱引用引擎、内部调度器、反射元数据 ABI 或标准宏 ABI。
基础数学、BigInt／Decimal、测试 runner／编译器 mock 和 std.ast 优先复用。普通 fake、断言、对象映射和语法工具仍可在公开能力上实现。
ORM、完整 Web 框架、GUI、AI 框架列为外围生态，不另列 Oros 核心包。

`oros.testing` 使用公开契约，随被测接口同步建设，所有生产包均不得依赖它。
fake clock 同时控制现在与截止唤醒；脚本化 I/O 需要表达短传输、错误前缀、晚完成与退役，不能仅用成功返回值替代状态转换。
复用标准测试运行器，不要求为此修改编译器或另造 runner。
