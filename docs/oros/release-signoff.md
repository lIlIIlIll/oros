# Linux x86_64 Daily 发布复核：归档 `1d0cd5a8`

本页保留上一归档的裁决；更换冻结输入后，不沿用此签收。[限定平台首版交接](first-delivery.md)给出接收方应校验的包及同轮证据。

**裁决对象：Linux x86_64 / Cangjie Daily `1.3.0-alpha.20261126001016`。** 基线为 `9e62e2ab5e67e83ae3db9335ee2a92402130d763`；以下资格属于冻结的整改源码与新归档，不属于原 HEAD。旧候选 `2b14dc1d…` 的 188 项核心测试、184 个场景与 95 行矩阵未用作新候选的通过依据。

**本轮结果：1,079 项适用义务通过，原定 20 项不适用，0 项未关闭。** [V2 完整 1,099 行裁决](../../evidence/daily/oros-evidence-1d0cd5a8-v2/current.tsv)逐行保留来源、实现、断言、证据、范围、原表与新收据摘要；[排除清单](../../evidence/daily/oros-evidence-1d0cd5a8-v2/nonpass.tsv)没有新增排除项。首轮表、原归档及其第一版签收凭据保留原样。

## 逐项索引

每行给出条款、实现、可区分的断言、证据位置、判定和适用界限。`daily/`、`packaging-a/`、`packaging-b/` 指同一个受信资格根；`envelope22/` 是旧候选的独立迁移消费记录。`partial` 表示已观察部分条件但仍可构造反例；不是测试进程失败。P4、其他平台或 SDK、跨版本 ABI、native combined、TLS 均未入选。

| 范围 | 首轮重审，原始判定不回填 |
|---|---|
| 资格来源、选配、许可和交付 | [发布核验项](audit/release-p0.tsv) |
| Linux 文件及 provider | [M／PR／NE／I 逐项](audit/initial-file-obligations.tsv)；[M25 记录缺席的状态不变量](audit/m25-retirement.md) |
| 基础、托管 I/O、测试设施和 FS | [逐项](audit/initial-managed-obligations.tsv) |
| 文件与流共享宿主、进程和进程工具 | [逐项](audit/initial-stream-proc-obligations.tsv) |
| 工具、序列化、配置与配置应用 | [逐项](audit/initial-data-obligations.tsv) |
| URL、HTTP、网络与显式系统解析器 | [逐项](audit/initial-network-obligations.tsv)；`tests/supplemental/resolver-overlap.sh` 的补证与原始门的顺序重放区分 |

六张表共 1,099 个唯一 ID；原判 1,018 `pass`、50 `partial`、7 `not-run`、4 `fail`、20 `n/a`。这是**首轮记录**，含当时已有的补证，不是待签制品的成绩单。尤其 `PKG-PURE` 的初判只证明了链接选择；规范 §2.2 第 1 项还要在无相应可用 provider 的环境重新构建。

| 本轮范围 | 通过 | 原定不适用 |
|---|---:|---:|
| 发布、许可、选配 | 15 | 0 |
| Linux 文件和 provider | 118 | 5 |
| 基础、托管 I/O、测试与 FS | 234 | 2 |
| 共享宿主、流、进程及工具 | 187 | 2 |
| 数据、配置与应用 | 208 | 9 |
| URL、HTTP、网络及解析器 | 317 | 2 |

P1-11 不是一个运行标记：从 358 行前置表中核验全部 351 项适用义务、同源文件 M1–M36 及三个独立门收据，生成[派生记录](../../evidence/daily/oros-linux-x86_64-daily-1d0cd5a8/signoff/derived/p1-exit.log)，再回放全表。文件 M1–M36 不授予 TCP 或 OS pipe。

**独立复审。** 未参与相应整改的复审者分别检查了终结时钟、文件和流的退役、内存与分配、进程与网络、配置应用和发布边界。最终审查席在冻结输入上[独立运行交付包 `replay.sh`，退出 0](audit/independent-signoff.txt)，重算出同一份裁决；还核对了补证的 62 份实际文件、173 个引用和四个真实 loader 路径。两次打包不仅清单相等，95 项实物也逐项相同。最终独立复审不以原候选曾通过为依据。

## 已发现的签收缺口与判定条件

- **ProviderEngine 的终结时钟**：原反例是在首次 close 的期限检查中令 `Clock.now()` 抛错；若先读钟再锁存，将跳过必要释放。现在先拒绝外域参数，合法终结先锁存再读取时钟；重入可观察到 `Closed`。`src/core/src/io/engine_test.cj:terminalClockFailureRetiresBeforeObservation` 分别验证 Async 重复观察同一 `Exception`、Direct 保留原 `Error`，两者均不再接纳数据、禁止排空，只 close/shutdown 一次，重复 close/abort 不再读钟。已封存同绑定请求与其他绑定可等待，仍可能依赖本次停止的请求另有具名反例。

