# Oros 非网络功能完整性矩阵

本次审查区分三个问题：**现在能调用什么、哪个版本已通过验收、还需要补实现还是补证据**。审查对象是 `0487e7ef476aed956fff4ac11027f44a1a29caab` 上的工作树，含未提交及未跟踪源码。扫描范围内有 39 个实际包，另核对 19 个只在设计中出现的包名。不是对当前 HEAD 的发布签收。

**最新判定：** [B1、B2、B4 和 E1 通过，B3 部分通过](#非网络增量复核)。C1 及回调双错已随 TC-09g/h 通过完整 Daily 与双轮打包。逐包表和末尾输入摘要保留初审时点；以下复核仅更新明确列出的义务。

## DR-03：现版专项复核

本节仅更新 `ed10a01f` 的 JSON 与 P4，Linux x86_64 GNU、Daily `1.3.0-alpha.15 (cjnative)`。
[证据索引](../acceptance/TRACEABILITY.md#dr-03现版证据)区分冻结源码、已安装制品和专项源码构建。
基础包为 `f9b7b05b…`，V2 工具验证收据为 `e89f9e0b…`，非正式交接收据。

### JSON：功能证据与正式性能分开

1. **输入与 API。** 按[固定 R/M](yjson-intake.md#固定输入)逐文件核对 2,171 个文件的内容和可执行位，
   宏 gitlink 单列。以 R 的 `generate_public_api_snapshot.py` 声明提取规则核对属主与签名（忽略排版空白）：
   995 条仓颉声明直接对应，59 条按 D-035 的名称和 Reader／Writer 接口翻译，10 条为 I/O 组合替代。
   后者包括 `BytesReader(ByteView(text))`、`readToEnd` 与 `String.fromUtf8(output.toArray())`，
   不能按同签名或旧名兼容计。64 条 C 入口均在安装头和原生归档中找到；60 条改名前缀后声明对应，
   两条原 inline 文本访问改为有效节点访问，两条对象查询去掉 inline 输出参数，不承诺旧 ABI。
2. **独立事件。** 重建上游测试及三套固定语料的断言身份；按测试类和方法、或套件、文件及案例号，
   定位 891 个具名测试和 3,074 个标准向量，无重复日志位置。Pure 另有两个不支持词汇表的拒绝和两个
   可选降级，四个用例均在 Formats 实际通过。原表 275、281、289、291 行按 yyjson `LastWins` 保持
   所选后端、负零、类型错误和关闭优先级复核，不声称重跑旧 fallback。与 `defc8f1` 相比，
   七份内容变化的测试源码逐行比对只增加内容。
3. **分组证据。** 按[回放入口](yjson-intake.md#资格输入回放)核对另外 90 行，不把组通过算作逐函数通过。
   官方 `cjdoc` 0.7.8 归档、清单和程序摘要核验后，在 STS 1.2.1 环境生成 Doc IR v18；
   11 个配置、333 个示例与历史示例逐项比对 ID、声明、片段、模式和预期输出，再在 Daily
   `1.3.0-alpha.15` 上使用本轮安装件编译运行。六个独立安装消费者、14 项编译拒绝、两组各 64 个 Java
   对照、Fastjson2 启动脚本的 36 个最小工作量入口及七库正确性预检均通过。历史报告只验证读取器。
4. **原生与精确数值。** `verify_native.sh` 的 ASan/UBSan、标量、10,000 次差分和 20,000 次固定种子
   fuzz 通过；`verify_installed_colink.sh` 与 yyjson 0.11.1 的归档和动态共链接均通过。
   `make_value_vectors.py` 和 `value_oracle` 核对 4,594 项。58 项 Oros 义务中，`Y03-RECEIPT-EXACT`
   复用现版双通道读取历史交接材料的数值正反例，另用本轮 V2 收据逐项对账：原值与等值写法均通过
   中位数检查后因尚无 `DELIVERY-SHA256SUMS` 退出 3；改动 0.1 后两路均在对账处退出 4。
   这只证明数值判定，不是 DR-05 接收通过。
5. **失败与复跑。** 并行构建期间 Person 在 20 秒超时，另一轮仍有单模式超时；首轮基准夹具编译
   120 秒、生命周期 35 秒、借用视图 20 秒各触发超时。保留原记录；其他构建结束后以
   `cjProcessorNum=1`、`cjHeapSize=1024MB` 串行启动两组，原时限和工作量不变，Person 12 模式和
   同轮 13 项夹具均通过（生命周期 200×8）。不据此归因或声明消除了超时。
6. **分配与资格。** `measure_value.py` 的 `small`／`edges` 各 4,096 个整数，调用 `value_bench`
   的 `alloc-memory`／`alloc-stream`，各运行四份文档。源码静态 `-O2` 四组均为 1,097,728 字节；
   同一消费者以 `-O2` 链接实发 combined 库，分别为 4,505,600 和 8,437,760 字节，输入及工作校验和一致。
   这是两种构建组合的观测，不能据此判定版本回退，也不能将静态分配结论外推到 combined。
   **B3 保持 `partial`，本版 `Y08-PERF` 为 `not-run`。** [旧计时协议](../../evidence/yjson/yjson-y08-timing-v3/protocol.md)
   固定的是其他输入；正式独立服务器采样需另行冻结并获审阅授权。

### P4：源码选配与基础包分开

D-049、D-050、D-051 分别核对 34、23、25 项。当前取得 82 项观测，非新版本正式签收。
用 `cjpm test` 定向检查核心包 66 项、四个适配器 24 项和索引应用 1 项。
独立构建 `bundle`、`archive_metrics`、`archive_index`，执行 Python 互操作及 Prometheus 独立解析；
静态和 combined 均接受恰好 4 MiB，超一字节均拒绝且不输出报告。三个纯库补证程序分别用静态、
重定位 combined 构建，并将同一调用程序切换至两轮打包库，核对实际装载位置与逐字节输出。

- `tests/supplemental/d049/session.gdb` 在编码、解码、截断、损坏、字典、超限六个进程内分别观察一次
  begin/end、同一句柄及清空。损坏前缀 5 字节，超限前缀 20,971,520 字节，失败无落盘。
- `tests/supplemental/d050/handoff.sh` 固定取槽至返回的窗口。仅在隔离副本还原与 `initial.sha256`
  一致的 `admission.cj`，其余代码保持现版；对照组 `waiting=1 full=true`，当前队首已退队，下一位取得 17。
  不将该对照表述为完整旧版。
- D-051 单独链接 OS、SQLite、PCRE2 生产适配器，分别核对系统依赖与符号。OS 容量探针验证三种溢出及
  零单位；SQLite 验证锁、事务、只读拒绝降级和链接路径；PCRE2 运行真实编译限额探针，Valgrind 零错误、
  退出无未释放块。相同 RX5 调用程序在 `914d32ead0` 的两入口先报限额，当前均先报已关闭。
- 本轮系统版本为 zlib 1.4、SQLite 3.55.0、PCRE2 10.50。四项缺少对应原生归档时分别拒绝构建。
  它们未随基础 tar 分发，不得将源码选配结论写成已安装四个独立 Provider。

## 判定口径

| 标记 | 对应问题 | 使用规则 |
|---|---|---|
| A | 已实现且已验收 | 只授予下列证据明确覆盖的行为、版本和组合。A 后的证据代号是结论的一部分。 |
| B | 已实现但尚未验收 | 有实现，可能已有测试或交付门结果；未找到该增量同范围的独立裁决，或明确待复验。不能按未开发处理。 |
| C | 已有契约但实现不完整 | 能指出契约、公开入口、具体条件、未满足的结果和反证。缺测试本身不算 C。 |
| D | 标准库已有，无须重复实现 | 只指可直接替代的那部分。例：目录枚举可用标准库，不等于标准写流能报告失败前缀。 |
| E | 有实际需求、待设计评审的扩展 | 有可定位的调用方和现有方案的局限。先验证现有路径，再决定是否扩公共面。 |

同一包按能力分列标签，不把标签相加计算完成率。`—` 仅用作范围说明：未选配、未发现独立需求或设计名与交付名不同，不是第六种功能判定。下文的 A/B/C/D/E 不是建设阶段，也不替代[正式判据](../acceptance/ACCEPTANCE.md)中的 `pass`、`partial`、`fail`、`not-run` 和 `n/a`。

### 证据索引

- **F｜首版 `11baa5ca`。** [交接范围](first-delivery.md)、[最终逐项裁决](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/signoff/current.tsv)和[交接摘要](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/DELIVERY-SHA256SUMS)。全表 1,079 行 `pass`、20 行 `n/a`，含网络行，不是本表的非网络计数。下文大写义务 ID 可在该 TSV 中精确查找。按最终裁决而非早期 `initial-*` 表判断。
- **Y｜JSON 专项 `3ab24bc8`。** [Y08 独立签收](../engineering/PROGRESS.md#yjson-独立恢复点)、[发布锚点](../../evidence/yjson/yjson-cursor-regression/native-dom-release.tsv)、[解包回放](../../evidence/yjson/yjson-cursor-regression/native-dom-exported-replays.tsv)、[替换的旧义务](yjson-oros-obligations.tsv)。仅限冻结版，不能将首版的整数限制或 Y08 的性能结论直接套到当前 `Json`。
- **T｜终端消费扩展。** [TC-01 至 TC-12 的实现、断言和缺测](../acceptance/TRACEABILITY.md#终端消费扩展d-043-至-d-045)、[独立复审及最终交付记录](../engineering/PROGRESS.md)。锚点 `401a20a027a0cf78ce994158ce5a964b722c0c42f19e0493c8eeb5c7869b8a4a`，对应 2,078 个核心用例、197 个场景、97 行矩阵及两轮 146 项一致制品。A/T 指复审通过的子项，不包括未经注入的窗口。原始目录不在仓内；本次核对了留存锚点、门回执、输入清单和相关日志摘要。
- **L｜后续 Linux 合并候选。** [源码清单](../../evidence/wirestack/wirestack-d011-observable/sources.sha256)、[场景](../../evidence/wirestack/wirestack-d011-observable/scenarios.tsv)、[矩阵](../../evidence/wirestack/wirestack-d011-observable/matrix.tsv)、[重定位](../../evidence/wirestack/wirestack-d011-observable/base-relocation.tsv)、[交付摘要](../../evidence/wirestack/wirestack-d011-observable/delivery.sha256)。只引用共享基础包、文件和进程结果。L 证明相应版本参加了哪些门槛，不为每个新 API 补发独立签收。
- **平台。** F、Y、T、L 的 Linux 结论限 x86_64 GNU、Cangjie Daily `1.3.0-alpha.20261126001016`（cjnative）及各自明列的构建模式。Linux 进程后端显式选用 `orosProcess=enabled`，依赖 glibc 2.34 起的 `addclosefrom_np`。STS 1.2.0 为下游验证，不提升为支持基线；见 [SUPPORT](../../SUPPORT.md)。

## 非网络增量复核

对象为 `ea48b6a` 的生产实现，Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016`。复用 TC-09g/h 的 `release-anchor.json`（SHA-256 `b745e986afc6f20c8b004035c48547d68adc115b0167e17bda8193088dc0efd9`），逐门核对回执和事件清单。494 项共同输入及 137 项 Daily 附加输入与提交相同。下表为独立复核结论；[补验摘要](../../evidence/non-network/non-network-ea48b6a/supplement.sha256)以仓外补验目录为根，`scoped.sha256` 以其中 `src/` 为根。补验不改写原轮记录。

| 项 | 判定 | 实现、直接断言与运行证据 |
|---|---|---|
| B1 | `pass` | [反向搜索](../../examples/bytes/src/storage.cj)验证重叠起点、空针、子视图和非法偏移。两轮 `bytes.log`、`tools.log` 一致。原环境示例未直接检查缺省和删除后的 `nonEmptyVariable`，故以[补强消费者](../../examples/tools/src/main.cj)另验两个变量的缺省、空值、修改、删除、旧快照与非法名称。 |
| B2 | `pass` | `core-tests.log:36428–36430,36447–36451` 覆盖视图边界、非法短前缀、所有切点、尾段别名、重复结束及重启；`34250–34256` 七项双工清理均通过。两轮 `text.log` 和 `encoding-stream.log` 一致。字符串上限仅验证算术边界，不宣称实际分配超过 4 GiB。 |
| B3 | `partial` | [功能补验](#json-功能补验)及[新候选交付与回放](#b3-交付复核)通过。历史映射不直接适用，未授权本版正式计时，不重签 Y08。 |
| B4 | `pass` | [wireFields](../../examples/tools/src/main.cj) 的 ASCII、十进制错误位置、Base64 尾位、CRC32、U24 双端序；另补短读不推进、短目标及超宽值不改写。[取消发布](../../examples/concurrent/src/main.cj)验证发布与投递分离及两种胜序；[管道](../../examples/pipe/src/main.cj)区分可见、消费、丢弃及同域截止，`pipe.log` 记录零待唤醒。Daily 双工、监听及清理见 `core-tests.log:34250–34286`。只认这些行为，不扩大为整套 P4 资格。 |
| E1 | `pass` | [只读试用](#只读试用)满足现有需求，不新增后端。 |

B1/B4 在隔离的 `examples/tools` 以 `cjpm build -j2` 构建，分别运行默认入口和 `qualify-environment`。后者清除 `NO_COLOR`、`CJ_TUI_FRAME_COALESCE_MS`，设置 `OROS_QUALIFY_TOOLS_ENV=explicit-external-value`，依次输出 `PASS tools-explicit-current` 和 `PASS tools`。新增断言对应 `main.cj` SHA-256 `46fb68dd3ddbe36de19dd69489908502cf60fbea55b4813984e3a596410b4bd1`，不是原两轮打包的源码。

### JSON 功能补验

- **Y02–Y04：** 同源 Daily 的 JSON 605 项、序列化 4 项及普通、combined 流消费可复用。[数值对照](../../src/json/json_qualification/make_value_vectors.py)与 `value_oracle` 新跑 4,594 例；[收据对照](../../tests/trial/receipt_cases.py)在可写副本上用纯库与原 Linux 后端分别接受等价拼写、拒绝重算摘要后的数值变更。只读目录造成的权限拒绝不计作数值拒绝。
- **Y05–Y06：** `examples/json_codec` 156 项、`src/json/json_algorithms` 132 项全过。`Json` 正编译，`YJson` 导入被拒。相同 combined 核心与独立程序，旧安装算法错误接受 `$.[0]`；新安装算法对该式和 `$[? @.[0]]` 分别报字节 2、6，对 `[11,[22]]` 的 `$[0]` 和 `$..[0]` 分别返回 `11` 和 `11,22`。
- **标准语料：** [固定三份归档](yjson-intake.md)校验后运行 [run_standards.py](../../src/json/json_qualification/run_standards.py)。Pure 2,737、Formats 337，共 3,074 项有效性通过；另有 Pure 必选词汇表拒绝 2 项、可选忽略 2 项，均符合预期。
- **Y07：** 复制打包 A 的已验证输入，将 `lib_json_path.cj` 和 `json_path_test.cj` 更新为 `ea48b6a` 版本。按原规则重写构建路径，复用 A 的 combined 库，重跑[选配安装](../../src/json/json_qualification/verify_packages.sh)与[六种独立消费](../../src/json/json_qualification/replay_consumers.py)。`lib/` 仅算法 `.a`、`.cjo` 与格式 `.so` 不同。普通优化版扫描器、Custom 和 yyjson 用例通过；默认命中 `scan_positive_integers_avx2`，强制标量未命中两个数字 AVX2 断点。两种 yyjson 版本的静、动态共链接通过。
- **初审阻塞：** `ea48b6a` 未跟踪 [PSL 来源元数据](../../third_party/public_suffix/source.json)，干净归档在生成输入清单时被拒。`defc8f16d1` 已纳入原件并仅对该路径解除忽略；与打包 A 的 SHA-256 一致，未改变列表、许可或生成数据。

### B3 交付复核

**验证对象。** `defc8f16d1` 的全新 Git 归档通过 `python3 -B third_party/public_suffix/generate.py --check`，977 项输入齐全。首个成功归档的 Java 对照程序将 `Json` 类型当成同名宏。修正[对照调用](../../src/json/json_qualification/compare_java_fixtures.py)后，只有这一项打包输入变化；它不进入发行归档。最终候选为该提交加该脚本（SHA-256 `677e100f1962da99097ecd2e6c9d9242b05f9678b63a91998fab88d388f764ca`），不含后续并行改动。两轮 `scripts/release_runner.py` 成功候选各自有锚点，`scripts/release_export.py` 导出的两份 tar 逐字节相同；修正后 Java 回放所用脚本与最终锚点相符。

[外部证据摘要](../../evidence/non-network/non-network-defc8f1/external.sha256)以本次仓外运行目录为根，不是自包含证据包。`final/` 为修正后的三门，`qualified/` 为修正前的完整对照。仅对相同归档、相同入口和断言复用结果。

| 义务 | 独立复核结果 |
|---|---|
| 同源交付 | Linux x86_64 GNU、固定 Daily、`cjProcessorNum=8`。核心 2,143 项、199 场景、97 行矩阵全过；两轮各 865 项输入及 146 项制品与锁文件一致。最终锚点 `c012b19676e7053c6e4d6f4e5b17583c875e20db83f07383112fb2d471e65571`。 |
| Y07、Y08 内存与语义回归 | `verify_native.sh` 的 ASan/UBSan、强制标量、Custom、yyjson、双版本共链接、10,000 次差分和 20,000 次固定种子随机输入通过。四条本地整数数组观察均为每 4 份文档 1,097,728 字节，输入与工作校验和一致；不是正式性能配对。 |
| 导出消费 | tar `6518d379287a5f52d7961aa73c97bac4b87c8d7d1ea8d182c92c1e823880d3ef`，含清单共 519 个普通成员。归档及其内 518 项严格验摘要通过；静态进程、combined HTTP 核心和 JSON 流通过，装载路径指向解包件。六个安装消费者、静态和动态共链接、七个上游程序通过；有效性 3,074 项及另四项词汇表裁决全部符合预期。 |
| 示例与跨语言对照 | 固定 R/M、官方 cjdoc 0.7.8 生成的 Doc IR v18 与历史文件摘要不同。333 个示例的标识、配置、声明、片段摘要、模式及预期输出逐项相同，均实际运行通过。八个 Java 依赖逐件验摘要，Fastjson2 与 Jackson 两组各 64 次字段对照通过。 |
| 夹具正确性 | 七库预检通过。独立授权的 `cjProcessorNum=1`、`cjHeapSize=1024MB` 单轮 13/13，生命周期仍为 200×8，原 35 秒时限不变，Pure 与 Native 七项校验和一致。不作为性能成绩。 |

**失败记录。** 默认调度首轮 `process-wait-fence` 关闭标准输入得到 `Cancelled(0)`；串行轮 `process-observers` 也在关闭时被取消，`stream-exit-standalone` 未观察到 EAGAIN。三场景在默认、4、8 三种配置下各单跑十次均通过，不能据此认定已修复。首次八线程打包 A 因空间不足中止；恢复空间后从头执行。夹具原轮 12/13，单线程小堆一轮中断、另一轮 11/13，包含生命周期超时和标准库 DOM 基准统计异常，均不拼入通过轮。

**历史与现行输入。** 在 `61e1bf6` 用同版 `scripts/verify_yjson_intake.py`、固定上游及三份语料复验，2,171 个文件加 gitlink、1,128 条 API、4,055 个断言输入及 58 条义务通过。当前树执行旧映射仍失败：旧 `test_json_yjson.c`、`test_yjson_colink.c` 对应现有 `test_json_yyjson.c`、`test_yyjson_colink.c`；原 JSON 专用内存流已由 `BytesReader`、`MemoryStream` 和 `readToEnd` 等替代。旧断言表按目标文件检查有 947 行字节不符、11 行路径不存在，不能用重命名或重算摘要替代逐项裁决。

**现行候选索引。** `ledger_line` 对应[原断言表](yjson-assertions.tsv)物理行号，含表头。新增五个模块原生与格式测试共 82 项通过。[逐事件表](../../evidence/non-network/non-network-defc8f1/case-events.tsv)将 891 条测试、3,074 条标准有效性输入分别定位到不同的通过事件。读取器同名测试依上游所属类区分；第 275、281、289、291 行是 yyjson 不回退后的替代断言，不认定为旧行为等价。第 1792–1795 行的有效性由 Formats 执行。

[另外 90 条](../../evidence/non-network/non-network-defc8f1/case-groups.tsv)登记分组证据和限制，包含未单跑的 Fastjson2 启动脚本，不按行数报通过。[关联摘要](../../evidence/non-network/non-network-defc8f1/bindings.sha256)相对仓外运行目录；`first-gates.tar.zst` 保留修正前的完整三门。索引证明可定位，不是 4,055 条重新签收。B3 仍需复核现行 API、替代断言与分组证据，并单独审批正式性能复验。

### 只读试用

使用[首版交付](trial.md)的独立副本，先验 `DELIVERY-SHA256SUMS` 和解包 `SHA256SUMS`。本次编译的是当前库，历史归档只作被读数据。以非特权用户将副本普通文件设为 `0444`、目录设为 `0555`，结束后再次验摘要。

- [原后端](../../tests/trial/backend/src/main.cj)在可写副本成功；只读副本打开 `receipt.json` 报 `EACCES`、进度 0、退出 3。两绑定直接改用目录入口会被拒，须将 `EngineLimits(16384, 2, 2)` 的第三项改为 3。
- 仓外试用副本保留 `trialcore.auditAll`，按每个绝对路径的父目录打开 `LinuxDirectory`，在 `spawnScoped` 内用 `readFileBytes` 读取单个名字、用 `openRead` 取得打开长度，关闭子文件再关闭目录并检查 `isClosed()`。三绑定运行与原可写后端输出逐字节一致，和[纯库](../../tests/trial/pure/src/main.cj)的 41 项事实相同。另逐次对比 `StdSource`，15 次全文和 219 次长度均相同。
- 独立跟踪只读后端一次运行：234 次文件、430 次目录打开均只读且逐次关闭成功，包含目录枚举。结论限可信目录下这组输入与权限，不是只读挂载验证，也不改变 `LinuxFileBackend.supportedModes` 或历史归档的能力。

## 逐包矩阵

此表保留初审分类，B1–B4、E1 和 TC-09g/h 以后续[增量复核](#非网络增量复核)为准。
包名链接指向实现。`tools` 指[独立工具消费方](../../examples/tools/src/main.cj)；`wireFields` 虽得名于协议，实际直接断言字节序、ASCII、区间数字、Base64、CRC32，不需要网络。涉及的工作包按[实施计划](../engineering/IMPLEMENTATION_PLAN.md)与[追踪表](../acceptance/TRACEABILITY.md)定位。

### P1：基础类型、I/O 和测试

| 包 | 分类 | 已有能力与证据 | 未闭项、复用或下一验证 |
|---|---|---|---|
| [`oros`](../../src/core/src/oros.cj) | A | F：根包负责子包装载；`MAN-ARCH-BYTES-STATIC`、`MAN-ARCH-IO-COMBINED` 证明选定组合。 | 不提供全局宿主。纯库、测试包和 native 分别检查最终链接，不能相互授予资格。 |
| [`oros.bytes`](../../src/core/src/bytes/) | A · B | F：`ByteView` 借用、切片、重叠复制和 `ByteBuffer` 增长、快照、移交；`MAN-BV-COPY-RIGHT`、`MAN-BB-RESERVE-OOM`、[独立消费](../../examples/bytes/src/main.cj)。 | **B1**：D-042 `lastIndexOf` 已有，不能用正向 `MAN-BB-SEARCH` 签收。分段存储是职责描述，不能据此推导已承诺另一个容器。 |
| [`oros.time`](../../src/core/src/time/clock.cj) | A · B · D | F：`ClockDomain`、单调时刻、时钟唤醒与注销；`MAN-TIME-WAKE-QUIET`、[wakeChecks](../../examples/time/src/main.cj)。 | D：沿用 `Duration`、`MonoTime`、`DateTime`。B：`UtcClock.nowUTC` 已有，D-036 的日历时钟不替代单调截止；未据其协议消费另授通用时钟资格。 |
| [`oros.path`](../../src/core/src/path/path.cj) | A · D | F：保留拼写、显式 `normalize`、`join`、父路径、NUL 拒绝；`MAN-PATH-LEX`、`MAN-PATH-JOIN`、[词法矩阵](../../examples/path/src/main.cj)。 | D：真实对象和路径解析用 `std.fs`。当前是 POSIX 词法剖面，不从词法包含推导真实包含。 |
| [`oros.text`](../../src/core/src/text/) | A · B · D · E | F：码点切片、字节位置、ASCII 转义，`MAN-TEXT-SLICE`。T：TC-01、07，单标量扫描、SDK 整串小写包含；[边界测试](../../src/core/src/text/utf8_scan_test.cj)、[搜索差分](../../src/core/src/text/search_test.cj)。 | B：D-036 ASCII 字节工具有 `wireFields`；扫描快路与 T 有差异，见 B2。D：大小写规则由 `std.unicode` 提供。E2：缓存候选与查询复用。不承诺折叠后位置。 |
| [`oros.text.utf8`](../../src/core/src/text/utf8/lead.cj) | A | T：模块内 `utf8LeadShape` 为 TC-01 提供首字节宽度与续字节范围；`rejectBeforeExpectedWidth` 覆盖非法短前缀。 | `protected package`，随 `scanUtf8` 验证；不独立发布，不替调用者选择非法序列的消费步长。 |
| [`oros.concurrent`](../../src/core/src/concurrent/) | A · B · D | F：取消注销、父子作用域退役、`Channel` 满槽及关闭后排空、`Limiter`；`MAN-CANCEL-CALL-WINS`、`MAN-SCOPE-PARENT`、`MAN-CONC-CHANNEL-CLOSE`。 | B：`preparePublication` 分开发布与投递，见[两种胜序](../../examples/concurrent/src/main.cj)及 TC-10f。D：复用 `spawn`、`Future` 和同步原语。通用 Promise 为 `MAN-CONC-COMPLETION` 原定 `n/a`，不是已漏实现的 P1 接口。 |
| [`oros.io`](../../src/core/src/io/) | A · B · D | F：Sync、Async、Direct、内存介质、整段工具、组合读、缓冲、严格 UTF-8、[有界管道](../../examples/pipe/src/main.cj)及 provider；`MAN-ATOOL-COPY-LATE-PREFIX`、`MAN-PIPE-BACKPRESSURE`。T：TC-03、04 的[有界输入](../../src/core/src/io/tools.cj)和[借用输出](../../src/core/src/io/standard_stream.cj)。 | B：`pipeDirectOnClock`、`awaitConsumed` 有[专项记录](../engineering/PROGRESS.md)和管道消费断言，非首版原义务。D：普通 `InputStream`／`OutputStream` 照用；前者不猜测异常进度，后者不能反向伪装精确 `Writer`。 |
| [`oros.fs`](../../src/core/src/fs/) | A · B · D · E | F：`openWith` 缺后端、拒绝未声明模式及真文件进度，`MAN-FS-ABSENT`、`MAN-FS-PROGRESS`。T：TC-08、09，`FileSnapshotSource` 与 `AtomicFilePublisher` 分权，[实际消费](../../examples/linux_file/src/main.cj)。 | B：TC-09g 定向通过，待新制品验收。D：目录、元数据、临时目录走 `std.fs`。E1：普通只读消费。`ReadOnly` 等枚举值不等于该后端宣称支持。 |
| [`oros.fs.capture`](../../src/core/src/fs/capture/regular_capture.cj) | B · D | 内部 `captureRegularFile` 使用 `std.fs.FileInfo` 和 `File`，检查普通文件、上下限、截断及增长；将 FS 异常归为 `Unreadable`。L 有源码绑定。 | `protected package`；已有系统配置调用，不将网络调用的验证外推为通用文件读取验收。不能替代 TC-08 的精确 I/O 契约。 |
| [`oros.testing`](../../src/core/src/testing/) | A · B · D | F：脚本化短传输、`ManualClock` 和真实宿主晚完成／退役；`MAN-TEST-RETIRE-RETURN`、[scriptedLateRetirement](../../examples/testing/src/retirement.cj)。 | B：D-039 `MemoryDuplex`、`MemoryListener`、`TransferGate` 有[定向断言](../../src/core/src/testing/memory_duplex_test.cj)，最新清理测试与 T 不同。D：沿用 `std.unittest`。测试包不进生产 combined，见 `MAN-ARCH-TESTING-EXCLUDED`。 |
| [`oros_linux`](../../src/platforms/linux/src/) | A · B · E | F：叶子文件、OS pipe、普通进程分别见 M1–M36、`SR-SURFACE-DIRECTIONS`、`PROC-ARGS-LITERAL`。T/L：`FS-PUBLISH`、`PROC-TOOL`；[文件场景](../../tests/consumer/src/file_publish.cj)、[进程场景](../../tests/consumer/src/tool_run.cj)。 | B：C1 修复后已定向复核，私有 ABI v2 待新制品验收。E1：只读试用。仅显式静态后端；文件、管道、受管进程的资格不互相替代。 |

### P2：工具、数据与进程

| 包 | 分类 | 已有能力与证据 | 未闭项、复用或下一验证 |
|---|---|---|---|
| [`oros.binary`](../../src/core/src/binary/) | A · B | F：定宽整数、端序、LEB128、位域、读写游标；`BINARY-U16-LE-READ` 用独立向量验证，另有 `BINARY-VARUINT-OVERLONG`。 | B：D-036 `getU24`、`putU24`、追加字段与游标已有 `wireFields`；复核越界不推进、不部分写入，不用 16/32 位资格代替。 |
| [`oros.text.fmt`](../../src/core/src/text/fmt/fmt.cj) | A | F：`pad`、进制、符号、定点、模板；`FMT-WIDTH`、`FMT-TEMPLATE`，见 `tools.formatting`。 | 宽度是码点数，不是终端列宽；格式化不隐式写标准输出。 |
| [`oros.text.parse`](../../src/core/src/text/parse/parse.cj) | A · B · D | F：前缀解析、定点数、`TextCursor` 和绝对错误偏移，`PARSE-PREFIX`、`PARSE-CURSOR-UTF8`。T：TC-05 `integerLiteral` 的[区间、极值和分隔符](../../src/core/src/text/parse/integer_literal_test.cj)。 | B：D-036 `unsignedExact` 的十进制范围有 `wireFields`。D：仅要求普通整串整数时沿用标准转换；不可用其代替半开区间、原串偏移或前缀协议。 |
| [`oros.iter`](../../src/core/src/iter/iter.cj) | A · D | F：`FromStd`、惰性组合、`chain` 和 `take`，`ITER-STD-ADAPTER`、`ITER-TAKE-LAZY`；`tools.iteration` 验证只拉取一次。 | D：用标准 `Iterator`／`Iterable` 及容器 `iterator()`，不另设通用迭代协议。 |
| [`oros.algorithm`](../../src/core/src/algorithm/algorithm.cj) | A · D | F：搜索、非原地稳定排序、连续分组、分块；`ALGO-STABLE-SORT`、`ALGO-RUN-GROUP`、`tools.algorithms`。 | D：普通排序可用 `std.sort`。`groupRuns` 是相邻分组；`window` 返回数组，不宣称惰性滑窗。无全套通用算法承诺。 |
| [`oros.env`](../../src/core/src/env/env.cj) | A · B · D | F：环境快照、显式目录键、原样参数，`ENV-SNAPSHOT`、`ENV-ARGV`。T：TC-06 `expandUserHome` 只展开 `~`／`~/`。 | B1：`nonEmptyVariable` 待独立验收。D：需区分未设和空值时用 `std.env.getVariable`；主目录、临时目录直接查系统，不从普通字符串推断。 |
| [`oros.process`](../../src/core/src/process/) | A | F：显式命令、管线、捕获、观察与回收；`PROC-ARGS-LITERAL`、`TERM-REAP-PUBLICATION`。T/L：TC-10、11，单次执行、PATH、保留量与观察量、启动前撤销、失权禁发。 | `Finished` 不保证退出码为零。普通观察者停止不发信号；受管调用有独立终止权。见[进程契约](process.md)和[真实工具链](../../examples/process_tool/src/)。不据此增加 PTY 或跨平台资格。 |
| [`oros.encoding`](../../src/core/src/encoding/) | A · B | F：Hex、Base64、Percent、Form 内存及八个流式入口；`ENC-STREAM-BOUNDED-INCREMENTAL`、`ENC-STREAM-WRITE-FAILURE`。T：TC-02，`Utf8ReplacementDecoder` 逐字节替换、分片及段末重启。 | B：D-036 `isCanonicalBase64` 有 `wireFields`；B2 核对优化后的解码路径。`checkedOutputSize` 只验证上界运算，不声称实测超过 4 GiB 的字符串。 |
| [`oros.serialization`](../../src/core/src/serialization/) | A · B · D | F：有序值树、`ValueMapping`、显式字段；`SER-FIELD-PRESENT-NULL` 区分缺失和 null。Y：`ExactNumber`、精确窄化及显式数值转换。 | D：复用 `BigInt`、`Decimal`，不自建大数类型。B3：当前 JSON 同版组合不直接继承 Y；通用派生宏包与 `@DeriveValue` 分开。 |
| [`oros.serialization.number_lexing`](../../src/core/src/serialization/number_lexing/lexing.cj) | A · B | Y：Y03 的合法十进制文法、整数端点及非法数字位置；当前内部实现为 `NumberSyntax`、`isNumberLiteral`。 | B3：按数值行为随消费入口复核，不把内部声明当作已签收的独立 ABI。 |
| [`oros.json`](../../src/core/src/json/) | A · B | F：首版整数文档及[流式输入输出](../../examples/json_stream/src/main.cj)。Y：D-018 的十进制原字面、DOM、typed codec 和流；`JSON-NONINTEGER-REJECTION` 已被新义务替换。 | B3：D-035 `Json` 同版集成。`parseFrom` 校验到 EOF，返回整份 `Value`；不是可拼接文档的逐条消费接口。 |
| [`oros.cli`](../../src/core/src/cli/) | A | F：命令声明、显式 argv、`--`、类型化访问、帮助、子命令、候选补全；`CLI-ROUTE-PATH`、`CLI-COMPLETION-BOUNDS`、[独立断言](../../examples/tools/src/cli_extension.cj)。 | 补全提示不是有效值白名单，不调用 shell。运行时 `usage` 不是派生宏。 |

### P3 纯数据与共享值能力

| 包 | 分类 | 已有能力与证据 | 未闭项、复用或下一验证 |
|---|---|---|---|
| [`oros.csv`](../../src/core/src/csv/csv.cj) | A | F：整段解析和生成、可配置 ASCII 分隔符、标题、带引号换行、字段与行限额；`CSV-READ-QUOTED-LINEBREAK`、`CSV-WRITE-MAX-FIELD`，见 `tools.csvDocuments`。 | 字段保留文本；标题计入行数。`DATA-CSV-TOML-READER-WRITER` 为原定 `n/a`，不能将整流缺席列为违约。 |
| [`oros.toml`](../../src/core/src/toml/) | A | F：受限标量、数组、点键、表、冲突定位、整文档输出上限；`TOML-READ-TABLE-CONFLICT`、`TOML-WRITE-OUTPUT-BYTES`、[读写断言](../../examples/tools/src/toml_extension.cj)。 | 不承诺 TOML 全规范、注释往返、数组内记录或通用流入口。Y03 保留格式边界，JSON 数字扩展不自动改变 TOML。 |
| [`oros.config`](../../src/core/src/config/config.cj) | A · D | F：来源首项优先、胜出与遮蔽来源、类型读取、点路径冲突与环；`CONFIG-FIRST-WINS`、`CONFIG-RECORD-CYCLE`、[图结构断言](../../examples/tools/src/config_graph.cj)。Y03：精确数值关联。 | D：`keys()` 的排序复用 `std.sort`。显式 `Source` 不会自动读取文件、环境或 argv；内建非 TOML 来源适配为原定 `n/a`。 |
| [`oros.log`](../../src/core/src/log/log.cj) | A | F：级别过滤、结构化字段、上下文、显式时钟、`Sink` 与 `Formatter` 分离；`LOG-EXPLICIT-CLOCK`、`LOG-SINK-FORMATTER-SEPARATION`，见 `tools.logRecords`。 | `MemorySink` 不等于文件或异步 sink。`LOG-FILE-SINK-OPTIONAL`、`LOG-ASYNC-SINK-OPTIONAL` 未选。 |
| [`oros.url`](../../src/core/src/url/url.cj) | A | F：只计 RFC 3986 引用的纯解析、回渲染、相对解析和规范化；`P3-URL-PORT-RANGE`、[反例](../../examples/url/src/main.cj)。 | 作为纯值边界列入，不审查 HTTP 策略、解析器服务或连接。 |
| [`oros.hash`](../../src/core/src/hash/crc32.cj) | B | D-036：已有 `Crc32.update`、`value`、`reset`；`wireFields` 分块输入 `123456789` 断言 `0xcbf43926`、复位为零。T/L 有工具消费。 | 未找到独立 P4 散列包资格；不把一个算法或组合消费当作完整散列套件。 |
| [`oros.crypto`](../../src/core/src/crypto/capabilities.cj) | B | D-036：有 `SecureRandom`、`Sha256Digest`、`Sha1Base64Digest` 能力协议，最后一项限特定握手。 | 非网络范围只计接口，未单列通用 provider 签收。不将接口存在或某协议后端的结果外推为通用密码库资格。 |

### JSON 独立选配模块

以下均为实际 `cjpm` 模块。A/Y 是旧归档的对应行为，B3 是新命名与组合的资格差异。T 有[安装验证入口](../../src/json/json_qualification/verify_packages.sh)和[组合消费断言](../../src/json/json_qualification/installed_native/main.cj)，不是“这些包都没有跑过”。

| 包 | 分类 | 已有能力与证据 | 当前需核对的组合 |
|---|---|---|---|
| [`oros_json_macros`](../../src/json/json_macros/src/) | A · B | Y05：`@JsonCodec`、`@Json`、`@DeriveValue`；T：宏与[值映射消费](../../examples/value_deriving/src/main.cj)。 | B3：同版编译、V1 成功、错版与缺协议拒绝；运行时不链接宏库。 |
| [`oros_json_algorithms`](../../src/json/json_algorithms/src/) | A · B | Y06：Schema、Path、Pointer、Patch、Merge Patch；Y：纯格式向量。T：Patch 测试保持原数字。 | B3：独立 `algorithms`，核对路径索引、预算、失败不改原值。 |
| [`oros_json_backends`](../../src/json/json_backends/src/) | A · B | Y07：高级后端契约；T：`BackendJsonDocument` 实际读取、物化、关闭。 | B3：分开核对后端身份、整文档缓存模式和资源生命周期。 |
| [`oros_json_native_primitives`](../../src/json/json_native_primitives/src/) | A · B | Y07：原生扫描等基础原语；Y：标量与 SIMD 检查。T：作为三个独立选择的依赖。 | B3：核对 `initializeJsonNativePrimitivesV1`、C ABI 及未选择时的符号隔离。 |
| [`oros_json_native_accel`](../../src/json/json_native_accel/src/) | A · B | Y07：显式加速安装；T：`JsonNativeAccel.initialize()` 调用两次且大整数不失真。 | B3：单选 `accel` 与默认未安装分别验证。 |
| [`oros_json_native`](../../src/json/json_native/src/) | A · B | Y07：Custom Native；T：核对 `custom-native`、极长指数数字原文和物化结果。 | B3：单选 `custom`、关闭、内存与错误路径。 |
| [`oros_json_yyjson`](../../src/json/json_yyjson/src/) | A · B | Y07：yyjson 显式后端；Y：归档与动态库共链接。T：`yyjson` 后端与安装 C ABI。 | B3：单选 `yyjson`，核对版本隔离和精确数值。 |
| [`oros_json_schema_formats`](../../src/json/json_schema_formats/src/) | A · B | Y07：显式国际化格式；Y：333 项选配向量。T：安装 `StandardInternationalFormats` 后接受有效 IDN、拒绝 `.`。 | B3：单选 `formats` 才引入 `libidn2`；不将扩展格式列入纯 JSON 默认闭包。 |

## 未闭项与实际决策

### C1：Linux 发布失败后的暂存清理

**修复后（TC-09g）。** [单文件事务](fs.md#单文件事务候选)保留首次 `fstat` 的错误，只通过原 fd 恢复身份。原第 5 案六次均清除本次空文件；第 6、8 案共 12 次保留替换物并附 `ESTALE`；第 10 案六次均报告 `ENOMEM` 和 `EACCES`，不再丢失次错。

[永久探针](../../tests/consumer/native/file_publish_probe.c)和[公开入口断言](../../tests/consumer/src/file_publish_early.cj)还覆盖恢复身份失败、名字核验失败、恢复后删除被拒、删除与三个关闭同时失败。最后一案的 `causes` 依次为 `ENOMEM`、`EACCES`、`EIO`、`ENOSPC`、`EDQUOT`。不能确认身份或无法删除时仍可能残留，不按文件名盲删。同根重试不负责清扫上次残留。核对与删除不是 CAS，仍要求可信目录和外部改名串行化。[定向验证记录](../engineering/PROGRESS.md)不修改 T/L 的历史判定。

#### 修复前的十个故障窗口

身份未取得时已观察到空暂存文件残留；目标文件未被发布或覆盖。以下旧结果仅用于对照。

在指定 Daily、Linux x86_64 GNU 上，从工作树重新编译文件调用链。隔离构建在 `OL_TEST_PROBES` 下只对 `ol_file_stage_begin` 内的选定操作返回指定错误；实际调用 `LinuxDirectory.writeAtomically`，其余创建、替换、删除、关闭及重试使用真实文件系统。`CreateOnly` 从缺失目标开始，`Replace` 从内容为 `old` 的目标开始。每种模式跑三轮；表中每个编号各有 6 次观测。不是系统自然发生的磁盘或内存故障。

| 编号 | 注入位置 | 调用方收到的原错 | 失败返回时的暂存名 |
|---|---|---|---|
| 1–4 | stage 分配、复制目录 fd、校验目录 `fstat`、独占 `openat` | 依次为 `ENOMEM`、`EMFILE`、`EIO`、`ENOSPC` | 24 次均未创建 |
| 5 | 已独占创建，首次对文件 `fstat` 失败 | `EIO` | 6 次均未尝试删除，保留本次空文件 |
| 6 | 先用另一文件替换暂存名，再令首次文件 `fstat` 失败 | `EIO` | 6 次均保留替换物 `other` |
| 7、9 | 已确认身份，复制身份 fd 失败或分配文件对象失败 | `EMFILE`、`ENOMEM` | 12 次均删除本次暂存名 |
| 8 | 取得身份后替换暂存名，再令复制身份 fd 失败 | `EMFILE` | 6 次均未删除替换物 `other` |
| 10 | 分配文件对象失败，随后 `unlinkat` 返回 `EACCES` | `ENOMEM`，`causes` 为空 | 6 次均尝试删除但保留本次空文件 |

60 次失败均为 `IOException(Other)`、`transferred=0`、复查回调 0 次；目标保持原文或缺失。原生输出为空、目录租约归零，已取得的目录副本、暂存 fd 和身份 fd 在返回时均已关闭。每次在**未清除残留前**以同一根、同一目标和同一模式重试，60 次均成功且仅复查一次，原残留或替换物不变。最后由夹具清理，三轮均完成根关闭和引擎退出。重试成功不等于残留被回收。

- [独占创建](../../src/platforms/linux/native/ol_confined_open.h)之后，旧版 [`ol_stage_open`](../../src/platforms/linux/native/ol_file_publish.h) 取不到身份只关闭 fd，已知身份时忽略 `unlinkat` 的失败。两条路径均未移交 stage，旧版 [`beginStage`](../../src/platforms/linux/src/file_publish.cj) 只能上抛原错。[原有消费夹具](../../tests/consumer/src/file_publish.cj)的部分写、刷新、关闭与替换物检查在身份建立之后。
- 本次为仓外定向探针，非正式 Daily 新回执。82 项输入清单 SHA-256 `ea548ad76d37865eba0f990e46c7b32bdc805fd68147a70ac4599e0f4fd9157b`；三轮公开输出摘要均为 `2b5f6b7c59569648eaa34bb39415980f99ae50b3e4c0a26af4d9a505d963da92`，原生事件摘要均为 `c38291bf19b66ab747bc3bb581e6f00b1d5a5e0f38e1907016a93cc061cb7f32`。

### B｜初审时的补验清单

| 编号 | 缺的是什么 | 最小核验动作 |
|---|---|---|
| B1 | [D-042](../../DECISIONS.md#d-042反向字节搜索与单项环境设置) 仍在进度账本标为待独立验收。T 中两轮 `bytes.log`、`tools.log` 已有，不能把运行成功等同裁决。 | 独立复核[重叠起点、空针、子视图越界](../../examples/bytes/src/storage.cj)和[隔离进程缺省、空值、修改、删除、NUL](../../examples/tools/src/main.cj)，绑定相应源码与日志后再更新状态。 |
| B2 | T 后的非网络变化为 `text/utf8_scan.cj`、`encoding/utf8_decoder.cj`、`encoding/utf8_decoder_test.cj`、`testing/duplex_cleanup_test.cj`。L 已收录这些输入。 | 复用 L 的相同字节，核对非法短前缀、尾段重启、别名及延迟清理；如需签收下游，再绑定下游使用的同版依赖。不能从 T 外推新版本或以算术边界代替真实超大分配。 |
| B3 | [D-035](../../DECISIONS.md#d-035json-使用-oros-的命名和基础能力) 明确旧签收不覆盖同版命名切换。已有[定向回归](../engineering/PROGRESS.md#json-集成)和后续安装门，但未找到以当前完整输入重签的 Y08 级专项裁决。 | 先区分旧清单原始摘要不符与当前实现差异。按 Y02–Y08 复核受影响的生成代码、选配链接、标准语料、数值与性能证据；只补不能复用的项，保留旧账本。 |
| B4 | D-019、D-036、D-039 等共享增量有直接断言、专项或组合验证；范围不等于各自独立通用包签收。 | 先核对 `tools.wireFields`、`splitCancellationPublication`、`awaitConsumed` 和测试双工的逐项证据。没有单独交付需求的内部能力，随实际消费者复核，不额外造包。 |

TC-12 属下游装配，不增设 Oros 包。默认与 Linux 选配的编辑、保存冲突、剪贴板及终端恢复已有 T 记录；构造回滚包含静态审阅，未注入全部分配故障。这是验证边界，不是已证明的构造错误。

### D｜标准库复用清单

| 需求 | 直接使用 | Oros 仍需承担的差异 |
|---|---|---|
| 容器、迭代与排序 | `std.collection`、`Iterator`、`Iterable`、`std.sort.sort`；[现有调用](../../src/core/src/config/config.cj) | 额外的游标拉取上限、非原地稳定排序及保序分组契约。 |
| 文本、数值及编译期语法 | `String.runes()`、`std.unicode`、`std.math.numeric` 的 `BigInt`／`Decimal`、`std.ast` | 字节位置、合法数字原字面、受限转换、字段策略和生成协议；不复制 Unicode 表或编译器机制。 |
| 目录、真路径、文件元数据 | `std.fs.Directory.readFrom`／`walk`、`canonicalize`、`FileInfo`、临时目录；[真实目录枚举](../../tests/trial/backend/src/main.cj) | 受管精确进度、单目录内发布和失败归属，见 [fs 边界](fs.md#6-与-stdfs-的协作)。 |
| 环境与时间 | `std.env.getVariable`／`getHomeDirectory`／`getTempDirectory`、`std.time.MonoTime.now` | 非空设置、固定快照、可注入时钟域与唤醒注销；不能以墙钟计算单调截止。 |
| 任务、流和测试 | 标准线程、`Future`、`std.sync`、`std.io`、`std.unittest` | `Future.cancel` 不代表请求退役，普通流异常不证明精确前缀；脚本化传输、假时钟和退役观测仍有独立职责。 |

依据：[官方边界](design.md#4-官方边界与交付闭包)及[平台证据](platform.md)。标准库入口按本仓调用及公开文档索引核对；索引 `main` 仅供查名，不代替目标 Daily 的运行证据。

### E｜初审时有直接使用证据的设计问题

| 编号 | 真实消费者与现状 | 是否需要新增能力的判据 |
|---|---|---|
| E1：只读介质上的受管文件消费 | [交付试用反馈](trial.md#api-摩擦与实际工作量)和 [`LinuxSource.readText/length`](../../tests/trial/backend/src/main.cj) 均使用 `OpenMode.ReadWrite`。只读归档没有写权限时受限。当前 [`LinuxDirectory.openRead`](../../src/platforms/linux/src/rooted_file.cj) 已能返回只读投影和打开长度，D-044 还支持单组件 `readFileBytes`。 | 先让相同试用输入在只读权限下走已有根目录能力，比较读取内容、长度与关闭。只有实际路径或能力边界不满足，才评审通用只读后端及不暴露写能力的返回类型。不得把 `ReadOnly` 偷换成 `ReadWrite`。 |
| E2：复用查询与已缓存的小写候选 | TermCanvas 的 `PaletteSearch.filter` 与 `WorkbenchModel.setQuery` 要同时查 ASCII 原文和缓存的 Unicode 小写字段。后者仍保存查询对象和小写串；前者在本地下游改用单次转换。现有 [`CaseInsensitiveQuery`](../../src/core/src/text/search.cj) 只接原文，不能明确表达已转换候选。 | 先比较真实内容变化、仅大小写变化、Unicode 上下文映射及替换候选后的结果与分配。若现有 `asciiCaseEquals` 和标准 `contains` 已够用，留在应用；只有多处仍重复实现且有收益，再评审是否共享。无新增公共 API 批准。 |

试用中的另外两点不再列入 E：收据小数已有 [`ExactNumber` 对账](../../tests/trial/trialcore/src/model.cj)，`DirectSized.length()` 已被试用程序使用。带引号但不符合 CSV 语法的证据表也不构成放宽 CSV 解析的需求。

## 规划名称核销

[D-051](../../DECISIONS.md#d-051第四批归档索引与查询) 已选择本地数据库、文件系统空间和咨询锁、受限正则与精确统计。下表的未选结论仅指原始审查时点。参见[当前接口](api.md#归档索引与查询d-051)。

[D-060](../../DECISIONS.md#d-060c2-插入保序映射-linkedhashmap) 已交付 `oros.collection.LinkedHashMap`，[D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 已强制立项 `C1–C5`（待独立设计评审与实现）。[D-050](../../DECISIONS.md#d-050第三批资源复用与指标采集) 已选择 `cache`、`pool` 和 `metrics`，Prometheus 为只读快照的编码包，未选择额外容器或传输服务。下表保留选择前的初审结果。

以下保留初审时点。[D-049](../../DECISIONS.md#d-049版本化文件包与抽样复核) 后续选择 `glob`、`semver`、`uuid`、`random`、`compress`、`archive` 及已有 `hash` 的增量能力。当前范围与验证另见[接口](api.md#版本化打包与抽样d-049)和[进度](../engineering/PROGRESS.md)，不改写初审判定。

以下 19 个名称来自[包表及可选宏表](packages.md)，不与 39 个实际包重复。未选项以 [P4-01](../engineering/IMPLEMENTATION_PLAN.md) 或所属工作包的显式选择为准，不按包名推导开发任务。

| 规划名 | 分类 | 处理依据 |
|---|---|---|
| `oros.io.native` | — | 后端设计角色；当前实际模块是 `oros_linux`，没有同名可导入包。libuv 未获资格。 |
| `oros.collection` | D | `COLLECTION-OPTIONAL`：已有标准集合，尚无必须新建容器的收益证据。 |
| `oros.term` | — | `TOOLS-TERM-OPTIONAL-TERM` 未选；D-042 将终端协议、显示宽度、设备控制留给应用。 |
| `oros.serialization.deriving` | — | `SER-DERIVING-OPTIONAL`；已有独立宏模块的 `@DeriveValue`，不能按规划名重复报一个已交付包。 |
| `oros.cli.deriving` | — | `CLI-DERIVING-OPTIONAL`；当前显式命令及 `usage` 不需要宏。 |
| `oros.config.deriving` | — | `CONFIG-DERIVING-OPTIONAL`；显式来源合并已可用。 |
| `oros.os` | — | 仅平台专有操作有确定需求时单列；不把内部 fd、进程号当作公共端口。 |
| `oros.random` | — | 未选可复现采样方案，不与安全随机能力混用。 |
| `oros.uuid` | — | 未选值与生成策略，未发现必须新增该包的消费者。 |
| `oros.semver` | — | 未选版本比较契约，包管理器已有版本信息不代表库内需要解析器。 |
| `oros.numeric` | D | 基础数学及大数直接复用；有理数、统计等未选择。 |
| `oros.cache` | — | 未选择通用容量、过期或淘汰契约；局部查询缓存不足以证明需要公共缓存。 |
| `oros.pool` | — | 未选择通用借还策略；专用资源的生命周期不自动推广。 |
| `oros.glob` | — | 未选择路径匹配文法，目录枚举是另一项能力。 |
| `oros.regex` | — | 未选择模式、provider 和资源边界。 |
| `oros.compress` | — | 未选择通用压缩后端，不从协议内部的压缩实现推导资格。 |
| `oros.archive` | — | 打包脚本使用归档工具，不构成已选定的库级容器协议。 |
| `oros.db` | — | 无已选择的驱动、事务和流式结果交付组合。 |
| `oros.metrics` | — | 测试与性能采样不等于已选择生产指标 API 或导出器。 |

## 审查输入与复核边界

- **包发现。** 读取 `core`、`linux` 和八个 `json_*` 生产模块的 `cjpm.toml` 与 `src` 内非 `_test.cj` 文件的 `package`、`protected package`、`macro package` 声明。包含根包、三个内部包、测试支持和纯 URL 值操作。排除 `oros.net`、`oros.http`、`oros.tls`、`oros_linux.net` 及其子包，另排除专用 TLS、HTTP 加密和文件服务模块。示例、试用、基准与资格项目只作消费证据。
- **可复核快照。** 在上述十个模块各取 `cjpm.toml`、`src/**` 下的 `.cj`（含测试）与 `cfg.toml`、`native/**` 下非 `build` 目录的 `.c`／`.h`；排除 `src/core/src/{net,http,tls}/`、`src/platforms/linux/src/net/`、`src/platforms/linux/src/rooted_upload*`、`src/platforms/linux/native/ol_network*`、`src/platforms/linux/native/ol_resolver*`。按仓库相对路径字典序，每行写小写文件 SHA-256、两个空格、路径、LF，再对串接结果取 SHA-256。共 **268** 项，摘要 `d2dca0eccf00b03f8188393e3834dcb2d761648ecc6f891b67459c3e62ccf7c7`。其中 39 个文件相对 HEAD 有变化或未跟踪，不能从分支名还原这份输入。
- **交叉核对。** `core` 164 项和 `linux` 31 项均与 L 的 `sources.sha256` 对应条目一致；八个 JSON 选配模块的 73 项不在这份 Daily 清单中，但均匹配 T 的打包清单（两轮 `sources.sha256` 摘要同为 `4547c1e848ae075af7d976891c12cf82a69383486958a9cb4ac4245f953294a9`）。T 合计匹配 264 项，其余四项见 B2。**不拼接两轮形成新的整树验收结论。**
- **方法限制。** 除 C1 的独立定向故障实验外，本表为逐包能力、代表性断言和留存回执的静态审查。未重跑完整 Daily、打包、跨平台或性能测试。未修改既有证据、支持矩阵或追踪裁决。后续复核先比对受影响输入、依赖、消费断言及工具链，再决定哪些结果可复用。
