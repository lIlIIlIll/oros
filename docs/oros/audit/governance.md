# Oros P0–P3：非提案治理文件补读与窄改动

补 分区记录 `Nonproduction-report` 的治理选段。基线 `9e62e2ab5e67e83ae3db9335ee2a92402130d763`；以下定位以本轮所读工作树为准，并核对了相对基线的治理差异。只读源码、索引与断言，未重跑历史 E、示例、构建或发布门。**历史签收、当前源码入口、当前候选实测分列**；候选裁决仍以 `docs/oros/delivery-audit.md` 为准。不改提案、不扩大 P4、不把文件 M1–M36 外推到 TCP／OS pipe。

## 逐文件补读

| 文件 | 覆盖与可复用结论 |
|---|---|
| `PROGRESS.md:1–341` | 1–43 P1-04 历史签收及限制；44–235 历史证据逐行（补原报告未展开的 89–197、199–234，其余均对照）；236–284 日志边界、Native 摘录、P0–P4 状态；285–341 进程设计评审／复审、应用设计及恢复。没有复验各 E 的制品或运行。 |
| `TRACEABILITY.md:1–208` | 全部九节：依赖/前置、P0/ByteView、P1 能力、P2–P4 范围、八项工具应用、11 项 app、PROC 和当前验证入口；记录所列门，不继承旧 pass。实际模块图已改对，无需重改。 |
| `SUPPORT.md:1–98` | 五节全读：宿主/SDK、静态纯库、显式 native、未选范围和制品资格；文件与流、技术资格与复现分开。历史 81 件/26 CJO 不用于本候选。 |
| `IMPLEMENTATION_PLAN.md:1–98` | P0–P4 表、Linux 进程策略与两个应用出口全文；前置是验收依赖，不是模块 import；不把计划语句改成候选完成。 |
| `docs/oros/release-ledger.md:1–114` | 补齐五节，包括原报告未亲读的待证项与复现/声明；I1–I3 历史映射降格已完成，当前判据单列。保留旧锚点，不复签。 |
| `examples/README.md:1–168` | 唯一受版本管理的 README（无根 README）；各示例、命令、两条真实应用及配置上限全读；Busy 表述已改，独立管道作用域仍过度描述现有断言。 |
| `AGENTS.md:1–50`、`ACCEPTANCE.md:1–44`、`ROADMAP.md:1–17`、`DECISIONS.md:1–83` | 均已全文核对。实际 DAG 和 `ClockPort` 已修；宏不反向进入运行时、证据与规范职责分离、P4 边界不变。无需修改规则；若需改 `AGENTS.md` 第 5 行，唯一新增信息是恢复候选应先看 `delivery-audit`。 |
| `docs/oros/delivery-audit.md`、`docs/oros/api.md:1–40` | 前者为当前裁决且 `audit/nonproduction.md` 文件已存在；后者已有源码/combined 选配、编码、JSON、显式字段、TOML、子命令和补全的入口，不在 README 重抄。仅补 `usage`/宏区分及下列证据定位。 |

## 应改的文字（可直接替换；不重写历史数值/摘要）