- **M11／PR13**：旧 `three-observers` 确实取消了 B，旧 `m11-seal` 确实在封存后加入第四人，但两次运行不能合成一次。新 `m11SealObservers` 使用同一 read、三位已等待的观察者、B 的取消和封存窗口内的第四位观察者。四个 `await` 各自核对实际结果、作用域的取消位和完成状态；B 的下一 I/O 另查 `Cancelled(0)`。宿主是否提前交接恢复与观察者何时返回分开核验。
- **M25／PR27**：扣留可信记录时，若 `shutdown()` 异常退出也必须打开退出见证，不能把异常当作仍在等待。新夹具用 `finally` 标记两种退出。有限 watchdog、真实放行和永久缺席的条件证明分别见上表。
- **I1**：`Operation.finish` 的调用点数量不是结果对象数量。普通已接纳、委托前失败和终结路径分别计同代、同一结果对象的首次写入及正常返回。一次终结多投影：预留 close 和 abort 各一，已 Closed 后的新调用不产生新接纳。
- **Resolver shutdown**：两个先后调用获得同一错误不能证明并发。`tests/supplemental/resolver-overlap.sh` 在原资格 CJO／归档上构造一位发起者和一位加入者均已进入真实等待点的窗口；每个调用返回时断言物理 destroy 已完成一次，第三次顺序重放独立检查。不把数值 HTTP 对端资格授给通用连接尝试策略。
- **CSV**：`Options(maxItems, maxTextBytes)` 原来只约束读取。现在生成相同的记录行数与解码字段预算，标题亦计入；外部消费同时验两端的恰好达限与超限。无整份输出字节数承诺。
- **配置 HTTP 应用的双故障**：对真正的已路由 socket 先完成 `close`，才向调用端返回 EIO。定长超限的正文全部被读到，响应可归还，二次错误在关闭客户端时显现；截断必须丢弃传输，二次错误在归还响应时显现。独立对端、真实关闭、准确前缀、两条有序诊断和 OS 退出 `4`／`3` 同时是验收条件。
- **测试发现**：旧门对 `oros.testing` 报 EMPTY，不能为源码里存在的断言授证。将 `scriptedAdapterFailureDoesNotCommitAnAttachment` 移至 `_test.cj`；门还要求原始日志出现该具名成功，不接受只增加总数。
- **公开错误类型**：`docs/oros-io/interfaces.md` §4 规定可模式匹配的 `IOErrorKind` 和强类型 `IOException.kind`；整数常量不是该 API。正例须编译并匹配公开枚举，负例须不能以任意整数伪造类别；原生状态码、停止先后、错误身份与已传输字节仍须保留。
- **类型化错误复审的反例**：有零码的后因会在观察时抛参数异常，掩盖首因；`Int32.Min` 曾与 seek 私有码碰撞。工厂现在逐项拒绝零码和负总进度，seek 另带标签。`stream-cause-reset` 实际从同一操作两次取得首因，保留 `-77/71/2`、后因 `-88/5/1` 和 `-7/0/0`；独立验证 `Int32.Min` → `Other(0)`、native 72，并用 `p2-seek-range` 验真正的越界仍不移动游标。`SR-LATE-CAUSE` 缺少任一新见证即拒绝。
- **选配**：`tests/supplemental/bytes-absent.py` 在白名单根里实际链接和运行归档 bytes 消费者，另用 `--direct-cjc` 排除包管理器。这里的缺席指消费者没有可链接／可加载的 OpenSSL、zlib、数据库驱动；不声称官方 `cjpm` 自身没有内嵌 zlib。
- **单字节分配**：撤回在通用 `ByteView[]` 上逐次 pin 的方案；只对五类同步读端采用 `byteAt`。各 4 轮 × 64,256 次实际读取均校验内容，热命中分配为零、GC 为零，对照装箱版本均产生分配；`writeByte` 只签不创建单元素数组，不外推所有标量操作。
- **后因下标**：`Completion.laterCause(i)` 以前会将负数及超出实际长度的下标映射到其他槽。公开 `laterCauseCount` 现在给出已写前缀，越界抛 `IndexOutOfBoundsException`。宿主只遍历该前缀；独立外部调用覆盖长度 0–3、全部 6 个有效位置，以及 20 个越界访问。
- **空传输与注销**：四个 exact/all 入口在开放／已关闭端点及六种选项下均须零次触达时钟、状态和数据端口，另用非空请求验证计数器确实工作。取消回调已进入后，两位注销者均须物理挂起；要看到回调真正返回，不能只看“已进入”标志。
- **证据的失败同样保留**：一次候选 Daily 拒绝了 M33、SR-CLOSE、SR-NOTIFY，另有 `file-probe-surface` 失败，不签收该次运行。枚举类别日志已按协议输出稳定状态码；跨语言资格日志改为整行互斥。硬断连夹具先等通知错误计数达到阈值，再取回同一条成功读取一个字节的记录，避免探针自身提前解除通知。

## 文件描述符复用