| 位置 | 最小替换或增补 | 理由／来源 |
|---|---|---|
| `PROGRESS.md:9,242–244,256–258,339` | `本节为 P1-04 的历史签收，限 E-P1-049 对应源码`；标题改 `历史资格缺口：义务追踪摘录`、`历史工作包检查点`；列名 `历史状态`／`当时的下一动作或解除条件`。恢复首条先指向 `delivery-audit.md`，其后才用旧检查点回查。`P1-04 验收记录` 标题锚点保留。 | 首屏已正确提示 `E-P0-015` 仅历史；深链接进旧表仍把整改读成「现行判定」或可直接领取。第 249 行在历史描述可写 `当时的 closeResult；现行对应 prepareTerminal／finishTerminal 与 Completion.forClose／get`，免新读者找不存在的符号。 |
| `PROGRESS.md:138,164`；`SUPPORT.md:29` | 为 E-P1-050 **取消**行加唯一索引 `E-P1-050-cancel`，注明「旧索引 E-P1-050，冻结摘要保持不变」；保留 E-P1-050 **存储**行。`SUPPORT` 同步行证据改显式 `E-P1-011`、`E-P1-012`、`E-P1-025`、`E-P1-050`。 | 两行同名不同清单：取消 `f279077e…`，存储 `acc87bae…`；本分区之外现有引用均指存储。`E-P1-010` 无索引行；三条实际行分别为内存媒介、UTF-8、同步工具。不是分配新证据组。 |
| `PROGRESS.md:67,187–188,277`；`TRACEABILITY.md:78,81` | 移除破表的空行；把 E-P2-005 的第二物理行并入上一行的最后一格，中间用 `<br>`，原文不删。 | GFM 空白或非表格物理行切断此前表，后续证据行没有新表头。保留历史 R1 范围说明。 |
| `PROGRESS.md:198,205,273,276` | :198 首句 `原映射曾列出下列历史事件`（原计数保留，沿用现有 I1–I3 不闭合注释）；:205 `类型化访问器和由显式 Command 声明生成的用法文本`；:273 `历史签收：内存 encoding/JSON、值树、显式 CLI；未覆盖当前流式入口、显式字段映射、子命令与补全。源码入口见 API，候选资格见独立交付审查。` :276 区分历史 CSV parse/render、TOML parse，与当前源码新增 TOML render，不继承 E。 | `无限额流式 JSON 未做` 既不是现行缺口也不是目标。软件能增量 I/O 并受结构限额，不应授予无限额处理。运行时 `usage` 不是 derive 宏。 |
| `TRACEABILITY.md:3,96,106,111,194` | 首段加 `E 组只对应冻结历史输入；候选验证见独立交付审查`；`NIO-FILE` 明确 `I1–I7 见发布账本的现行判据；历史索引不代本轮`。`TOOLS-DATA`、`APP-CONFIG` 用下表源码与历史的区分；末节标题 `当前源码与验证入口`，不要把可运行入口写成已签。 | 保留原工作包与义务 ID，不新增能力包。I1–I3 工作树已改正主题；图已对应清单。 |
| `SUPPORT.md:3,20,30,33,38–43,75,80` | 首屏 `本页各 E 组只记录对应冻结输入已实测的组合；整改候选适用独立交付审查。` 纯库行 `仅导入纯库不启动后台任务或选入原生 provider；调用闹钟、管道等能力可启动托管任务。` 给 `oros.testing` 标静态测试、不进 combined；把 `oros.fs + oros_linux` 行挪到 §3。把 :38–40 历史内容按下表收窄，另加短段 `当前源码入口，非发布资格` 并链接 `docs/oros/api.md`。:75 `原生 I/O 由调用者显式依赖 oros_linux 并链接 liboros_linux_native.a；进程另启用 orosProcess=enabled。` :80 `下表为所列历史运行的对应关系`。 | `core/src/time/clock.cj` 的闹钟和 `core/src/io/pipe_state.cj` 的等待协调实际 `spawn`；纯库不是「调用永不启动任务」。`oros.io.native` 是提案层名字、非实际选项。证据约束放在栏目，不把已选 native 当纯库。 |
| `IMPLEMENTATION_PLAN.md:11,25,41,54,67` | `仅依赖 core（CJPM 模块 oros；从 oros.io 等子包导入）`；内存管道「双工」改为「读写独立槽」；P2-02 出口 `独立验证内存与有界增量 I/O、错误位置和精确前缀，以及显式 argv、用法、子命令和补全；无宏消费独立构建`；P204-REV1 用「下列为当时确定的设计，当前实现的验收入口见 TRACEABILITY」，不写「首次进程验收仍须」；删除 :67 的旧 `若仍先提交再构造` 条件句，保留紧邻的提交前外观构造／所有权要求。 | 实施要求与历史阶段分列；`assembly` 现先有 views 后 attach，文件/无 native 能力不需要独立 `oros_io`。 |
| `docs/oros/release-ledger.md:3,9,13,19,44,48–52,110` | 首句 `记录可追溯的历史发布范围，以及整改候选重新签收所用判据。`；`可声明的范围` → `历史签收范围`；`oros.testing` 注明仅静态测试消费、无 combined；P2 数据行只认旧内存与显式 CLI，派生宏列补 `config.deriving`。历史表的 `当前判定` 改 `历史判定`，不改 `I1–I7 逐项证据入口` 锚点；§5 改 `历史声明措辞`。 | 现有 §3 已把正确次序和 E-P1-018 分开。:65 可补一句 `稳定结果不是公开提交次数的通用见证；未委托与终结列为独立门，不由委托文件读外推`。:67 `BeforeDrain` 是栅栏名，实际矩阵依次匹配 `worker-retired → before-copy destination=XXX → read-copy → ack → after-copy destination=AAX`。 |
| `examples/README.md:3,13,63,72,93`；`docs/oros/api.md:23` | 首段 `历史已验证配置…；当前资格参见支持表／独立审查`。流示例后补 `JSON 的 Reader/Writer 入口仍处理一个完整文档并返回或接收 Value 树；见 API 的结构限额`。CLI 段补 `usage(program, command)` 从运行时 `Command` 生成帮助，不使用 `oros.cli.deriving`（在 API 同样区分）。管道段把「退役已接纳的阻塞读」降成「保留作用域任务返回值或原异常；取消后读槽可继续使用」，除非示例另有判据先证明已接纳且待决。把 Linux 文件段移到「显式选用 Linux 文件和 OS pipe 后端」。 | 已有 Busy 修订；`examples/pipe/src/main.cj:279–295` 立即取消，预停止能过，和真正退役有别。Linux 句柄/errno 不属于纯 I/O。 |
| `docs/oros/delivery-audit.md:46` | `当前源码已提供下表区分的增量 encoding/JSON、格式接口与显式字段映射；独立入口见 examples/encoding_stream、examples/json_stream。需要对应冻结候选的运行记录才可签；process_tool 的整段读取不是流式库证据。` | 不把已出现的源码写成未实现，也不从同轮局部门或历史日志推断当前批准。 |

## 可放入支持表的公开入口区分

| 能力 | 当前源码与验收入口（此列不表示已经同源通过） | 历史证据单列 |
|---|---|---|
| `oros.encoding` | 保留内存转换；另有八个 `hex`／`base64`／`percent`／`form` `…Stream` 增量 `Reader → Writer`，输入／输出字节预算独立，未显式给出为 `Int64.Max`；结果为已接受输出字节；不接管端点。`core/src/encoding/streams.cj:6–62`，`examples/encoding_stream`。 | `E-P2-002`／`E-P2-035` 只引用内存入口及复审。 |
| `oros.serialization`／`oros.json` | 内存 `parse(String)`／`render(Value)`；`parseFrom(Reader)`／`renderTo(value, to: Writer)` 逐步读写一份 UTF-8 文档，仍构建或接收 `Value` 树（不是事件流）；只支持整数数字。`Limits` 计深度、元素和每段解码文本，不是整个文档的字节上限；不自动 close/flush。`JsonFormat` 接 `StreamDecoder/StreamEncoder`，`ValueMapping`／`Field` 是显式运行时策略。`core/src/json/json.cj:19–79`、`core/src/serialization/stream.cj`、`examples/json_stream`。 | `E-P2-002`／`E-P2-035` 不证 Reader/Writer、显式字段映射或宏。 |
| `oros.cli` | `parse(root, argv)` 接显式 argv，不带程序名；分支 `Command.subcommand`，叶子定义选项；`complete` 仅返回候选，不启动 shell/不把提示作白名单；`usage(program, command)` 用运行时声明生成帮助。`core/src/cli/cli.cj:38–101,415–458`、`completion.cj`、`examples/tools/src/cli_extension.cj`。 | `E-P2-002` 覆盖显式 argv、传统选项、`--`、类型化取值和声明生成帮助，不授予子命令或补全；没有 `cli.deriving` 资格。 |
| `oros.csv`／`oros.toml`／`config`／`log` | CSV 与 TOML 处理内存 `String`，不是 `Reader/Writer` API。TOML `render` 是限额内记录根子集整文档输出（`maxOutputBytes`），不保留注释或原始拼写；不宣称完整 TOML。配置来源、sink 和宏各自选配，`config.deriving`、文件/异步 log sink 不属于这一纯库签收。`core/src/{csv,toml}`、`examples/tools/src/toml_extension.cj`。 | `E-P3-002`／`E-P3-004` 仍保留旧 CSV、TOML 解析、显式来源与纯日志切片；不授予 TOML 写出。 |

`scripts/validate_packaging.sh:109–121` 为两个 stream 示例接静态独立消费门，验其退出与 `PASS encoding-stream`／`PASS json-stream`，并检查没有 native provider 符号；它们不是 §5 原四个具名 combined 消费者。只从源码确认这些断言和入口存在。本次未运行、未验证锚点渲染或历史制品，未改仓。