`F-SUBMIT-CLOSE` 的最小反例是 Linux 已释放文件 FD、报告 EIO，调用方又用旧编号关闭了另一份文件。`SubmittedClose` 只增加一次不能排除此错。`src/platforms/linux/native/ol_native.c` 的 `OL_OP_CLOSE` 在文件锁内先置 `closed`、清空 `fd`，然后才调用 `close`；最后引用析构只关闭仍持有的非负 FD。托管两套 facade 共用同一已关闭状态。

在签收 Daily ELF 上用 `tests/supplemental/fd-reuse.sh` 立即以可区分的文件占用该编号；若编号已被并发占用，拒绝该次观察，不覆盖它。`p1-close-eio` 的正常、预取消、预超时三例均走真实释放后注入 EIO；`m33` 的八例覆盖两套 facade 的重复 close 和 abort；`shutdown-final` 的五例中含一次未提交 Close 的分配失败回退。三组 16 个替代文件在各自 shutdown 后均核对 inode、内容及无二次关闭。故意多关首个替代文件时，原消费者仍报告 `PASS`、物理释放数仍是 3，新判据却正确拒绝。未将注入 EIO 称为设备自然故障，也未将分开运行的 EIO 和 abort 写成同一次实测。

V2 附卷绑定这四份原始见证，并以[签发前留存的摘要](audit/original-reviewed-pins.txt)固定六张首轮表。逐项结论与第一版相同，只有 `M33` 增加判别证据，并据此重算 P1 前置。附卷只更新签收工具和证据，不替换产品、SDK 或三门结果。

[V2 独立重放原始输出](audit/independent-signoff-v2.txt)：退出 0；六张原表与签发前摘要一致，原 62 份补证未改，新增四份 FD 日志均绑定同一资格 ELF 和归档。

## 发布决定

本地可分发归档（本地 `dist/oros-linux-x86_64-daily-1d0cd5a8/oros-linux-x86_64-daily.tar`，不入 Git）含 217 个普通成员，35,778,560 字节。`oros` 为 `0.1.0`，`oros_linux` 为 `1.0.0`，不虚构统一版本。冻结了 301 个不同的构建输入；Daily 的 189 个具名核心测试、184 个场景、95 行矩阵全部通过；两次生产构建的 95 项实体逐项相同。迁移后四个纯 combined 消费者实际装载归档中的 `liboros.so`，另一个静态进程消费者显式选配 Linux provider。隔离构建的 bytes 消费端在两种模式均拒绝全部八种可选链接。

| 独立信任对象 | SHA-256 |
|---|---|
| 归档 | `1d0cd5a854b603744cdb5e7a37c8701893394595b79fdba1d7e00e1e58c6599b` |
| 三门锚 | `ce72b4adbd7805af264e259dd7f35b42cf1fe17b280587ab093fa2fd104d1528` |
| [公开收据](../../evidence/daily/oros-linux-x86_64-daily-1d0cd5a8/receipt.json) | `464ee9c2cbfc994ffc8a5cf88880025018d2d60cb23dd1b37e14a5718c2cb263` |
| 第一版 62 项补证索引／[逐项裁决凭据](../../evidence/daily/oros-linux-x86_64-daily-1d0cd5a8/signoff/attestation.json) | `4629d715f0896f68e890b27422d1d53c218a4ce3dd03201bfad41e13a49f4658`／`952eac0114cba01ae312632dcaeabda48eaf896a452ed68783fb46befeb60a08` |
| V2 [66 项原始补证索引](../../evidence/daily/oros-evidence-1d0cd5a8-v2/evidence-index.json) | `4236f01989795fb584a6cc4aa8c084e3ff4380099414f58267dbe3f1f94675cd` |
| V2 [逐项裁决凭据](../../evidence/daily/oros-evidence-1d0cd5a8-v2/attestation.json) | `9e25cddc4b4d4a59cfa6a2f3505c607c665fa48534bb0f762ea9d400586c59d5` |

性能保留[完整 168 批及两侧各四个独立进程](../../evidence/daily/oros-linux-x86_64-daily-1d0cd5a8/benchmarks/summary.tsv)。本轮混合程序的进程中位数：UTF-8 读标量 `587→618 ns/op`，128 段路径规整 `98.0→155.9 µs/op`，4 KiB 定位读 `287.9→329.5 µs/op`（基线→候选）。只链接两版实际路径库，以同一负载单独重放，另得 `127.5→126.6 µs/op`，[保留全部 56 批](../../evidence/daily/oros-linux-x86_64-daily-1d0cd5a8/benchmarks/path-only/measured.tsv)。路径单项未复现混合程序的差值；不丢弃原测量，不声称加速、无退化或跨机器性能保证。

复核步骤见[签收重放](audit/signoff-replay.md)，安装与 API 见[使用指南](api.md)。原始机器日志私下保留，不随制品发放。此决定只覆盖上述平台、SDK、模块版本和选配范围；不包括对外上传、建 Git 标签、跨版 ABI、其他平台、TLS 或 P4。
