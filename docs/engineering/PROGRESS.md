# Oros 进度与恢复点

**D-078：SSE 完整块游标[协议与发布门复验](../acceptance/TRACEABILITY.md#d-078协议与发布门复验)通过。**
`b83a23a` 加 M25 资格探针及 HTTP/2 WebSocket 对端修复，未改矩阵判据。
核心 2464/2464、场景 203/203、矩阵 97/97，双轮 167 项制品一致，归档重定位通过。
锚点 `e5e5c9ec…`、归档 `9b11318f…`。仅适用于四文件清单所界定的候选，不追授首轮或其他工作树。

**[Y08 R6：发布三门通过，性能与分配限定签收](../acceptance/TRACEABILITY.md#b3-r6发布三门与正式验收)。**
冻结输入 `1125e3b4…`，归档 `51f8622a…`。核心 2466/2466、场景 203/203、矩阵 97/97，
两轮制品 167 项一致，归档重定位及 39 项资格核对通过。
双方 `cjAllocationRate=262144`、128 MiB 堆。预检 8/8，前三批仅 CV 超限，第 4 批 20 项对照全部通过，
最大耗时比 0.965400，最大 CV 4.37%。边界整数 DOM 渲染为基线的 73.29%，四项分配均与基线一致。
独立复核仅接受该归档及配置。冻结后 Linux 和消费探针三处变动未覆盖；DR-05 仍须按交付候选独立接收。

**[边界整数 DOM 渲染优化](../acceptance/TRACEABILITY.md#b3边界整数-dom-渲染优化)：源码对照通过，未重签 R5。**
独立服务器固定 R5 分配参数，边界整数 DOM 每文档中位数从 1,236,245 降至 948,405 ns，
12 轮均快于修改前和上游，候选 CV 4.98%。小整数 Typed 渲染比修改前慢 2.47%，仍比上游快。
JSON 包 `-O0`、`-O2` 各 613/613。新归档的正式判定见上方 R6。

**[Y08 R5](../acceptance/TRACEABILITY.md#b3-r5固定分配速率正式计时)：预检全部通过，正式结果 `regression`，未签收。**
沿用 `709f3d36…`，双方固定 `cjAllocationRate=262144`。8 项预检共 512 窗，Typed 小整数渲染基线
原样／观测 CV 为 2.45%／1.30%。两批各 462 窗：首批仅精确数字流式解析 CV 超限，按协议整批重跑；
次批仅 `edges/dom-render` 回退，候选／基线中位比 1.075564，停止。后续源码对照不能替代本轮判定。

**[DR-05 当前归档补证](../acceptance/TRACEABILITY.md#dr-05709f3d36-补证)：未签收。**
同一归档重新核实 63/66 个目标文件。未满足的三份旧见证为 `fs-api.log`、`arrays-negative.log`、
`hit-verdict.log`。独立复核了新版接口与分配对照，不能替代原判据。下一步在新表评审 D-044、
D-018、分配负控及网络断言，迁移全部 1099 个 ID 的旧定位，不修改历史签收。

**[Typed 小整数渲染离散度诊断](../acceptance/TRACEABILITY.md#b3typed-小整数渲染离散度)：固定分配速率参数后，基线两种 CV 均低于 2.2%。**
同一归档和二进制，基线与候选对称设置 `cjAllocationRate=262144`，保留正常 GC 和 128 MiB 堆。
基线原样／观测 CV 从 20.04%／18.82% 降至 2.17%／1.51%，观测／原样中位比 1.008875。
仅此负载的独立诊断，不是默认配置性能。后续 R5 单独评审，不重签 R4。

**Y08 R4 0.5 ms 采样预检扰动停止，未签收；WebSocket 测试竞态已修复。**
- [Y08 R4](../acceptance/TRACEABILITY.md#b3-r405-ms-采样预检) 沿用 R3 归档 `709f3d36…`，独立复核批准 0.5 ms / 98,304 拍采样后单次执行。
  96 个观测窗均达标（10–75 读/窗，最大间距 0.549 ms）；第 3 项 `typed-base/small/typed-render`
  中位比 `1.034244368550`（stock CV 15.2%、full CV 19.5%）超出 `[0.99, 1.01]`，按协议停止，正式窗口 0/462。
- `WebSocketHttp2CrossCloseTest` 偶现 `NoneValueException` 已定位为测试同步竞态：首字节到达对端早于客户端流控登记。
  补入 `Http2Connection.awaitBlockedSenderForTest` 屏障后，`-O2` 定向 100 轮 × 3 例通过。未重跑全量 Daily。

**Typed 优化候选发布三门通过；[Y08 R3](../acceptance/TRACEABILITY.md#b3-r3发布三门与计时预检) 预检无效，未签收。**
Daily `1.3.0-alpha.20261230001009`，锚点 `3eec2623…`，归档 `709f3d36…`。
核心 2458/2458、消费场景 203/203、矩阵 97/97；双轮 167 项一致，归档重定位通过。
独立复核确认第 4 项第 3 个窗口只有一次有效频率读取，未达到两次要求。正式窗口 0/462。
保留本轮停止结论。下次需先为短窗口重新设计并验证观测频率，再冻结、独立评审和取得新授权。

**D-077：通用 `Vector.removeIf` 失败路径已修复，独立行为复核、三门与归档复核通过。**
[候选交付与接收差距](../acceptance/TRACEABILITY.md#d077-filter候选交付与接收差距)。
不授予性能资格或 DR-05 正式签收。
`102051d` 的引用元素反例会重复保留已搬移元素且不使迭代器失效。修复候选只叠加 Vector 实现和测试，
不含并行生成的 API 文档。[反例与候选绑定](../acceptance/TRACEABILITY.md#d077-filter通用向量筛选失败恢复)。
两档集合测试各 97/97，外部引用类型各 4,097 组通过。`@Frozen` 函数体变化，须重编应用与依赖库。
首次修复版 Daily 核心 2,455/2,455、场景 203/203、矩阵 97/97；打包 A 期间因外层时限不足主动停止，
下一轮 Daily 同样通过，但复用已移走的输出路径后出现 `packaging-a/time-target`，
发布入口因目标目录已存在而拒绝启动打包 A。两轮均不具备发布资格，仓外 `interrupted.sha256`
摘要 `02085cba850334bcbf210553d494cad5b59347b368348cd984aa201e3018415b`。
独立新根以同一冻结输入从头执行，核心、场景和矩阵均再次通过，双轮 167 项制品一致，
604 项归档成员逐一复核，静态 Linux 和四路 `combined` 重定位通过。未拼接收据。

**DR-04 第二阶段：历史测量复算通过，未签收当前版 W7。** 原收据 `f4c47114…` 的 192 条有效记录
复算与[候选记录](#dr-04网络第二阶段候选未签收)一致。后续 TCP 选项修复改变了八项输入中的 `engine.cj`。
本轮源码消费通过五档 TCP、HTTP/1.1、短传输及十个上下文阶段的冒烟，不是安装制品正式计时。
保持混合长稳暂停。P4 四个 Linux 适配器仍为源码选配，不纳入基础归档。

**DR-03／DR-05：修复候选的接收前置。** Daily `1.3.0-alpha.20261225001009`、`-O2`，沿用
[DR-03 分配口径](../oros/non-network-completeness.md#dr-03现版专项复核)，源码静态 `small`、`edges`
各 4,096 个整数，内存、流式各读四份，四项均为 1,097,728 字节，输入与工作校验和逐项一致。
仓外 `static-json.sha256` 摘要 `236ec542ac1d0e61cfc3dcdac1e5de7479115b09d37731306cbabddf797d8d52`。
实发 `combined` 另行链接并核对实际装载路径，四项分配和校验和均与静态一致。

**B3 `partial`，Y08-PERF R2 正式批次 `regression`，未签收。** 归档 `2ec93c08…` 的
[R2 复测](../acceptance/TRACEABILITY.md#b3-r2正式计时)通过 8 项预检，执行 462 个正式窗口。
20 项对照中 16 项达标、2 项仅 CV 超限、2 项回退；另 2 项精确数字只测候选。
小整数 Typed 解析为基线的 1.055753 倍，11 对均较慢；渲染为 1.336789 倍，两侧 CV 均超过 12%。
首批即停，不适用仅 CV 超限时的重跑规则。

**[Typed 整数数组优化](../acceptance/TRACEABILITY.md#b3typed-整数数组优化)：源码诊断通过，未重签 R2。**
解析复用已跳过空白的整数入口；紧凑渲染减少窄整数的预留空间，保留宽整数回退。
独立服务器小整数解析和渲染耗时分别为修改前的 0.8125、0.2589 倍，边界整数为 0.8188、0.9374 倍。
后续 R3 使用新归档，不以诊断成绩代替正式结论。

**B3 首轮准入失败（保留原判）。** 归档 `2ec93c08…` 的[首次计时任务](../acceptance/TRACEABILITY.md#b3归档-2ec93c08-的计时准入)
已获授权，时钟和证据保全独立审阅通过。第 3 项预检 `typed-base/small/typed-render`
的观测／原样中位数比为 `0.924848925443`，低于 `0.99`，按协议停止。
独立复核接受停止结论，未执行正式批次，不能判定候选性能。不得在原任务上重试或调整门槛。

**DR-05 旧候选 `2ec93c08…` 未签收。** V2 收据已生成；[迁移与补证](../acceptance/TRACEABILITY.md#dr-05候选补证)
不改变旧表诊断的 976 `partial`、103 `not-run`、20 `n/a`。下一步在新评审表核对变更的定位和断言，
针对新版 SDK 重新核定分配负控、文件和作用域观察点、`fs` 公开表面和 resolver。
本轮 323 对选择器及同门日志已核实；关闭、取消、六个文件场景、五项流／进程、环形缓冲区负控及
两种隔离消费已有独立复核。原命名空间缺 29 个路径；按 V2 收据对账其中 16 个后，未签署的新表
覆盖 53/66 个文件，仍缺 13 个。非定位问题涉及 36 个 ID，须另审断言及实际缺证。
分配负控已定位两项缺口：旧观察器不计内联分配，五读者变异对照也没有产生预期堆增量。不得据此签收零分配。
不能就地修改历史表或把三门结果当作逐项签收。

**D076-R1：冻结候选的采样隔离和实测结果已限定签收。** [D076-R1-CHECK 修复](../acceptance/TRACEABILITY.md#d076-r1-check-修复验证)
已通过独立检视和 41 项复验，限定签收并关闭。历史计时包保持原样，使用现版入口和受信清单重放。
[规则、证据及重放](../acceptance/TRACEABILITY.md#d076-r1-隔离复测)。
独立服务器 Linux x86_64 GNU、Daily `1.3.0-alpha.20261225001009`、库和调用方 `-O2`，
CPU 12、NUMA 0。24 臂均保留 120 个整进程样本。1,114 次 worker 尝试中接收 984 次（含 24 次校准），
拒绝 130 次。其中 6 次全程均值低于单核 10%，但滑窗达到上限。已接收的最高占用为 9.601%。

下表为整进程／进程内中位数比。队列以列表为主对照，显式与自然序各 4 组、MultiMap 4 组
均不高于对照，另列的 8 组堆对照也不高于 1。最接近上限的是引用类型显式队列整进程，不能据此承诺稳定领先。

| 输入 | 显式队列 / std | 自然序队列 / std | MultiMap / std |
| --- | ---: | ---: | ---: |
| Int32 | 0.967 / 0.905 | 0.910 / 0.731 | 0.962 / 0.862 |
| UInt64 | 0.983 / 0.955 | 0.924 / 0.774 | 0.975 / 0.730 |
| 双字段值类型 | 0.985 / 0.949 | 0.972 / 0.916 | 0.946 / 0.694 |
| 双字段引用类型 | 0.998 / 0.983 | 0.996 / 0.974 | 0.966 / 0.915 |

[独立复验](../acceptance/TRACEABILITY.md#d076-r1-check-独立裁决)覆盖 8 路主入口和 4 路队列直接入口。
重放时从已核验收据取得摘要，不从待查清单自签。
结论仅绑定 `98d8558a…` 输入，不覆盖复核时已变化的 `bounded_deque.cj` 和 `bounded_deque_test.cj`，不重签历史候选。

**D076-R2：`MultiMap.removeAll` 隐藏尾槽引用修复已通过独立复核，限定签收。**
[修复证据及边界](../acceptance/TRACEABILITY.md#d076-r2-修复验证)。
部分引用桶先复制有效前缀再删组，完整桶仍直接移交。两档回归均能区分旧实现；原验收探针、
缩容场景及复制失败后的恢复均通过。`@Frozen` 路径变化，需重编消费者。
以下复核结论保留原候选绑定。

**D-076 独立复核：暂不签收。** 20 组对照的中位数比复算均达标，但计时隔离证据不完整，
且 `MultiMap.removeAll` 有引用生命周期违约。两名未参与实现的审阅者分别复核行为和计时，
[决策](../../DECISIONS.md#d-076优先队列进程内同频起跑)、
[裁决、反例与恢复条件](../acceptance/TRACEABILITY.md#d-076-独立验收裁决)。
输入清单 `a35d93750ad1e5c410a31c91e41931cd6f40fc0d2b6e5b0345a8b354a9ea22f1`，
仓外收据 `99cedd90146c9e677a1b0b7801ea54bc2870e7b5e00e70b82455fd52aa7ebd68`。
Linux x86_64 GNU、Daily `1.3.0-alpha.20261225001009`，库和调用方 `-O2`，CPU 12、NUMA 0。
顺序均为 **整进程／进程内** 耗时中位数比，整进程每臂使用 `pyperf command --rigorous` 120 样本。

| 输入 | 显式队列 / std | 自然序队列 / std | MultiMap / std |
| --- | ---: | ---: | ---: |
| Int32 | 0.969 / 0.908 | 0.909 / 0.727 | 0.961 / 0.764 |
| UInt64 | 0.985 / 0.961 | 0.926 / 0.778 | 0.977 / 0.735 |
| 双字段值类型 | 0.990 / 0.959 | 0.976 / 0.925 | 0.951 / 0.574 |
| 双字段引用类型 | 0.995 / 0.973 | 0.990 / 0.960 | 0.960 / 0.736 |

队列使用分两层探测的二分插入，小型整数队列直接移动原位宽槽。`start-v2` 每臂 84 批，
53 次整轮尝试接收 48 轮，192 次有效起跑为 3,599,999–3,600,000 kHz。
各臂退出频率中位数范围 3,402,855.5–3,580,879.5 kHz，未据此筛选。堆对照另列，8 组也满足双上限。
同二进制 D-075 原 63 批队列结果仍保留，显式入口四类进程内比为 1.146、1.148、1.070、1.189，
不能用新结果替换。MultiMap 仍按 D-075 原 63 批测量，整数行内容量 8，整组移除不交付共享槽位。

集合 `-O0`、`-O2` 各 93/93，外部示例、8 路压力与恢复、原 Int64/String 18 臂校验通过。
生产输入与计时包一致；仅新增测试的差异另行验证。冻结体与布局更改要求配套重编。
本次不对 36 组整体签收，不重判 Vector。其余项目不从旧版本拼接为本版成绩。
原窗口无法补齐退出进程计账。R2 修复签收和 R1 新候选重采分别见上方记录。

**BoundedDeque 快照与扩容复核：相对 `f9834931…` 仅含双端队列两文件增量的冻结候选三门通过。**
相对 `f9834931…` 发布输入仅变 `bounded_deque.cj` 与 `bounded_deque_test.cj`。
仓内 6 项测试及 1 项 21,228 组合环绕/空槽释放检查在 `-O0`、`-O2` 下均通过；
`cjcompat` 判定静态与组合 `oros.collection.cjo` API、ABI 均兼容，外部双向跨版动态消费均通过。
同轮核心 2454/2454、场景 203/203、矩阵 97/97、双轮制品 167 项一致，独立重放通过
（[证据与锚点](../acceptance/TRACEABILITY.md#boundeddeque-增量三门复核)）。
冻结后工作树 `vector.cj`、`vector_test.cj` 与 `docs/oros/api.md` 另有变动，不继承本轮资格。

**TCP 选项截断修复：含五项集合及手册增量的冻结候选三门通过。**
`-O2` 下的枚举数组逐项写入在 GC 窗口会丢失缓冲区参数高 16 位，既可能误拒绝 65536，
也可能把 65537 当作 1 交付。`ProviderEngine.tcpOptionBatchFrom` 对合法长度使用数组字面量，
保留原校验、快照与超长批次的回调错误优先级。
[WS-SOCKET-OPTION 复核](../acceptance/TRACEABILITY.md#tcp-存续期选项参数保真)覆盖旧制品反证、双轮静态和动态消费。
相对 `4b78058a…`，除三项 I/O 与网络源码、测试外，仅有 `priority_queue.cj`、`value_groups.cj`、
两份对应集合测试及 API 手册变化。集合 ABI 不兼容，升级须重编；不重判 D076-R1。
冻结后 `bounded_deque.cj` 与 `bounded_deque_test.cj` 另有改动，不在本轮范围内。

**D-074 复核修订：收窄冻结范围并补充重叠右移回归。** 依 D-069、D-071 撤销 `BiMap.init`、
`MultiMap.init`、`Vector.copyToCapacity` 的 `@Frozen`。`cjcompat` 判定 API 兼容、ABI 不兼容，
升级时重编应用与依赖库。[冻结候选三门](../acceptance/TRACEABILITY.md#p2-01-collection-d074通用泛型容器)
通过，不替代性能或独立验收。冻结后 `multi_map_test.cj`、`priority_queue.cj`、`priority_queue_test.cj`、
`value_groups.cj` 和 `docs/oros/api.md` 另有变更，须另验。

前两轮 Daily 均为 2446/2447，`connectionSocketOptionsAreComputedFromTheBinding` 拒绝合法的
`ReceiveBuffer(65536)`。同一批二进制跳过构建复验通过；保留失败记录，固定原源码与 SDK，
仅显式传递工具链、语言区域、临时目录等必要环境，重新执行完整发布入口通过。
该轮未修改 TCP 路径；后续已在同版工具链上复现截断，见上方 TCP 选项修复记录。

**D-075：等语义对照，`COLL-D075-PERF` 未通过。** [义务](../acceptance/TRACEABILITY.md#p2-01-collection-d075通用集合等语义对照)。
从 D-074 四份原调用方用 [`collection_equivalent.py`](../../tests/supplemental/collection_equivalent.py)
派生。保留旧输入和成绩；显式队列与标准库列表、堆共用三路比较器，分组读取和整组删除均交付独立数组。
输入清单 `958a6e36a7923e709660d45322ff87abbe7c917852096c3f09dfbf8d1f6bf66c`，
仓外 `measurements.sha256` 摘要 `391207df1a0b3ed82e6c3a4445d704c072e98c3b8bd24d8689aca8375655ac15`。

Linux x86_64 GNU、Daily `1.3.0-alpha.20261225001009`，独立服务器 CPU 12、NUMA 0，库与调用方 `-O2`。
72 臂校验和与原对照一致；每臂整进程 24 次、进程内 9 轮各预热 1 批取 7 批，排除观测竞争 ≥10% 的批次。
36 组主对照中，33 组进程内不慢、26 组双口径不慢。未达标：`Vector` 四类、`MultiMap` 两种整数、
显式队列除 `UInt64` 外三类、自然序队列双字段值类型。另列的 `std-heap` 八组双口径均不慢，不能代替主对照。
对 `Vector<Int32>` 单独执行 `pyperf command --rigorous` 各 120 次、进程内各 63 批，
整进程 8.681/6.877 ms、进程内 4.704/3.152 ms，仍未追平。

同一候选又核对 4 组严格结果，仓外 `strict-extra.sha256` 摘要
`ceb794b5ce54b2b8553a31fca19ddb8c6d7dc58d14010492c5dd3f1dc6d1485b`。
按整进程／进程内中位数比，`MultiMap` 的 `Int32` 为 1.025／1.067，`UInt64` 为 1.016／0.988；
引用类型队列显式入口为 1.003／1.133，自然序为 0.991／0.971。严格实测 5 组中仅 1 组双口径不慢，
其余 31 组仅筛查。不要将筛查结果与严格结果合并计算通过率。

`-O0`、`-O2` 各 88/88，外部示例、8 路受限堆与恢复对照、原 `Int64` 和 `String` 18 臂校验通过。
整数向量扩容与小队列存储改变内部布局，必须配套重编。维护者选择保持 `Vector` 原对照与生产契约，
不增加另一套原子批删判据。停止无稳定收益的重复调参，保留未达标结论；有新的可验证优化方案时再复测。
未通过独立验收。

**D-074：通用泛型容器优化中，未签收。** [义务与验证范围](../acceptance/TRACEABILITY.md#p2-01-collection-d074通用泛型容器)。

**后续候选**：输入清单 `7287db396fba8338f93566d84301ae852cd76e82a8e9825dace76f557ea394ca`，
仓外 `measurements.sha256` 摘要 `6879fec7cfdc3a107d221c3623b52252963380281b0a6c207072eec9ed12ff4a`。
同下述 SDK、绑定、负载和 24/63 筛查口径，72 个基准臂校验和一致。36 组主对照中，
进程内 26 组、双口径 21 组不慢于 std；`BoundedDeque`、`LinkedHashMap`、`LinkedHashSet`、
`MultiSet` 四类输入均双口径达标。其余 15 组未达标，`COLL-D074-PERF` 仍未通过。
`-O0`、`-O2` 各 85/85，外部示例、映射与集合 8 路压力对照、原 `Int64` 和 `String` 18 臂校验通过。
有序行号复用后可能不再递增，删除改回线性查找。冻结构造、查找及增长路径变动须配套重编，尚未独立复核。

引用类型独立诊断（`diagnostics.sha256` 摘要 `5402d03ad586b0ee4b0655b125a9149ad25fb6436dac304fd42a50d77629cbaa`）：
交替 6 轮，各预热 1 批取 7 批。显式比较器改用一次 `compare` 时队列中位数从 7.84 降至 2.71 ms；
std 多值映射读取改作独立快照时从 2.62 增至 4.23 ms。两项改变调用方的对照只用于定位，不替换主对照。
下一步优先分析 `Vector<Int32>` 的追加、原子过滤与迭代成本；保留原比较器和快照契约。

**前一候选**：
集合源码、包内测试和四类调用方输入清单 SHA-256 `686999a740f2373f4434a5e45330ca9fb75682cbfbde9f017b5b2c55960d88aa`。
Daily `1.3.0-alpha.20261225001009`，Linux x86_64 GNU。`-O0`、`-O2` 各 82/82 通过；
外部示例、映射顺序扩容／索引扩容／清空与集合清空的 8 MB 拒绝恢复和 128 MB 对照均通过。
独立服务器 CPU 12、NUMA 0，库与调用方 `-O2`，交替运行，排除观测到竞争占用 ≥10% 的批次。
每臂整进程 24 次，进程内 9 轮各预热 1 批后取 7 批。72 臂校验和一致。
36 组主对照（队列两入口分别对 `std`，`std-heap` 单列）中进程内 23 组、双口径 12 组不慢于对照。
仓外 `measurements.sha256` 摘要 `6d7bd0d752ef683074443ff6e5cf204e17e0976ed8bb4c61cdb2882cccf8228f`。
这是筛查，不是 `pyperf --rigorous` 签收。`COLL-D074-PERF` 未达标，优先处理 `Vector<Int32>.removeIf`、
`MultiMap.get` 快照与引用类型显式比较器。仍须配套重编和独立复核，不外推旧整数、字符串专项结论。

**D-072：独立代码评审与限定范围验收通过，四项义务均为 `pass`。**
两名未参与实现的审阅者分别复核代码和证据。`D072-R1` 改用含已退出进程的累计 CPU 记账，
原制品重采后 [15 项上界](../../evidence/p2/p2-01-collection-d072-recheck/pooled.tsv) 均 ≤1.05，
最高 1.045682。`D072-R2` 通用集合清空的受限堆与恢复对照 6/6。
[补证收据](../../evidence/p2/p2-01-collection-d072-recheck/receipts.sha256)。
仓外补证 `raw.sha256` 摘要：`16bf2b666f5181538e10a083b9590a69a109c5957335e883aa4ca58a2eaba0fe`。
[决策](../../DECISIONS.md#d-072分离集合清空提交与迭代终态)、
[证据与跨布局限制](../acceptance/TRACEABILITY.md#p2-01-collection-d072分离清空提交与迭代终态)。
`LinkedHashMap`、`LinkedHashSet` 普通方法提交清空，`BiMap` 普通方法处理通用迭代器终态。
`MultiSet` 遍历未能排除超过 5% 的退化，保留原实现。API 兼容，冻结体 ABI 不兼容；须重编依赖库和应用，先升级库再部署消费方。

Linux x86_64 GNU、Daily `1.3.0-alpha.15`，独立服务器 CPU 12、NUMA 0，库和调用方均为 `-O2`。
`fixed → retained` 为同一布局的性能对照。以下为首轮历史记录，不作本次性能签收依据：
`finalready` 9 轮、`eligible72` 追加 72 轮，交错执行；
对结束快照可见的竞争进程，单进程占用单核 ≥10% 拒收整轮；窗口内已退出者可能漏计。
仓库负载预热 1 批、记录 7 批，补充探针预热 2 批、记录 4 或 5 批。
耗时为批中位数（ns）；比值为候选／对照，95% 区间按阶段分层、整轮配对有放回重采 2,000 次。
[15 个关键负载](../../evidence/p2/p2-01-collection-d072/pooled.tsv) 的 `retained` 区间上界均 ≤1.05，
最高 1.046（单项 `BiMap<Int32, Int32>` 迭代）。此结论不覆盖其他类型、后续队列布局或整进程发布门。
`oros.collection.cjo` 减少 6,944 字节，`liboros.so` 增加 1,000 字节。仓外 `raw.sha256` 的 SHA-256：
`e10fda325efb9219adf1fd2c88bac2a212488df122893bd3fbd43ec5dbc8b94d`。

**D-073：D-070 剩余两项已在原负载上追平，待独立复核。**
[决策和迁移](../../DECISIONS.md#d-073字符串分组与小型自定义优先队列)、
[两项复测](../../evidence/p2/p2-01-collection-d073/paired.tsv)、
[验收追踪](../acceptance/TRACEABILITY.md#p2-01-collection-d073字符串分组与小型自定义优先队列)。
`MultiMap<String, String>` 验证预测行的完整键后才追加，用双向链接维护插入顺序，保留独立快照。
`PriorityQueue<String>(maxSize, compare)` 在上限不超过 1024 时以比较器验证前缀预测的插入位置，
最坏移动 `O(n)` 个槽，弹出不比较，遍历和快照为出队顺序；上限更大及自然序仍用堆。
布局及冻结依赖变化，应用和依赖库必须配套重编，不能只替换动态库。

Linux x86_64 GNU、Daily `1.3.0-alpha.15`、库和消费方 `-O2`。独立服务器 CPU 12、NUMA 0，
UTC 2026-12-27 19:49:49–19:53:22，复用 D-070 的同一基准源码、样本规则及校验和，
只选分组和优先队列。整进程／进程内中位数比：分组 0.984×／0.725×，
显式队列对有序列表 0.910×／0.818×、对二叉堆 0.685×／0.489×。
本轮 5 对均达标；与前轮合看 11 对均有达标记录，不是同版 11 对重跑。
仅限该 8 字节 ASCII 语料，未验证其他分布的性能或重新签收全仓发布门。


**D-070：String 泛型容器性能专项 `partial`，双口径 9/11 对达标。**
[决策](../../DECISIONS.md#d-070string-泛型容器性能对照)、
[追踪](../acceptance/TRACEABILITY.md#p2-01-collection-d070string-泛型容器)、
[最终对照](../../evidence/p2/p2-01-collection-d070/final.tsv)、
[收据](../../evidence/p2/p2-01-collection-d070/receipts.sha256)。
保留原入口。`Vector<String>` 改用整数向量的容量策略，`PriorityQueue<String>` 显式比较器按新顺序调用；
升级须重编依赖库及应用。D-071 与本专项有共同输入，前后速度变化不能全归因于单项改动。

Linux x86_64 GNU，Daily `1.3.0-alpha.15`，库与调用方 `-O2`，独立服务器 CPU 12、NUMA 0。
UTC 2026-12-27 18:51:37–19:02:25，18 臂各 120 个 `pyperf command --rigorous` 样本；
进程内正反交替 9 轮，每臂每轮预热 1 批、记录 7 批。校验和均与原逻辑编号匹配。
整进程竞争峰值 4.06%，进程内按轮最高 8.41%。语料为预生成的 21,000 个等长 8 字节 ASCII 串；
整进程含语料初始化，进程内不含。波动和结果仅适用于该输入与构建，不能推广到长串或所有实例。

`Vector` 进程内比值由 14.825× 降至 0.877×。未达标：`MultiMap` 整进程 1.058×，进程内 0.785×；
显式队列对有序列表 1.202×／1.410×，对二叉堆 0.899×／0.837×。两轮完整结果均保留这两项差距。
分组读取仍返回独立快照，对照直接遍历活动列表。显式队列仍调用原比较器，对照直接比较字符串。
继续优化需分别区分快照成本、查找与分组写入成本，以及堆比较次数与回调成本；不能改用自然序替代。
未重跑全仓发布门和独立验收。后续并行修改不继承本轮资格。


**D-071：`Vector` 通用写路径取消四处 `@Frozen`，待独立复核。**
[范围、反例与验证](../acceptance/TRACEABILITY.md#p2-01-collection-d071vector-通用写路径收窄)。
D-069 后的 11 项 F0、68 项 F3 分别余 9、66 项；另有 D-070 新增的两个迭代器 F3。
含 String 专化的集成对照为 149 → 145，不把专化变动计入撤销量。两版 `oros.collection.cjo` 均为
1,271,184 字节，`liboros.so` 均为 1,069,880 字节，532 个动态定义名相同。收益是去掉无用的冻结标注，非制品缩减。

Linux x86_64 GNU、Daily `1.3.0-alpha.15`，独立服务器 CPU 12、NUMA 0，库与调用方 `-O2`。
`finalchecks`、`finaljoin` 各 9 轮，交错顺序；集合负载预热 1 批、记录 7 批，补充探针预热 2 批、记录 4 或 5 批。
时间为批中位数（ns），候选／对照的 95% 区间按整轮配对重采 2,000 次，单一竞争进程占单核 ≥10% 拒收整轮。
通用下标读 32,768 次，单撤 `checkReadable` 或 `checkElementIndex` 耗时变为 3.75 倍或 4.85 倍；两者都撤为 6.90 倍。
筛选对的 `Int32` 扩容探针初测慢 14.56%，同制品按 12 窗、每窗 10 对进程补测，比值 0.999（0.996–1.001）。
集成对 `Vector<Int64>` 组合比值 0.994（0.982–1.010）；`MultiMap` 为 1.108（0.944–1.197），六容器空清理为
1.179（0.880–1.800）。区间跨 1.05 的场景不作非劣判断。未重跑完整发布门。
仓外原始数据、源码和制品清单 `raw.sha256` 的 SHA-256：
`32e76a44c1ccdea010305bbf7cabe6f692d8d1ea1ad47bee99f39d41d948e4c2`。

**D-069：集合首批取消 22 处 `@Frozen`，160 → 138，待独立复核。**
[范围与验证](../acceptance/TRACEABILITY.md#p2-01-collection-d069集合冻结范围收窄)。
Linux x86_64 GNU、Daily `1.3.0-alpha.15`，原始与收窄版本分别以 `-O0` 和 `-O2` 库配 `-O0` 测试，各 61/61。
独立静态与三包 `combined` 消费、两档新旧调用方交叉运行、三项负编译通过。
`oros.collection.cjo` 从 1,163,664 降至 1,108,544 字节。458 个动态定义名不变，但 `cjcompat --abi`
判定移除冻结注解不兼容。应用及依赖库应重编。

独立服务器 CPU 12、NUMA 0、`-O2` 库与调用方。`finalcut` 交替顺序 9 轮；
仓库 `collection inproc` 每轮预热 1 批、记录 7 批，补充探针预热 2 批、记录 4 或 5 批，校验和一致。
表中时间为批中位数（ns），区间按整轮配对有放回重采 2,000 次，竞争进程占用单核 ≥10% 时拒收整轮。
`MultiMap` 组合耗时增加 8.34%（比值区间 0.951–1.121）。混合探针中整数队列交替操作和
`Vector<Int32>` 无命中过滤分别慢 23.97% 和 15.01%；拆为独立程序后，`sites2` 两项比值均约 1.00。
后者按 12 窗、每窗 10 对进程复核，不替代混合结果。不沿用下方历史性能签收，未重跑完整发布门。
仓外原始数据与制品清单 `raw.sha256` 的 SHA-256：
`ae65db55599d9e350d1ec2ca6240d832ac1ed83a6ed9a1f2fedecfb6f19f5a6f`。

**集合与算法性能复核：D-067 11 对、D-065 13 对按各自受测版本达到双口径中位数目标，待独立复核。**
[当前输入](../../evidence/p2/p2-01-collection-d065/current-inputs.sha256)、
[专用与算法全表](../../evidence/p2/p2-01-collection-d065/current-matrix.tsv)、
[BitSet 补测](../../evidence/p2/p2-01-collection-d065/current-bit.tsv)、
[仓外摘要](../../evidence/p2/p2-01-collection-d065/current-raw.sha256)、
[两组收据](../../evidence/p2/p2-01-collection-d065/current-receipts.sha256)。
同下方 D-067 的 SDK、CPU、NUMA 和优化级别。UTC 2026-12-27 16:21:01–16:35:54，
集合与下方 18 臂使用字节相同的程序，算法探针重编后与 D-065 原二进制摘要一致。
25 臂校验和匹配，整进程每臂 120 样本，进程内集合 63、算法 54，竞争拒收 3 轮。
首轮仅 `BitSet` 整进程慢 0.156%。对非零字 `w`，改用 `(w - 1) & (!w)` 直接构造最低置位以下的掩码。
UTC 16:40:53–16:42:00 同工作量重测双方，整进程 8.451441／8.455395 ms，
进程内 4.284465／4.413466 ms。整进程差值小于样本标准差，视为持平。

按变更范围复用证据，不是同一最终二进制全量重跑：前两组完整矩阵与补测间仅 `bit_set.cj`
生产源码及队列测试有差异，其他计时路径不调用位扫描。补测版定向测试 13/13、外部集合示例通过。
本结论仅限指定负载，不扩展至其他泛型实例或发布资格。


**D-067 泛型 `Int64` 矩阵：八个原入口、11 对比较均达到双口径目标，待独立复核。**
[现版输入](../../evidence/p2/p2-01-collection-d067/aligned-inputs.sha256)、
[实测](../../evidence/p2/p2-01-collection-d067/aligned.tsv)、
[收据](../../evidence/p2/p2-01-collection-d067/aligned-receipts.sha256)、
[仓外摘要](../../evidence/p2/p2-01-collection-d067/aligned-raw.sha256)。
原队列候选在[完整矩阵预检](../../evidence/p2/p2-01-collection-d067/pre-alignment-inproc.tsv)中
`MultiMap` 进程内为 1.008×。整数分组表现在仅在需要重排时将新索引容量对齐到已分配行数，
避免行数组从 16 增至 128 后连续重排。代价是 25 个键且已分配 128 行时，索引从原 64 槽变为 256 槽，
多 1,536 字节净槽空间；不预分配行、不改变上限与快照。

Linux x86_64 GNU，Daily `1.3.0-alpha.15`、`-O2`，CPU 12、NUMA 0，服务器 UTC
2026-12-27 16:08:36–16:19:25，沿用原 18 臂顺序和工作量，未额外预热。逐臂整进程 120 样本，
进程内剔除首批、交替顺序 9 轮各 7 批，2,160／1,134 样本；原校验和均匹配。
整进程竞争最高 4.59%，进程内拒收 1 轮，保留轮最高 1.13%；半秒监控可见短时后台活动。
显式队列对有序列表 0.988×／0.918×，对二叉堆 0.919×／0.918×；`MultiMap` 0.967×／0.943×。
此前队列专项有反向结果，不能据单轮宣称稳定领先。

默认定向测试 18/18，优化库配两档调用方各 12/12，整数队列及分组表压力对照 4/4，集合示例通过。
冻结后仅补 `priorityQueueObjectComparatorRollback`，对象槽扩容、下沉失败、重入拒绝及身份恢复
在四种静态组合通过；优化测试另单跑弱引用。输入清单包含该测试，仓外 `build.sha256` 绑定采样时源码。
自动复杂度未测。未复跑发布门，既有阻断不由性能结果解除。下文保留历史轮次。


**D-067 队列五臂复测（partial）。** [结果](../../evidence/p2/p2-01-collection-d067/heap-paired.tsv)、
[绑定](../../evidence/p2/p2-01-collection-d067/heap-paired.sha256)（前六项相对仓库，其他相对仓外任务目录）。
通用队列每次提交两层已验证路径，奇数深度单独提交末层；自然序整数堆缓存数组和两个子值。
两者不改增长、回调或等值取左规则。默认队列测试 7/7；优化测试两档库分别 6/6，
另单跑 `priorityQueueWeakRefReleases` 均通过，未推断全包 GC 稳定性。
整数堆契约、上限、差分、所有权、动态两档调用方三入口及集合示例通过。自动复杂度未测。

同下方机器绑定与工具链，服务器 UTC 2026-12-27 15:56:55–16:00:10。另纳入 `opt`，无额外预热。
每臂整进程 120 样本、进程内 63 样本，校验和均为 `2757788769231132`；竞争拒收两轮，
保留轮次最高 3.67%，整进程最高 3.47%，半秒监控有短时竞争。
三入口均快于 std 二叉堆；对 std 有序列表，具体入口两项达标，显式和自然序整进程达标，
进程内仍分别慢 5.9% 和 5.3%。未重测其他负载或发布门。以下为前序候选。

**D-067 紧凑堆（partial）。** `PriorityQueue<Int64>(n, compare)` 保留通用队列的比较与提交顺序，
按原档位懒增长；整数槽不再存 `Option`。共用上浮、下沉和提交逻辑，重编消费方。
[中间候选](../../evidence/p2/p2-01-collection-d067/heap-compact.tsv)对有序列表仍慢；
改为固定移位回放并在索引范围已证明的四个内部循环使用 `@OverflowWrapping`。
[最终对照](../../evidence/p2/p2-01-collection-d067/heap.tsv)、
[额外预热对照](../../evidence/p2/p2-01-collection-d067/heap-warm.tsv)、
[摘要](../../evidence/p2/p2-01-collection-d067/heap.sha256)（前六项相对仓库，其余相对仓外任务目录）。

沿用下方工具链、绑定、负载和样本量，UTC 14:41:59–14:44:34，四臂校验和一致。
整进程各臂竞争最高 3.30%，进程内整轮最高 4.28%，半秒短窗峰值 61.45%。
显式入口对二叉堆为 0.926×／0.798×，对有序列表为 0.997×／1.058×。
自然序对二叉堆为 0.837×／0.815×，对有序列表为 0.902×／1.080×，后者进程内也未达标。
因批次耗时波动，另在每次进程内采样前对各臂执行一次同命令、核对校验和；
仅替换进程内观测，整进程数据沿用。此时对有序列表为 0.989×，不能取代原门槛。
两档库搭配默认测试均 7/7；搭配优化测试均 6 通过、1 跳过（按原轮 GC 波动范围过滤
`priorityQueueWeakRefReleases`，未验证优化调用方的弱引用释放）。动态库两档调用方及集合示例通过。
未重跑其他容器或发布门；复杂度无自动测量。待复核有序列表差距与批次波动。
后续只读检查：CPU 12 的 `intel_pstate` 策略为 `powersave`（1.2–4.0 GHz），
缺少获准使用的免密管理权限，未更改策略、未执行 `performance` 对照。
没有原轮逐批频率记录，不能将差距归因于调频。

**D-067 显式比较器复测（partial）。** [输入与原始结果摘要](../../evidence/p2/p2-01-collection-d067/comparator.sha256)
前三项相对仓库，其余相对本轮仓外构建目录。通用队列构造时多分配一个回调槽，消费方重编；
`Int64` 优化调用方的比较循环不再逐次装箱，仍间接调用原闭包。下沉保留先比较后提交及低位优先路径。
队列默认测试 6/6，四种静态优化组合各通过 5 项非 GC 测试，动态优化库两档调用方校验和一致。
自动复杂度未测，未重跑发布门。

同下方 Daily、优化级别、绑定与工作量，服务器 UTC 2026-12-27 14:12:42–14:15:03，
四臂校验和均为 `2757788769231132`。整进程 120 样本／进程内 63 样本中位数（ms）：
显式 `7.118249 / 3.069903`，std 有序列表 `5.975119 / 1.888321`，
std 二叉堆 `6.432193 / 2.755401`，自然序 `5.363405 / 2.196263`。
整进程各臂竞争最高 3.28%，半秒监控峰值 53.91%，进程内波动较大。
显式入口仍慢于两种对照；下一步评估不改变回调顺序的存储访问优化。以下保留原轮结果。

**D-067：8 个泛型容器的 `Int64` 对照中，7 个原入口两项中位数均低于 std；显式比较器队列未追平。**
[实测表](../../evidence/p2/p2-01-collection-d067/perf.tsv)、
[校验清单](../../evidence/p2/p2-01-collection-d067/receipts.sha256)、
[验收义务](../acceptance/TRACEABILITY.md#p2-01-collection-d067泛型容器与自然序队列)。
本轮由泛型类本身选择紧凑存储，调用方不使用 `Int64*` 类。活迭代器保留公开容器，
失效时同时断开存储和容器引用。使用者升级应重编，特别注意 `Vector<Int64>.capacity` 的增长变化。

Linux x86_64 GNU、Daily `1.3.0-alpha.15`、`cjc -O2`、CPU 12、NUMA 节点 0，
服务器 UTC 2026-12-27 11:15:43–11:26:21。18 臂校验和与历史工作量一致。
`pyperf 2.10.0 command --rigorous` 每臂 120 个样本，竞争按单臂整窗进程 CPU 增量计算，
最高 4.60%。进程内逐轮交换次序，因竞争 ≥10% 拒收整轮 2 次，保留 9 轮，每臂 63 个样本，
最高整轮竞争 0.98%；半秒采样可见短时后台活动。两种口径均取中位数，不把整进程成本当作 API 延时。
同一构建中 `PriorityQueue<Int64>(n, compare)` 对二叉堆基线为 2.167×／9.489×，
新 `PriorityQueue<Int64>.natural(n)` 为 0.842×／0.732×。显式比较器必须保留调用语义；
原轮编译器在比较热循环生成装箱和间接调用。

`-O0` 测试配两档库均为 57/57，静态四种优化组合及 `combined` 两档调用方对照一致。
曾发现优化库配默认调用方时，泛型类型模式匹配把非零整数变为零，现已改为显式检查转换。
压力测试 40 路加 6 路通过，区分通用存储实际分配失败、紧凑表增长失败和原地换值。
当前全优化工程的 13 个单测失败／错误与 D-065 源码同级别对照名称一致；全优化示例的
3 个 8 MB 场景仍未捕获分配失败。**性能测量不是发布签收**。自动复杂度度量 `not-run`；
独立复审指出的活迭代器所有权已修复并补测，最终版本待复审。

**D-065：冻结候选的 11 个集合与算法场景、13 对比较均达到双口径耗时目标，待独立签收。**
[受测输入](../../evidence/p2/p2-01-collection-d065/selected.sha256)、
[收据](../../evidence/p2/p2-01-collection-d065/receipts.sha256)、
[义务](../acceptance/TRACEABILITY.md#p2-01-collection-d065具体集合与算法性能对照)。
Linux x86_64 GNU、Daily `1.3.0-alpha.15`：首次并行单测 61/62，
`int64ContainersWeakRefReleaseOwner` 的 `Int64MultiSet` 耗尽分支未观察到回收；未改断言，
同一测试二进制单跑 3/3 通过，`cjpm test src/collection src/algorithm -j1` 串行 62/62 通过。
尚不能排除 GC 相关波动。8/128 MB OOM 与对照共 36/36；静态及仅含 `iter`、`algorithm`、
`collection` 子包的 `combined` 重定位示例、负编译、各 3 项 `-O2` 外部断言和旧 D-063
消费者加载新库均通过。`collection`／`algorithm` 的 `.cjo` 标记数为 49／0；不代表全库发布验收。

`Int64Vector` 调整可观察的容量增长档位；`Int64MultiMap` 用内联组、超出后转环及双向键序，
不改变快照和失败语义。复审后恢复 `BitSet` 原首次增长策略，修正重复 16 位键的散列聚集。
按 §2.5，复杂度自动度量 `not-run`；向量标记与压缩分离，分组表保留独立的扩容与摘链逻辑，
以便检查分配失败时的提交次序。正式独立签收待办。

[逐项实测](../../evidence/p2/p2-01-collection-d065/perf.tsv)、
[计时收据](../../evidence/p2/p2-01-collection-d065/perf-receipts.sha256)。
11 个场景中，整数算法含 16、64 两档，优先队列同时对照二叉堆和有序列表，合计 13 对、25 个变体。
Oros/std 耗时中位数：整进程 0.568–0.972，进程内 0.276–0.915。所有校验和均与 D-063 一致。
`Vector` 的 std 进程内样本 5.49–26.08 ms，波动较大；倍率不代表单个操作或泛型容器性能。

与 DR-04 重叠的旧轮次全部作废。长稳取消并确认进程退出后，于服务器 UTC 2026-12-26
20:48:20–21:03:59 重新采样。CPU 12、内存节点 0，`cjc -O2`，同一可执行文件内切换对照臂。
`pyperf 2.10.0 command --rigorous` 每臂 120 样本，按各臂整窗进程 CPU 增量计算，最大竞争 4.38%。
另有短时后台活动，非零干扰。首组进程内两轮竞争超过 10%，整组弃用；重新正反序交替采样，
按整轮竞争 ≥10% 拒收 3 轮，取 9 个合格轮次（最高 0.43%），每臂集合 63、算法 54 个预热后样本。
`selected.sha256` 对应构建时输入；采样期间工作树 `src/core/cjpm.toml` 新增 `-O2` 配置，
不参与本轮直接 `cjc` 构建。其余 37 项输入、冻结程序和运行库摘要核对一致，不据此续签发布资格。

**D-073 集合变更：八项增量的发布三门通过。** 相对下方 `93cf0a1e…` 的发布输入，
仅 `multi_map`、`multi_map_test`、`multi_set`、`priority_queue`、`priority_queue_test`、
`string_groups`、`string_priority_queue` 七个仓颉文件及 [API 手册](../oros/api.md) 变化。
首次运行两轮打包的编译器版本及 `bytes` 制品不同，交付复核拒绝。保留原轮，
在同一源码上用独立 SDK 副本从头重跑，运行前后 SDK 文件摘要一致。
Linux x86_64 GNU、Daily `1.3.0-alpha.20261225001009`、`-O2`：核心 2430/2430、消费 203/203、
矩阵 97/97；两轮集合 8/128 MB 对照通过，167 项制品及锁文件逐件一致，
[交付复核](../oros/release-ledger.md#4-复现方式)通过。仓外 `release-anchor.json` SHA-256
`2f9c0b2e71d8c2388386165c7e1b4a6f50009ffe2d3e56610c214ad86d103d3d`。
不覆盖冻结后继续变更的集合、消费探针、验证脚本和文档；不替代独立评审。

**D-066 后续三门：含 WINDOW_UPDATE 异常身份回归的冻结版通过。**
Linux x86_64 GNU、Daily `1.3.0-alpha.15`、`-O2`。
[集成回归](../../src/core/src/http/migrated_w5_http2_test.cj)在写者退役后两次核对原始异常身份。
核心 2427/2427、消费场景 203/203、矩阵 97/97；两轮独立打包的 167 项逐件一致，
[交付复核](../oros/release-ledger.md#4-复现方式)通过。仓外 `release-anchor.json` SHA-256
`93cf0a1e34f946654a62e78680dd316e7e5e974f26692ff35de5d1e56b14fac9`。
冻结后 7 个集合文件和 `docs/oros/api.md` 已变化；包含这些变更的候选须另验。

**D-066：六包回归与冻结候选三门通过。** Linux x86_64 GNU、Daily `1.3.0-alpha.15`、`-O2`。
六包 1338/1338，含下方全部 11 项。HPACK 字段超限显式抛出领域异常；文件流与 JSON 测试保留动态分派；
分配夹具保留真实数组，集合弱引用检查保活指定对象并对迭代器所有者设置不可达对照。
WINDOW_UPDATE 在实际写出时注入故障，验证后续读取、接纳拒绝及一次物理中止，独立进程 24/24。
[同轮三门](../acceptance/TRACEABILITY.md#dr-04网络第一阶段)覆盖历史 41 项、原 OOM 和双轮制品比对。
本次解除该快照的构建阻断；后续集合及文档变更须另验，不续签 W7 或正式交付。

**D-066 历史阻断。** 在 `5a2fd64` 的独立副本上叠加本轮网络与构建变更，
不含并行集合改动。Linux x86_64 GNU、Daily `1.3.0-alpha.15`，见
[证据索引](../../evidence/wirestack/dr04-d066/SHA256SUMS)与[义务](../acceptance/TRACEABILITY.md#dr-04网络第一阶段)。
时钟 8/8、字节静态及小型 combined 外部消费、17 个流与网络定向场景通过。
完整 Daily 核心 2399 项中 2358 通过、16 失败、25 错误；未进入后续消费矩阵。
原集合示例 `-O2` 独立打包复测：128 MB 三项通过，8 MB 的 `order`、`index`、`clear` 均未捕获
预期分配失败，退出 1。未继续双轮打包，未发布。下一步先解决优化构建下的失败，再重跑原门槛；
暂不开始第二阶段，不重启已取消的长稳。

**网络协议复核（修复前）。** Linux x86_64 GNU、Daily `1.3.0-alpha.15`、`-O2`。
[HTTP/2 连接回归](../../src/core/src/http/http2_connection_test.cj)覆盖 PRIORITY 与 WINDOW_UPDATE 错误范围、
满队列排空时的两种 ACK、Push 父流围栏与无关排队 RST 的分别占槽。
[multipart](../../src/core/src/http/multipart_test.cj)覆盖丢弃部件时的截止及取消，
[系统信任](../../src/core/src/tls/migrated_trust_selection_test.cj)覆盖无能力、缺快照与显式快照。
同一批二进制定向 159/159，文件生命周期 5/5、原生探针和 `files`、`files-http` 通过。
六包合跑 1327/1338；10 项与 [D-066 失败清单](../../evidence/wirestack/dr04-d066/daily.tsv) 同名同状态，
另有 `windowUpdateUsesCallerTotalBudgetAndRetainsWriteFailure` 在管道终结时报错，定向复跑通过。
该轮未重建 AWS-LC 或重跑完整发布门槛。

**DR-04：W7 未签收。** 基于 `5a2fd64` 与 DR-01/02 的重定位安装制品，
[独立服务器对照和复跑入口](../oros/wirestack-matrix.md#dr-04安装版网络对照与长稳)、
[证据清单](../../evidence/wirestack/dr04-5a2fd64/SHA256SUMS)。
诊断轮 HTTP/1.1 吞吐约为同版 stdx 的 13%，五档 TCP Direct 均落后于原生；缺整窗独占证明，须另测。
60 秒预检通过。首轮长稳与另一组采样重叠作废。第二轮按维护者要求取消，
[中断记录](../../evidence/wirestack/dr04-5a2fd64/cancelled.sha256)没有终态，不计作通过或产品失败。
长稳已停止，未安排重启；后续先处理网络性能，不能续接短样本。

**DR-03：JSON 与 P4 现版复核（`ed10a01fc946fe7b1f094b95e0d1bd0f8524d945`）。**
Linux x86_64 GNU、Daily `1.3.0-alpha.15 (cjnative)`，使用下述 DR-01 的 `f9b7b05b…` 安装包及同源三门。
[复核范围和限制](../oros/non-network-completeness.md#dr-03现版专项复核)、
[义务索引](../acceptance/TRACEABILITY.md#dr-03现版证据)、
[留存清单](../../evidence/non-network/dr03-ed10a01/SHA256SUMS)
（SHA-256 `af8e817269fc89a1ab3ab36db2f17f43da73dd8d627a1e7f771837c15c3d83d9`）。
JSON 已关联 1,128 条 API、3,965 个独立事件、90 条分组输入及 58 项 Oros 义务；
P4 的 D-049／050／051 共 82 项均有当前观测。复核不更改历史签收。B3 仍为 `partial`：
正式性能须先为本候选另行冻结、评审和授权。P4 四个 Linux 适配器为源码选配，不在基础包内。
后续分别处理性能资格、选配发行范围和 DR-05 独立交接。

**DR-01／DR-02：现版交付工具与专项复跑。** [操作入口](../oros/release-ledger.md#现版候选从三门到接收)、
[接收端](../oros/trial.md#复现命令)。Linux x86_64 GNU、Daily `1.3.0-alpha.15 (cjnative)`，
复核 `16eec46c` 的三门锚点 `7bfc6f045a76e7f38cbba89c50f8f72db8d8d537cd4ca470c917338c17aef0a4`；
1,171 项输入未变，沿用 2,391 项核心单测、203 场景、97 行矩阵和两轮一致的 167 项制品。
重新导出的 593 项归档 `f9b7b05b73e627f6898aef4e24a6236d1c75d67a7ea45dd0c6815d30e91c1739`
通过安装手册及许可链接检查、静态 Linux 和四路 combined 重定位、现版收据重放。
收据 `e89f9e0bf069a02a9de061bda89873d9fd78ac5abc38e0122c03ecb2020632bd` 仅用于工具验证，
本地基准不作正式性能证据；历史首版用 `8365547` 的原接收工程复核。未签发新版本逐项裁决或接收结论。

- Wirestack 分版复核覆盖 397 个源码输入、1,084 个上游用例映射；历史门清单 329 项中原缺 4 项。
  `validate_wirestack_protocols.sh` 通过，随后串联的安装复验因使用中间归档而拒绝，整条命令退出 1。
  改用最终归档单独重跑 `wirestack-relocated.sh`，355 项同源输入、ALPN 和自适应池通过。
  解析器与 TLS 分区另行通过；未重跑整条串联命令。
- [JSON 差分](../oros/json-linear-regex.md#lr01lr0708复跑)：`e62db95961` 与现版探针构建通过，
  3,513 行差分结果一致。缺少原冻结大文档与图片语料，未重跑 `boundaries.py`、`measure.py --check`。
  下一步仍按候选范围独立复核 JSON、P4、W7 和正式交付，历史签收不自动续期。

**Collection 基础设施专项（C2 `LinkedHashMap` 已通过独立代码审查与验收复审签收）。** 依据 [D-060](../../DECISIONS.md#d-060c2-插入保序映射-linkedhashmap)、[API 手册](../oros/api.md#插入保序映射d-060)、[实施切片 `P2-01-collection`](IMPLEMENTATION_PLAN.md#p2-01-collectionc2-插入保序映射设计) 及 [`COLL-LHM-*`](../acceptance/TRACEABILITY.md#p2-01-collectionlinkedhashmap-义务)，[`src/core/src/collection/linked_hash_map.cj`](../../src/core/src/collection/linked_hash_map.cj) 实现纯仓颉 `LinkedHashMap<K, V> <: Iterable<(K, V)>`（288 SLOC、15 个直接构造/方法、零 Oros 生产或测试依赖），并由未参与实现的 `CodeReviewer`（Round 2 `APPROVED`）与 `AcceptanceVerifier`（Round 3 `APPROVED`，[12/12 `pass`](../../evidence/p2/p2-01-collection/acceptance.tsv)）完成独立复审，绑定 [selected.sha256](../../evidence/p2/p2-01-collection/selected.sha256)（11 项输入）与 [receipts.sha256](../../evidence/p2/p2-01-collection/receipts.sha256)（31 项回执，Linux x86_64 GNU、`1.3.0-alpha.20261221001010`）：含 `core` 全包 2,316/2,316（`oros.collection` 13/13）单测、[`examples/collection`](../../examples/collection/src/main.cj) 静态与排除 `src/core/src/testing/*` 的纯库 `liboros.so` 重定位 `combined` 消费（`nm -D` 零测试/原生符号）、三路 `8MB` 真实 `OutOfMemoryError`（`insertNew` `order`/`addIfAbsent` 与非空 `clear()`）、静态/`combined` 各 6+3 项负编译拒绝及隔离 Daily `collection-values` overlay 实跑。不改变既有 `P2-01` 历史签收及 `SUPPORT.md` 首版基线；`LinkedHashSet` 与 `Vector` 未实现；独立服务器正式性能对比仍为 `not-run`（详见[独立验收记录](#p2-01-collection-独立代码与验收复审)）。

- **全仓发布门接入与三门重放（Linux x86_64 GNU、`1.3.0-alpha.20261126001016`）**：已在 [scripts/release_inputs.py](../../scripts/release_inputs.py) 与 [scripts/validate_packaging.sh](../../scripts/validate_packaging.sh) 接入 `examples/collection`、`combined-collection`、6 路 `8MB`/`128MB` OOM 日志及静态/`combined` 负编译拒绝检查；基于 `34f0e646f5` 同源码归档运行 `scripts/release_runner.py` 并在独立仓外目录通过 `scripts/verify_delivery.py`：`PASS delivery common=562 daily=149 packaging=392 scenarios=203 matrix=97 artifacts=167 overlays=6 logs=207`（锚点 `release-anchor.json` SHA-256 `50fba071809eaa022bc023917f0dfa00496773c9db3a5a9330e7beaec00a6b4f`，双轮 `artifacts.sha256` 一致且摘要为 `88f890e9a5d4960cd712fc420c00c68619efa1936b1edf80e653163fa619cfc6`，含 `core` 2,228/2,228 与 `oros.collection` 13/13、Daily `collection-values`、静态及排除 `src/core/src/testing/*` 的纯库 `liboros.so` 重定位 `combined-collection`，[仓外交付回执摘要](../../evidence/p2/p2-01-collection/delivery.sha256) 58 项）。[signoff.sha256](../../evidence/p2/p2-01-collection/signoff.sha256) 仅保留提交字节与 `20261221` 轮 Round 3 签收快照一致的 7 项（`DECISIONS.md`/`TRACEABILITY.md`/`PROGRESS.md`/`docs/oros/api.md` 原快照混有未提交并行修改及后续发布门说明更新，未混入本次提交校验）。
- **D-061 强制立项 C1–C5（2026-12-24，不含 C6）**：维护者覆盖原「待消费证据裁决」门槛，正式立项 [Collection C1–C5](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5)（`Vector`、`LinkedHashSet`、`C3`、`C4`、`C5`）；2026-12-23 事实证据与 D-060 `LinkedHashMap` `12/12 pass` 签收保持不变，立项切片见 [IMPLEMENTATION_PLAN.md](IMPLEMENTATION_PLAN.md#p2-01-collection-c1-c5d-061-立项切片)，立项义务（全部 `not-run`）见 [TRACEABILITY.md](../acceptance/TRACEABILITY.md#p2-01-collection-c1-c5d-061-立项义务待设计与实现)。
- **C1–C5 设计冻结与独立设计评审签收（2026-12-24，Rev 3）**：[docs/oros/collection-c1-c5-design.md](../oros/collection-c1-c5-design.md)（10 个独立切片、103 项原子义务，全部 `not-run`）经 `DesignRevCore` 与 `DesignRevRelAndAcc` 三轮独立只读评审（Round 2 关闭 19/19 发现项；Round 3 复核 `BiMap` `BiEntry.value: var` 消除 `forward.add` 孤立回滚风险及 `§5.2`/`§6.2`/`§8.2` 补齐），双方均签发 `APPROVED_FOR_DESIGN_FREEZE`。
- **C1–C5 独立代码审查、验收与独立 NUMA `pyperf` 采样完成（2026-12-24，Rev 4，102/103 `pass`、`COLL-C5-PERF` `partial`）**：依 [D-062](../../DECISIONS.md#d-062接受最新-130-cjnative-daily-sdk)，使用本机最新 Daily `1.3.0-alpha.15 (cjnative)`（`cjpm 1.3.0-alpha.15`、GCC `16.2.1 20260810`、Linux x86_64 GNU）完成：`CodeRevCore`/`CodeRevRelAlg` 三轮独立代码审查（关闭 16/16 发现项，Rev 4 将全部 8 个 C1–C4 容器统一改为 `WeakRef<*ModToken>` 破环，5 试次 release 实测均 `ownerCleared>=1/5` 而强环 `D-060 LinkedHashMap` 为 `0/5`），9/9 切片 `PASS`；定向单测 `oros.collection` 44/44 + `oros.algorithm` 3/3（47/47 零警告）、静态与排除 `src/core/src/testing/*` 的纯库 `liboros.so` 重定位 `combined` 消费（`PASS collection-c5`、`readelf`/`nm` 零 `oros.testing`/`ol_*`/OpenSSL/ELF-TLS 符号）、全 8 容器 `==`/`hashCode`/`List`/`Set`/`Map`/内部成员负编译拒绝、以及 20 路径 × 双模式 **40/40** `ulimit -v 1048576` `8MB`/`128MB` OOM 探针全绿。已同步自 [tests/consumer/negative/collection_unselected.cj](../../tests/consumer/negative/collection_unselected.cj) 与 [scripts/validate_packaging.sh](../../scripts/validate_packaging.sh) 移出 `LinkedHashSet`/`Vector`（仅留 `nextOrderCapacity` 并复验通过）；历史 `evidence/p2/p2-01-collection/`（`cd01e83`）未改（`10/11 OK`，仅 `collection_unselected.cj` 预期切换）。10 份独立切片证据目录 `evidence/p2/p2-01-collection-c*/`（`receipts.sha256` 已绑定全部外部 C5 探针源码与 `exhausted-owner-cycle.log`）经 `AcceptRevC5` 三轮独立审计签发 `VERDICT: ACCEPTED`。随后补齐 [bench/src/collection.cj](../../bench/src/collection.cj) 10 组对照并在 2 节点 96 核独立 NUMA 服务器（CPU 12、node 0、`pyperf 2.9.0 --rigorous` `n=120`、竞争 CPU `2.05%–4.02%`）完成 `COLL-C5-PERF` 采样（[perf-pyperf-summary.tsv](../../evidence/p2/p2-01-collection-c5/perf-pyperf-summary.tsv)、[perf-inproc.tsv](../../evidence/p2/p2-01-collection-c5/perf-inproc.tsv)）：`-O2` 含启动比值 `oros/std` 为 `1.85×–12.26×`，同机进程内 `-O2` 为 `1.12×–40.45×`（`default-o0` `inproc` 下 `bit-set` `0.27×`、`algorithm` `0.96×`、`priority-queue` `10.92×` 等，基线模型与标志口径见 [perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md)）；因未预设成本阈值且未复核记 `partial`，20 份原始 JSON 按 AGENTS §8.1 留仓外（SHA-256 见 `perf-pyperf-runs.tsv`）。
- **无 `@Frozen` 审慎优化：完成 `oros.algorithm` 批处理单次分派（2026-12-25）**：因 `@Frozen` 构成单向不可逆 `.cjo` ABI 负担，8 个泛型容器与 `oros.algorithm` 均不加 `@Frozen`（见 [api.md](../oros/api.md#集合容器与算法增量d-061) 与 [perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md)）；已在 [algorithm.cj](../../src/core/src/algorithm/algorithm.cj) 与 [algorithm_fast_path.cj](../../src/core/src/algorithm/algorithm_fast_path.cj) 为全部 6 个整数组入口新增 `Int64`/`String`（`groupBy`/`countBy` 含 `(Int64, Int64)`/`(String, String)`）包内非泛型分派，`oros.algorithm` 单测 `4/4` 通过、`.cjo` 零 `Frozen`、内部函数外部不可访问，本机 `-O2` 归因探针 `Int64` 6 函数静态 `8.18 vs 7.23 ms`、`String` 5 批中位 `33.2 vs 25.8 ms`。因绑定源码变化且原快照未就地修改，`COLL-ALG-*` 7 项及 `T013` 当时标为 `stale`（当时总账 **95/103 `pass`、1 `partial`、7 `stale`**），后续已在 `D-063` 复审恢复为 `pass`；`COLL-C5-PERF` 仍为 `partial`。
- **`D-063` 性能收口与独立 NUMA `pyperf` 复测完成（2026-12-26）**：按 [D-063](../../DECISIONS.md#d-063collection-专项受控-frozen-与具体类型增量追平标准库) 仅对 `BitSet` 与 `BoundedDeque<T>` 热路径标注受控 `@Frozen`（`oros.collection.cjo` `24` 源码 `@Frozen` + `8` getter = `32` 处 `Frozen`），为 `oros.algorithm` 新增零 `@Frozen` 的 `String` `groupBy`/`countBy` 重载（`oros.algorithm.cjo` `0` 处 `Frozen`），并新增 7 个零 `@Frozen` 具体类型 `Int64{Vector,LinkedHashMap,LinkedHashSet,PriorityQueue,MultiMap,MultiSet,BiMap}`。独立 NUMA 服务器 `pyperf 2.10.0 --rigorous`（`n=120`、CPU `12` / `membind=0`、`Daily 1.3.0-alpha.15`、`-O2`、R2 竞争 `<4%` / R1 `not-recorded`、校验和全一致）结果见 [perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md)：6/10 项 + `alg-int` 已优于 `std`（`bounded-deque` `0.556×`、`priority-queue` vs `std-heap` `0.819×`、`alg-int` `0.958×`/`0.980×`、`linked-hash-map` `0.968×`、`linked-hash-set` `0.977×`、`multi-set` R2 `0.980×` / R1 `1.004×`）；用户确认维持 `D-063` 边界不扩 `@Frozen` 或公开重载，余 5 项底线如实记录（`alg-str` `1.012×`、`bi-map` `1.083×`、`multi-map` `1.180×`、`bit-set` `1.206×`、`vector` `1.570×`）。原始 JSON 留仓外 `$HOME/.cache/agent-tmp/oros-d063-{srv,r2}-out/`。已修复 `CR-D063-1`/`2`/`4`/`5`/`6`/`8` 与 `AR-D063-1..11`，捕获 [evidence/p2/p2-01-collection-d063/](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)（`58/58` 单测、`22/22` OOM、静态/`combined`/重定位消费与负编译全过，零隐私命中）并通过独立 Round 2 复审（`CodeRevD063R2`: `PASS`；`AcceptRevD063R2`: `ACCEPTED_WITH_NOTES`）。`COLL-C5-PERF` 已补跑严格同版本 Round 3（受 `CR-D063-1`/`2`/`5`/`6` 影响的 5 对：`linked-hash-map` `0.984×`/`-0.218 ms`、`linked-hash-set` `0.987×`/`-0.170 ms`、`bi-map` `1.020×`/`+0.306 ms`、`multi-map` `1.077×`/`+0.969 ms`、`vector` `1.339×`/`+5.280 ms`；`20M` 二进制含 `~+7 ms` 常量启动偏移，配对差值与 R1/R2 一致，10 份 JSON 留仓外 `$HOME/.cache/agent-tmp/oros-d063-r3-out/`）并按 [perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md) 收口门槛转为 `pass`。当前 C1–C5 总账 **103/103 `pass`、0 `partial`、0 `stale`**；[`P2-01-collection-d063`](../acceptance/TRACEABILITY.md#p2-01-collection-d063d-063-受控-frozen-与具体入口义务) **`10/10 pass`**（已补跑 [d063_oom_targeted.cj](../../evidence/p2/p2-01-collection-d063/d063_oom_targeted.cj) / [oom-targeted.log](../../evidence/p2/p2-01-collection-d063/oom-targeted.log) `14/14` `-O0` `8MB`/`128MB` 并经 `AcceptRevD063R3` `ACCEPTED_WITH_NOTES` 独立复核，关闭 `I64-LHM`/`LHS`/`MM`/`BM` 分支覆盖缺口）。
- **全仓集成与发布门禁（2026-12-26，Daily `1.3.0-alpha.15 (cjnative)`，与 `SUPPORT.md` 历史基线 `1.3.0-alpha.20261126001016` 分开记账）**：已将 D-063 冒烟并入 [examples/collection/src/main.cj](../../examples/collection/src/main.cj)（`[collection] d063=ok`），新增 [tests/consumer/negative/collection_d063.cj](../../tests/consumer/negative/collection_d063.cj) 并接入 [scripts/release_inputs.py](../../scripts/release_inputs.py) 与 [scripts/validate_packaging.sh](../../scripts/validate_packaging.sh)（含 `oros.algorithm.cjo` 零 `Frozen`/零 `oros.collection` 引用与 `Int64*` `List`/`Map`/`Set`/`==`/`hashCode` 拒绝）；完整 `scripts/validate_packaging.sh` 通过（`logs=224`，静态与重定位 `combined` `collection` 及 `collection_d063.cj` 38 错误拒绝全绿）；完整 Daily `scripts/validate.sh` 通过（`core` `2,391/2,391`、`203/203` 场景、`97/97` 矩阵行、`logs=207`、`daily-pass.sha256` 已生成）。
- 下一步：按需提交本轮 `COLL-C5-PERF` 与门禁集成改动；`C6` 维持暂缓（未重跑 `20261126` 历史基线与 `release_runner.py` 双轮发布重放）。

**D-011：W4–W6 全量收口及整合候选验证。** 依次闭合 [W4 HTTP/1、路由与资源池（74 项）](../../evidence/wirestack/wirestack-d011-w4-terminal/changes.tsv)、[W5 HTTP/2 连接与流（37 项）](../../evidence/wirestack/wirestack-d011-w5-terminal/changes.tsv)及 [W6 内容协议与观测（32 项）](../../evidence/wirestack/wirestack-d011-w6-terminal/changes.tsv)，全部 `candidate` 清零。[余额](../../evidence/wirestack/wirestack-d011-w6-terminal/assertion-balance.tsv)：99 原文、736 定向、219 独立替代、0 候选、30 未映射（仅余 14 项 Apple/Windows 系统解析器、3 项未启用 `RawSocket`/系统密钥句柄/NSS keylog 与 13 项基准/性能 profile 入口）。替代不计等价。

- [验证与能力矩阵](../oros/wirestack-matrix.md)：整合候选树在指定 Daily（`1.3.0-alpha.20261126001016`，Linux x86_64 GNU）通过完整 Daily（`core` 2,346/2,346 单测、203 场景、97/97 矩阵行，`events.sha256` 207 份日志）、完整协议门 `scripts/validate_wirestack_protocols.sh`（DNS、TCP、HTTP/1、HTTP/2、gzip/SSE、WebSocket、HTTP 文件服务及 AWS-LC TLS/mTLS 全绿）、完整打包门 `scripts/validate_packaging.sh`（纯库/合并/JSON/Linux/HTTP/解析器重定位与符号洁净门全绿，`events.sha256` 224 份日志）、W4 专项 AWS-LC 资格门 `tests/supplemental/wirestack-w4-http.sh`（9/9）与 `bench` 三项功能工作负载（`operation-context`、`tcp-partial`、`h1-keep-alive` 校验和一致）。非 Linux 平台、独立 NUMA 服务器正式性能对比与 24 小时长稳未签收。

**D-011：W3 TLS 与身份配置收口。** [十七项独立裁决](../../evidence/wirestack/wirestack-d011-w3-terminal/changes.tsv)新增一项定向、十六项独立替代，W3 候选清零。[余额](../../evidence/wirestack/wirestack-d011-w3-terminal/assertion-balance.tsv)：99 原文、623 定向、189 替代、102 候选、71 未映射，173 项待处理（其中 W3 为 0 候选，仅余 2 项未实现硬件密钥/明文密钥导出与 1 项基准）。替代不计等价。

- [验证与分版重放](../oros/wirestack-matrix.md)：指定 Daily `oros.tls` 117 项单测、九项 AWS-LC 原生资格测试及五项自适应互操作全部通过。独立检视两轮通过，§2.5 统一度量与基线差异 `not-run`。下一步推进 W4 HTTP/1、路由和资源池（74 项）与 W5–W6 协议候选；W7 与整树交付未签收。

**D-011：W2 传输终结、解析诊断与选项能力收口。** [二十五项独立裁决](../../evidence/wirestack/wirestack-d011-w2-terminal/changes.tsv)新增一项定向、二十四项独立替代，同时把已交付 UDP 默认对端变更纳入 `SocketFailureStage.Active`。[余额](../../evidence/wirestack/wirestack-d011-w2-terminal/assertion-balance.tsv)：99 原文、622 定向、173 替代、112 候选、78 未映射，190 项待处理（其中 W2 为 0 候选，仅余 14 项 Apple/Windows、1 项 `RawSocket`、2 项基准）。替代不计等价。

- [验证与分版重放](../oros/wirestack-matrix.md)：指定 Daily `oros.net` 168 项及六组外部资格脚本全部通过。下一步推进 W3 TLS 与身份、W4–W6 协议候选；W7 与整树交付未签收。

**D-059：Socket 生命周期和操作分离。** [现行 API](../oros/api.md#internet-socket-失败诊断d-059) 取代 D-057、D-058 的 `socketStage`。网络层记录实际失败位置；已交付 TCP 仅显式投影，不改变 `oros.io`。短读及读写竞争[两项独立替代](../../evidence/wirestack/wirestack-d059-socket-diagnostic/changes.tsv)已复核。[余额](../../evidence/wirestack/wirestack-d059-socket-diagnostic/assertion-balance.tsv)：99 原文、621 定向、149 替代、136 候选、79 未映射，215 项待处理。替代不计等价。

- [专项验证与分版重放](../oros/wirestack-matrix.md)：网络、HTTP、SSE 共 1,059 项，四组外部消费 8、13、15、2 项，原生探针 465、93 项及 28 项负编译诊断通过。下一步核对 W2 余下终结与平台资格、W3–W6 协议差异；W7 与整树交付未签收。

**D-058：UDP 控制与 DNS 传输端点。** [地址五项](../../evidence/wirestack/wirestack-d011-address/changes.tsv)和[传输三项](../../evidence/wirestack/wirestack-d058-datagram/changes.tsv)经独立复核，新增五项定向、三项独立替代。[余额](../../evidence/wirestack/wirestack-d058-datagram/assertion-balance.tsv)：99 原文、621 定向、147 替代、137 候选、80 未映射，217 项待处理。替代不计等价。

- [验证与分版重放](../oros/wirestack-matrix.md)：网络 155 项、真实传输 14 项、DNS 对端 21 项、端点消费 2 项及控制 ABI 通过。下一步 W2 传输终结与平台资格、W3–W6 其余差异；W7 与整树交付未签收。

**D-011：HTTP/2 入站目标与排空退役。** [三项独立替代](../../evidence/wirestack/wirestack-d011-h2-authority-drain/changes.tsv)按 RFC 9113 和本地所有权规则复核。[余额](../../evidence/wirestack/wirestack-d011-h2-authority-drain/assertion-balance.tsv)：99 原文、616 定向、144 替代、143 候选、82 未映射，225 项待处理。替代不计等价。

- [回归与分版重放](../oros/wirestack-matrix.md)：修复中止并加入后活动流注册残留，指定 Daily 964 项、外部消费 2 项通过。下一步核对 W5 流所有者与推送、W2–W4 和 W6 余项；W7、跨平台及整树交付未签收。

**D-011：HTTP/2 请求、重置与终结。** [八项复核](../../evidence/wirestack/wirestack-d011-h2-server-retirement/changes.tsv)新增五项定向、两项独立替代，一项保留候选。[余额](../../evidence/wirestack/wirestack-d011-h2-server-retirement/assertion-balance.tsv)：99 原文、616 定向、141 替代、146 候选、82 未映射，228 项待处理。替代不计等价。

- [验证范围](../oros/wirestack-matrix.md)：指定 Daily 定向 7+2 项、原有对照 2 项通过。下一步核对 W5 截止与显式中止、入站 authority 及 W2–W6 其余差异；W7、跨平台及整树交付未签收。

**D-057：Internet socket 创建失败按真实阶段报告。** [十一项独立裁决](../../evidence/wirestack/wirestack-d057-socket-stage/changes.tsv)新增两项定向、六项独立替代、三项保留候选。[余额](../../evidence/wirestack/wirestack-d057-socket-stage/assertion-balance.tsv)：99 原文、611 定向、139 替代、153 候选、82 未映射，235 项待处理。替代不计等价。

- [现行接口](../oros/api.md#internet-socket-失败诊断d-059)及[分版重放](../oros/wirestack-matrix.md)：指定 Daily 网络与 HTTP 定向 171 项、原生网络 465 项、五项阶段注入、24 项负编译、独立拨号、D-055 八项及共享传输十四项通过。§2.5 两域人工复核接受，复用同一原生裁决锁及失败清理，统一度量及基线差异 `not-run`。已交付 UDP 控制端点证据与资格矩阵仍有缺口。未冻结发布。

**D-056：受限流式正文与 gzip 请求总期限。** [三项裁决](../../evidence/wirestack/wirestack-d056-budget/changes.tsv)新增两项定向、一项独立替代。[余额](../../evidence/wirestack/wirestack-d056-budget/assertion-balance.tsv)：99 原文、609 定向、133 替代、157 候选、86 未映射，243 项待处理。替代不计等价。

- [公开接口](../oros/api.md#双协议流式正文限额与-gzip-总超时d-056)与[验证入口](../oros/wirestack-matrix.md)：指定 Daily 的 HTTP 787 项、gzip 50 项通过；外部三项共七个请求，禁止路径零次。纠正并发非空读取先报停止的问题，现按异域、空读、Busy、停止顺序验证。两域设计和实现独立复核接受；§2.5 保留私有单字节探测，普通前缀读器不能证明真实 EOF。统一度量和基线差异 `not-run`。下一步继续 Linux 可落地项；未冻结完整交付。

**D-011：W6 gzip 原生停止与请求计量。** [六项裁决](../../evidence/wirestack/wirestack-d011-gzip-stop/changes.tsv)新增三项定向，三项保留候选。[余额](../../evidence/wirestack/wirestack-d011-gzip-stop/assertion-balance.tsv)：99 原文、607 定向、132 替代、160 候选、86 未映射，246 项待处理。替代不计等价。

- [专项验证](../oros/wirestack-matrix.md)：指定 Daily 下 HTTP 与 HTTPS 各四次，十字节编码进度、零明文、停止类别及归还均核对；HTTP 与 gzip 包另筛选六项通过。独立复核接受，§2.5 统一度量及基线差异 `not-run`。原客户端总期限、带等待者的所有者拒绝和服务事件未关闭；W2–W7 及完整交付仍有缺口。

**D-011：W3 显式系统信任和真实双端会话。** [六项裁决](../../evidence/wirestack/wirestack-d011-tls-session/changes.tsv)：两项独立替代、四项新增候选。[余额](../../evidence/wirestack/wirestack-d011-tls-session/assertion-balance.tsv)：99 原文、604 定向、132 替代、163 候选、86 未映射，249 项待处理。替代不计等价。

- [四项 AWS-LC 用例](../oros/wirestack-matrix.md)通过。必需客户端认证拒绝匿名，可选认证与双向认证各完成一次 HTTP/1.1 交换及双向关闭。缺旧事件与连接 ID、重试坐标和 provider 释放计数。独立复核接受，§2.5 统一度量及基线差异 `not-run`。下一步 W2 选项及 W4–W6 余项；跨平台、正式性能、安装制品长稳及整树交付未完成。

**D-011：W4/W5 请求与消息所有权。** [七项复核](../../evidence/wirestack/wirestack-d011-messages/changes.tsv)新增六项独立替代，一项仍为候选。[余额](../../evidence/wirestack/wirestack-d011-messages/assertion-balance.tsv)：99 原文、604 定向、130 替代、159 候选、92 未映射，251 项待处理。替代不计等价。

- 指定 Daily 的 HTTP 包筛选 12 项通过，覆盖双协议短源、后缀、快照、响应拒绝和隧道。两域独立人工审查接受，§2.5 统一度量及基线差异 `not-run`。HTTP/2 未知长度请求累计上限未签收。下一步按余额处理网络、TLS 和内容协议；整树交付、正式性能和长稳另验。

**D-055：UDP 结果独占与实际监听绑定失败。** [七项裁决](../../evidence/wirestack/wirestack-d055-endpoints/changes.tsv)：两项定向、五项独立替代。[余额](../../evidence/wirestack/wirestack-d055-endpoints/assertion-balance.tsv)：99 原文、604 定向、124 替代、163 候选、94 未映射，257 项待处理。替代不计等价。

- [专项验证](../oros/wirestack-matrix.md)：Linux 指定 Daily 网络包 152/152、端点 8/8、四项负编译、共享传输 14/14、原生网络 465 项与监听选项 93 项通过。两域设计和实现独立复核接受；§2.5 保留原生单一清理出口，托管结果按阶段转换，移交不复制；统一度量及基线差异 `not-run`。下一步 W2 选项、地址与解析差异，W3–W7、整树制品与平台资格另验。

**D-054：静态 hosts 详细结果与显式 DNS 组合已实现并通过专项复核。** [API](../oros/api.md#静态-hosts-与显式-dns-组合d-054)、[七项裁决](../../evidence/wirestack/wirestack-d054-hosts/changes.tsv)：四项定向、一项独立替代、两项候选。[余额](../../evidence/wirestack/wirestack-d054-hosts/assertion-balance.tsv)：99 原文、602 定向、119 替代、167 候选、97 未映射，264 项待处理。替代不计等价。

- 指定 Linux Daily，网络包 150/150，独立 UDP 对端仅收到搜索名和绝对名各 A、AAAA。两域独立设计与实现复核接受，§2.5 人工审查保留临时捕获索引、共享查询扫描；统一度量及基线差异 `not-run`。历史解析观测按旧版重放。下一步 W2 地址与 socket、其余域及整树交付；不代签跨平台、性能或长稳。

**D-011：W2 / W6 解析器调度、关闭与采样。** [十条独立裁决](../../evidence/wirestack/wirestack-d011-resolver-observation/changes.tsv)：两项定向、五项独立替代、三项静态结果仍为候选。[余额](../../evidence/wirestack/wirestack-d011-resolver-observation/assertion-balance.tsv)：99 原文、598 定向、118 替代、169 候选、100 未映射，269 项待处理。替代不计等价。

- 指定 Linux Daily，[七项资格测试](../../tests/supplemental/wirestack-resolver-observation.sh)逐进程通过。真实 libc 查询、排队取消、关闭屏障与退役均有记录。§2.5 人工复核接受，统一度量与基线差异 `not-run`。下一步核对 W2 地址、静态解析诊断和 socket；跨平台、完整制品、性能与混合长稳尚未签收。

**D-011：W1 旧断言均已裁决。** [最后四条独立替代](../../evidence/wirestack/wirestack-d011-ownership/changes.tsv)按用户确认的所有权和诊断边界检查。W1 共 125 条：8 原文、76 定向、41 替代。[全表](../../evidence/wirestack/wirestack-d011-ownership/assertion-balance.tsv)：99 原文、596 定向、113 替代、169 候选、107 未映射，276 项待处理。替代不计等价。

- [资格范围](../oros/wirestack-matrix.md)：七项核心定向、真实接管失败及取消、六项禁止入口、内存与 TCP 系统调用正反对照通过。§2.5 人工复核接受，统一度量与基线差异 `not-run`。下一步 W2 端点、解析与 socket，余下各域和完整制品另验。

**D-011：自适应 TLS 复用专项。** [五项复核](../../evidence/wirestack/wirestack-d011-adaptive/changes.tsv)新增三项定向，两项为候选。[余额](../../evidence/wirestack/wirestack-d011-adaptive/assertion-balance.tsv)：99 原文、596 定向、109 替代、173 候选、107 未映射，280 项待处理。替代不计等价。

- 指定 Daily、AWS-LC 与独立 TLS 1.3 对端，[五例](../oros/wirestack-matrix.md)通过。持有同源 H1 响应时协商 H2，分别验证启用和未启用共享计量；同一条 H2 连接十流逆序回复，逐流核对 103、最终头、正文及尾部。H1 两次复用缺旧观测标识，预热后双流未证服务端处理器计数。非整树签收，后续按 W1–W7 余额和独立制品门槛处理。

**D-011：终结竞争与 HTTP/1 消息边界。** [八项独立复核](../../evidence/wirestack/wirestack-d011-joins/changes.tsv)新增三项定向、五项替代。[余额](../../evidence/wirestack/wirestack-d011-joins/assertion-balance.tsv)：99 原文、593 定向、109 替代、172 候选、111 未映射，283 项待处理。替代不计等价。

- 指定 Daily：测试设施 48/48，宿主加入及 HTTP/1 定向 1+4 项，真实 TCP 取消读写各 21 轮通过。详见[双树重放](../oros/wirestack-matrix.md)。W1 剩余四项为手动状态转换、非终态失败、错误可重试性分类及内存后端诊断；未将缺少旧接口当作迁移通过。W2–W7、制品与平台资格仍需独立验证。

**D-052 / D-053：共享 HTTP 响应快照及只读 TLS 验证证据已实现，通过专项复核。** [五项裁决](../../evidence/wirestack/wirestack-d052-053/changes.tsv)新增三项定向、两项独立替代。[余额](../../evidence/wirestack/wirestack-d052-053/assertion-balance.tsv)：99 原文、590 定向、104 替代、180 候选、111 未映射，291 项待处理。替代不计等价。

- [接口](../oros/api.md)及[义务与断言](../acceptance/TRACEABILITY.md)：H1/H2 共用 `metadata()`，信息头有界、Trailer 单列，无回调。未声明长度不限制累计正文。TLS 按需观察，恢复不报告重新验证。独立审查修正 ALPN 64 字节缓冲不足。Linux 指定 Daily：HTTP 109 项选测，补 CONNECT 后七项定向（有重叠），外部两例，纯 TLS 108、AWS-LC 11、双版本票据实网通过。两域人工审查接受，统一度量及基线差异 `not-run`。详见[分版本重放](../oros/wirestack-matrix.md)。未重签整树；下一步按余额逐键处理，完整交付、正式性能与长稳另验。

**D-011：传输、预算、TLS 和内容协议专项，迁移未完成。** [67 项复核](../../evidence/wirestack/wirestack-d011-transport/changes.tsv)新增 31 定向、12 独立替代，24 项列为候选。[余额](../../evidence/wirestack/wirestack-d011-transport/assertion-balance.tsv)：99 原文、587 定向、102 替代、183 候选、113 未映射，296 项待处理。替代不计等价。

- [实测范围](../oros/wirestack-matrix.md)：I/O 127、网络和测试设施 193、TLS 106、隔离 TCP/UDP 14、HTTP 筛选 5、AWS-LC 消费 5 项通过。gzip 独立对端核对明文 24、TLS 22 个请求。十个上下文负载校验和通过。独立复核按上游键裁决，§2.5 人工接受，统一度量及基线差异 `not-run`。未重签整树。下一步核对 W1 八项候选、W2 选项失败及解析器历史计数、W3–W6 协议缺口。非 Linux 后端、独占服务器性能、安装制品 24 小时混合长稳仍未签收。

**D-011：系统解析队列和 TLS 1.3 实网复用。** [五项复核](../../evidence/wirestack/wirestack-d011-queue-tls/changes.tsv)新增一项定向，两项未映射转候选，两项保留候选。[余额](../../evidence/wirestack/wirestack-d011-queue-tls/assertion-balance.tsv)：99 原文、556 定向、90 替代、195 候选、144 未映射，339 项待处理。替代不计等价。

- [实测边界](../oros/wirestack-matrix.md)：两项队列、一个 HTTPS 场景分别筛选通过；两条代理隧道和五次直连握手尝试由独立对端核对。两域独立复审接受，§2.5 统一度量和基线差异 `not-run`。不改变生产接口，不重签完整交付。下一步核对自适应 ALPN 的跨协议重连、复用与共享额度，以及旧网络绑定和队列峰值契约的适用性。

**D-011：系统解析退役和 HTTP/1 池分区。** [本批 8 项](../../evidence/wirestack/wirestack-d011-partition/changes.tsv)新增 3 定向、3 独立替代，2 项仍为候选。[余额](../../evidence/wirestack/wirestack-d011-partition/assertion-balance.tsv)：99 原文、555 定向、90 替代、193 候选、147 未映射，340 项待处理。替代不计等价。

- [实测与限制](../oros/wirestack-matrix.md)：指定 Daily、Linux x86_64 GNU，真实系统解析双窗口 1/1，HTTP 包 761/761，零跳过。初审发现重复关闭响应不能证明池拒绝旧租约，已直接重放同一连接的旧归还并独立复审。两域 §2.5 人工接受，统一量化与基线差异 `not-run`。无生产修改或整库重签。下一步核对真实安全配置各维度、不同代理与网络绑定的复用边界，以及系统解析队列接纳。

**D-011：W2/W4 端点与源站身份首批复核。** [8 项裁决](../../evidence/wirestack/wirestack-d011-identity/changes.tsv)新增 4 项定向、4 项仍为候选。[余额](../../evidence/wirestack/wirestack-d011-identity/assertion-balance.tsv)：99 原文、552 定向、87 独立替代、195 候选、151 未映射，346 项待处理。替代不计等价。

- [两份隔离输入](../oros/wirestack-matrix.md)在 Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016` 各通过 net 142、HTTP 756。两域独立人工审查接受；无生产变更，统一量化 `not-run`。D-048 旧输入与当前树不一致，历史回放和新单测分开记账。下一步核对系统解析器停止与原生退役、HTTP 路由与安全身份分区；未重签完整交付。

**D-051 / P4-01：修订候选通过限定范围独立验收。** 两名未参与实现的审阅者分别签收 DB1–8、OS1–4、X3 和 RX1–5、N1–5、X1–2。[25 项裁决](../../evidence/p4/p4-d051/acceptance.tsv)及设计、实现、测试、文档、限定发布五门均通过。仅限[支持表](../../SUPPORT.md#d-051归档索引与查询)所列组合。§2.5 人工接受，无例外；统一量化和受信基线差异 `not-run`。

- `914d32ead0` 的 RX5 失败：程序关闭且输入超限时，搜索与整串匹配均误报限额。修订版在同一把锁内先判关闭，再检查预算并匹配。相同[外部断言](../../tests/supplemental/d051/pcre2.cj)旧败新过。仅适配器实现和单测不同，[修订 37 项](../../evidence/p4/p4-d051/accepted.sha256)摘要 `a563da762c788aa05fe0b8ca9089fd85bb507e36fdd05f62f93e5bc74e4af468`。旧版不追授，发布时必须使用修订模块。
- [补验证据](../acceptance/TRACEABILITY.md#d-051归档索引与查询)区分 SQLite 授权、输入输出限额和扩展码，验证编译限制、独立选配和逐项漏装。PCRE2 7/7、示例清理 1/1、跨进程互操作通过。初次捕获数实验先触发堆限制，分离预算后通过；带测试框架的正则构建仅作诊断，生产判定使用普通构建。
- 修订版重新运行 `scripts/release_runner.py`：共同 560、Daily 专属 143、打包专属 387。核心 2,212/2,212，零跳过；202 场景、97 行矩阵通过。双轮各 944 项输入、160 项制品及锁文件一致。锚点 `0e8f4239e087645a9d8d294393380229c24137ebdb17b1e979e522962bf2c9c9`。[签收索引](../../evidence/p4/p4-d051/signoff.sha256)相对仓外验收目录；`repo/` 为签收材料副本，`initial/` 为早期专项，`previous/` 为原交付，根下 `inputs.sha256` 是旧版对照，修订版为 [665 项清单](../../evidence/p4/p4-d051/inputs.sha256)。以下保留初轮记录。

**Y06 / LR06：16 MiB 图片在原预算通过。** [执行与复现](../oros/json-linear-regex.md)及[义务映射](../acceptance/TRACEABILITY.md#y06-增量linearregex-与-schema)。在 LR01–05 候选上采用 Schema 有界确定化计费 v1，API 和上限不变。Daily `1.3.0-alpha.20261126001016` 与 STS 1.2.1 的 Linux x86_64 Pure 静态消费均由原先超限转为成功，Daily 隔离计数构建测得整份 `limit.json` 正则消耗 22,427,927 / 35,913,728。两侧各 28 个边界判据符合预期，含同图首、中、末非法字符；`self.json` 重写摘要一致。Daily 算法 143/143、Pure 2,741 和选配格式 337 条标准判据、1,536 条正则及 1,536 条 Schema 差分通过。未重签性能、发布或跨平台资格。

**D-051 / P4-01：第四批归档索引与查询已实现，定向验证和独立代码复审通过，未作发布签收。** [取舍](../../DECISIONS.md#d-051第四批归档索引与查询)、[接口](../oros/api.md#归档索引与查询d-051)、[义务映射](../acceptance/TRACEABILITY.md#d-051归档索引与查询)。Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016`，系统 SQLite 3.55.0、PCRE2 10.49。基线 `e62db95961` 加[37 项专项输入](../../evidence/p4/p4-d051/selected.sha256)，清单摘要 `e5b32168e11797719ffdfc8e691634c35034f7e73af22fd179926e253cb795c2`。[仓外回执摘要](../../evidence/p4/p4-d051/receipts.sha256)包含 665 项依赖输入清单、单测、消费者和原生归档，原始目录为校验根。

- `core` 下 `cjpm test src/numeric src/regex src/db` 实际发现数值 5、正则协议 2；数据库协议由真实驱动消费。三个 Linux 模块分别运行 `cjpm test`：SQLite 11、OS 3、PCRE2 6；示例清理 1，共 28/28，零跳过。按 `scripts/validate.sh` 资格装配单跑新增 `index-values` 通过，未改变 M1–M36。
- C17 `-Wall -Wextra -Werror`、`os_space_probe`、独立归档索引应用和跨进程对端通过。三个适配器分别单独链接，漏装时各自明确拒绝；纯值消费者无 SQLite、PCRE2 及三个适配器符号。复现见[示例](../../examples/README.md#建立和查询归档索引)。
- 两域独立检视关闭 SQLite 临时对象遮蔽、`\K` 重置报告起点导致误判、清理次错覆盖主失败三项。补齐提交冲突、回滚/丢弃顺序、旧锁重复关闭、堆限额和同号极值。§2.5 人工复审接受，保留会话、连接及语句的所有权边界；统一量化和基线差异 `not-run`。
- **完整 Daily 和双轮打包通过。** 首次三门通过后 `main` 更新了 TAR 与 JSON Schema，故用 `44033c986c` 加同一组 D-051 变更重新运行 `scripts/release_runner.py`，不含 B3 未提交补验。最终 `PASS delivery`：共同输入 560 项、Daily 专属 143 项、打包专属 387 项；核心测试 2,212/2,212，零跳过；202 个场景、97 行矩阵全过，独立重算一致。两轮各 944 项输入，160 项制品及锁文件逐字节相同。锚点 SHA-256 `b8a7ae8f29f8b35c0e976567aa709d4246f5a979a01e39aff6ebb848bfcee4ad`，制品清单摘要 `3c9d679f0d1939ca1fd9f52ef8aa1c6507a1650cdc31decf451eabff67bb65e6`。
- [最终交付摘要](../../evidence/p4/p4-d051/delivery.sha256)以仓外运行根为准。两轮 combined 含四包 `.cjo`，无 SQLite、PCRE2 直接依赖或三个适配器的动态符号。`extra/` 在新基线上独立重建三个适配器和归档索引应用，通过跨进程互操作，不计入标准三门。下一步为独立选配与分项验收，不外推其他 SDK、平台或 native combined。

**D-050 / P4-01：第三批三包通过限定范围独立验收。** 两名未参与实现的审阅者分域核对缓存和指标 13 项、资源池 10 项，[23 项裁决](../../evidence/p4/p4-d050/acceptance.tsv)及设计、实现、测试、文档、限定发布五门均为 `pass`。限[支持表](../../SUPPORT.md#d-050资源复用与指标)所列 Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016`、纯库静态和重定位 combined。§2.5 人工检视接受，无度量例外；统一量化和受信基线差异仍为 `not-run`。不外推其他平台、传输服务或性能资格。

- `b80ef9d23b` 加 D-050 的[17 项修订输入](../../evidence/p4/p4-d050/selected.sha256)摘要 `c667d4b914bb3fc73f408fb1aa885cc7493458d960656807805baf1026ffcbc6`，含依赖的[631 项清单](../../evidence/p4/p4-d050/inputs.sha256)摘要 `71572aa7ca64767a50e66bb4963c42b2dc56abe2bd0759138b142ff55a9cc7de`。独立归档排除非网络 B3 未提交修改。原候选因 P5 退回，中止验证，未沿用其中任何门的通过结论。
- P5 原先在取得槽位后另行加锁出队，旧队首会使后来的借用误报 `QueueFull`。[同窗口对照](../../tests/supplemental/d050/handoff.sh)证明旧版 `owned=1 idle=0 waiting=1 full=true`，修订版在一次持锁期间取槽、出队，等待位及时可用，下一人取得 17。补齐订阅撤销、排空屏障、缓存别名、最大计数和精确整数文本等断言；专项 31/31，通过静态及 combined 负编译确认计数饱和夹具不对外可用。
- 隔离候选重新运行 `scripts/release_runner.py` 返回 `PASS delivery`：共同 535 项、Daily 专属 141 项、打包专属 378 项。2,205 项核心零跳过，201 个场景、97 行矩阵全过，独立重算一致。两轮各 910 项输入、156 项制品及锁文件逐字节一致。锚点 SHA-256 `cb2bb671c15f220407dee8a84aa9065674e6435e673f3724bf3214288bc2b245`，制品清单 `39159840dfa949ca7658f007107a882ecb431701f6229781b90f5bf9d7c1fddd`。
- [补充消费](../../tests/supplemental/d050/combined.cj)与归档示例分别由 `cjc --import-path="$both" -L "$both/oros" -loros` 使用重定位的打包 A 产物编译，核对实际装载后运行，并将这两个程序切换到打包 B 的库。三种消费的断言输出和指标文本分别逐字节一致。Python 独立解析静态和重定位示例均得五族十样本。仓外[交付索引](../../evidence/p4/p4-d050/delivery.sha256)中 `repo/` 为仓库、`source/` 为退回版、`candidate/` 为修订版、`verified/` 为三门输出、`extra/` 为专项及重定位证据。原件缺失不得仅凭摘要继承资格。

**D-050 初轮检视与定向验证（独立验收前）。** [取舍](../../DECISIONS.md#d-050第三批资源复用与指标采集)、[义务映射](../acceptance/TRACEABILITY.md#d-050资源复用与指标)、[接口](../oros/api.md#资源复用和指标d-050)。Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016`。[17 项初审输入](../../evidence/p4/p4-d050/initial.sha256)以初审源码根为起点，摘要 `60f7d58cbc7d6b74a6877b48b7f23dd728bfb834020c962304255a2a4b0b7d64`；[回执索引](../../evidence/p4/p4-d050/receipts.sha256)相对初轮仓外专项目录，含 631 项输入清单、测试日志与消费者摘要。

- `core` 下 `cjpm test src/cache src/pool src/metrics src/metrics/prometheus`：4、15、5、2，共 26/26，零跳过。按 `scripts/validate.sh` 原生资格装配与覆盖层构建消费者，单跑 `resource-policies` 通过，已登记 `scripts/daily_scenarios.tsv`。不影响 M1–M36。
- 独立 `examples/archive_metrics` 源码静态构建并处理两份实际 USTAR。Python `prometheus-client` 0.22.1（仅外部解析）验证五族十个样本，四个匹配文件合计 67,586 字节、桶累计 1/2/3/4，命中和未命中各一次；4 MiB 恰到限通过，超一字节拒绝。`readelf` 与 `nm` 未发现选配原生后端、libz 或 TLS 直接依赖。
- 检视修复：等待者和排空观察者改变限额判定须使旧时钟样本失效，停止先于重采样；编码拒绝规范化后同名的桶而保留精确采集。两域复审已关闭。`review.sha256` 至 `final.sha256` 为生产修订，至 `scoped.sha256` 仅加强延迟写与中间快照断言，至 `selected.sha256` 仅补分派文件末尾换行并重跑定向场景。§2.5 人工检视接受，保留独立接纳、通知和租约职责；统一量化及基线差异 `not-run`。下一步为完整 Daily、双轮打包及分项独立验收。

**D-049 / P4-01：七项能力独立验收通过。** [34 项裁决](../../evidence/p4/p4-d049/acceptance.tsv)全部 `pass`，设计、实现、测试、文档和限定发布五门均通过。[支持边界](../../SUPPORT.md#d-049版本化打包)限下列 28 项源码及对应依赖、Linux x86_64 GNU 指定 Daily，非当前提交的整树发布声明。两名未参与实现的审阅者分别核对 G/V/U/R/H（21 项）和 Z/A（13 项），复用下列同源记录并独立检查[补证摘要](../../evidence/p4/p4-d049/receipts.sha256)。§2.5 人工审查接受，无度量例外；统一量化及基线差异仍为 `not-run`。

- 初审缺口：G4 的 NUL、Z6 的原生退役、七包 combined 实际消费。复审已关闭。[外部程序](../../tests/supplemental/d049/combined.cj)仅使用打包 A 重定位的二进制，核验实际装载、构造拒绝、单元素抽样推进、版本和标识、种子校验、USTAR 及 ZIP 六个失败前缀。原 bundle 实跑 Python 互操作通过。[原生观测](../../tests/supplemental/d049/session.gdb)在编码、解码、坏流、字典请求、输出超限五个进程中分别观察同一槽和句柄成功初始化、结束及清空，退出码依次为 0、0、3、3、3。
- 版本绑定：`e52e779d0a` 加 `selected.sha256` 的 28 项；524 项中的其余 496 项均与该基线一致。下列原工作树打包输入另含 `src/json/json_qualification/compare_java_fixtures.py` 的非网络补验修改，不属于本次提交或专项依赖。复核原锚点通过，不将原三门回执改绑到其他整树。

**D-049 合并工作树：完整 Daily 和双轮打包通过。** Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016`。`scripts/release_runner.py` 返回 `PASS delivery`：共同输入 523 项，Daily 专属 140 项，打包专属 376 项。核心 2,174/2,174，零跳过；200 个场景、97 行矩阵全过，独立重算一致。两轮各 896 项打包输入，152 项制品及锁文件逐字节一致。`release-anchor.json` SHA-256 `38514e618366b40bebeea222b979c48c3ef294a5a7b55ea0eaf41054fb27321f`，两轮 `artifacts.sha256` 摘要 `42f1a09b5259307caa9f8cd953b727a8000209f365ee78db61b981040bd4be58`。

- 两轮 combined 制品均含七个核心包的 `.cjo`，`liboros.so` 无直接 `libz` 依赖或 `ol_zlib_*` 动态符号。选配 zlib 的构建和 bundle 互操作不在这三门内，按专项结果和上述独立验收判定。

**D-049：定向验证记录（独立签收前）。** [需求与取舍](../../DECISIONS.md#d-049版本化文件包与抽样复核)、[逐项义务](../acceptance/TRACEABILITY.md#d-049版本化打包)、[接口和复现](../oros/api.md#版本化打包与抽样d-049)。Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016`、C17、系统 zlib 1.4、Python 3.14.10。[28 项专项输入](../../evidence/p4/p4-d049/selected.sha256) 以仓库根为起点，摘要 `f050f2810e3490d0c034b2d50da0542283e9a072b600bbfae344d6a61405e106`；含依赖的 524 项隔离输入清单摘要 `31552d07306b24780bb8994849c6d0516acbd57e5a345bbaaf400407233ae0cb`。[本轮本机构建摘要](../../evidence/p4/p4-d049/artifacts.sha256) 相对于独立构建目录，不作跨目录可复现承诺。

- `core` 下 `cjpm test src/glob src/semver src/uuid src/random src/hash src/archive src/compress src/http/gzip`：78/78，零跳过。G 5、V 4、U 4、R 4、H 7、A 4 和既有 HTTP gzip 50。Z 的实际转换在 `src/platforms/linux/oros_linux_zlib` 下 `cjpm test` 3/3。测试日志 SHA-256 分别为 `145815452c07e7d24794a2e06ecfa8cc1a233cddcba774c13b69b477bcbd0631`、`fd78c05d56930d04ce0f7944aaa9d91d2af83b5373f0a879cee57a5f8115e506`。
- `examples/tools` 通过原工具回归；[bundle](../../examples/bundle/src/main.cj) 与 [Python 对端](../../tests/consumer/interop/bundle_interop.py) 双向验证 gzip、zlib、裸 DEFLATE、USTAR、ZIP32 Store 和 Deflate，含坏头、损坏长度、危险名、无 codec 拒绝、版本上界及固定抽检。`readelf -d`、`nm`：纯归档测试与 tools 无 libz 或适配符号，选配程序有 `libz.so.1` 和三项 `ol_zlib_*`；漏装归档被 cjpm 拒绝。
- 初轮空路径分段、UUID 派生访问私有字段、XXH64 夹具种子／输入错配已纠正。一次隔离副本残留临时调试用例，该轮作废，清除后重新核对清单并复跑。独立静态检视关闭 USTAR 数值及保留区、ZIP 压缩选项位、稀疏抽样换位、XXH64 整条带复位四项；最终相对受审 28 项清单 `d1d1f88052752007a2e040deb692b2fa06313c47b7d30adff04d5b180a1d18bf` 只增加后两项测试断言，均已复审。
- 简化审查：Glob 不保留二维匹配表，抽样只记录被换位的下标，XXH64 尾部用值数组避免快照别名，CRC 共用表生成规则。按 §2.5 未配备通过语法夹具的统一度量工具，量化门禁 `not-run`。下一步按 P4-01 分项独立验收；本轮不覆盖完整 Daily、双轮打包、其他平台和正式性能。


**D-048：Linux Internet TCP 读半关闭已实现并通过本轮交付。** [应用入口](../oros/api.md)与[原始结果协议](../oros/provider.md)区分公开停止和实际执行。读占用返回 `Busy(0)`，两向结束仍需显式关闭。[62 条变动](../../evidence/wirestack/wirestack-d048-read/changes.tsv)新增六项独立替代、56 项保留原判。[余额](../../evidence/wirestack/wirestack-d048-read/assertion-balance.tsv)：99 原文、548 定向、87 替代、197 候选、153 未映射。替代不计等价，350 项仍待处理。

- [验证范围与失败记录](../../evidence/wirestack/wirestack-d048-read/scope.md)：Daily 2,146 核心、200 场景、97 行矩阵通过，十轮真实 TCP 及独立 UDP 命名空间通过。修复独立 HTTP/2 对端等待 PING ACK 时漏接下一请求，保留错误帧、流号、路径及信用断言。修订后完整协议和[双轮 146 制品及重定位消费](../../evidence/wirestack/wirestack-d048-read/delivery.sha256)通过。下一步核对 W2 的地址值与系统解析器、W4 的旧入口和池语义；非 Linux、正式性能与混合长稳未签收。

**D-011：TCP 实网、TLS 握手与连接池补证，先于 D-048。** [90 条变动](../../evidence/wirestack/wirestack-d011-wire/changes.tsv)新增 10 定向、10 独立替代，其余 70 原判重绑。[余额](../../evidence/wirestack/wirestack-d011-wire/assertion-balance.tsv)：99 原文、548 定向、81 替代、202 候选、154 未映射；356 项待处理，替代不计等价。

- [合并 TC-09g/h 后的验证](../../evidence/wirestack/wirestack-d011-wire/scope.md)：首轮 `process-observers` 在 `reapFaultBeforeExit` 关闭 stdin 时 `Cancelled(0)`，保留失败，不推断根因。相同输入串行 Daily 2,143 核心、199 场景、97 行矩阵通过。独立协议、[双轮 146 制品与重定位消费](../../evidence/wirestack/wirestack-d011-wire/delivery.sha256)通过。HTTP/2 保留一体开流和显式监听预留，旧三项仍为候选。后续按 D-048 单独验证 TCP 读半关闭。

**D-044 / TC-09g、TC-09h：完整 Daily 与双轮打包通过。** 指定 Linux x86_64 GNU Daily `1.3.0-alpha.20261126001016`；`scripts/release_runner.py` 对冻结工作树返回 `PASS delivery`。494 项共同输入、137 项 Daily 专属、374 项打包专属；结束时与工作树三组清单一致。2,143 项核心测试无跳过，199 个场景、97 行矩阵全部通过，独立重算一致。`FS-PUBLISH` 两种模式各 14 次重试、2 次保留替换物、7 条错误链，另有 6 次回调撤销、4 次附错。

- 两轮各 865 项打包输入、146 项制品和锁文件逐字节相同。两轮正常文件消费者均链接 `ol_file_stage_begin_v2`，未发现旧入口和新增资格探针；`atomic-file`、`supervised-tool` 均通过。`release-anchor.json` SHA-256 `b745e986afc6f20c8b004035c48547d68adc115b0167e17bda8193088dc0efd9`，`artifacts.sha256` 摘要 `5fb065a210d50e0e435c8b98b6a0b5479de7a4463bf92495ee0530b6f61adee9`。下列定向复核的完整三门待办已完成；后续交付复核以该锚点为准，不外推其他平台或独立协议门。

**D-044 / TC-09h：Linux 复查回调双错已定向验证。** [回调与撤销](../oros/fs.md#单文件事务候选)保留原异常身份与旧原因链。Daily 资格消费者 `fs-publish` 三轮各记录 `callback aborts=6 attached=4`，覆盖两种模式、实际替换触发 `ESTALE`、普通异常与 I/O 异常附错、原 `Error` 保留及同根重试。TC-09g 和另七个文件相关场景通过。`FS-PUBLISH` 单行重放通过；缺失、重复、换序、错计数及 TC-09g 旧日志均被拒绝。

- 正常静态文件示例和移除暂存名的独立调用在指定 Daily 与 STS 1.2.0 上通过。旧版调用无法取得 `ENOENT` 次错，新版可取且旧原因不丢。五项改动清单 SHA-256 `a841c143503bd918444956835bf215854f23512a23385091970bc4618aa848f4`，首轮 `fs-publish.log` 摘要 `9eeb908cffc890a3dec7816fea475387baacf4dee79e7bd7699d957dd878bd86`。下一步随 TC-09g 验证新冻结候选的完整交付，不扩大 SDK 支持。

**D-044 / TC-09g：Linux 暂存获取失败的定向复核通过，未重签整库。** [设计与限制](../oros/fs.md#单文件事务候选)及[前后对照](../oros/non-network-completeness.md#c1linux-发布失败后的暂存清理)。独立设计和实现复核覆盖原 fd 身份恢复、四项次错顺序、资格注入和替换物保留。非网络矩阵的原始快照与既有 Daily 回执不改写。

- 指定 Daily 下使用 `scripts/validate.sh` 的资格归档、覆盖层和消费者，`fs-publish` 三轮各两种模式 × 14 个失败窗口，84 次原目标保持、零进度、复查未执行、同根重试成功。其余 `fs-open/share/progress/close`、`p1-eintr`、`p1-close-eio`、`smoke` 通过。单行重放 `FS-PUBLISH` 通过；缺失、重复、错计数、倒序和旧日志共八个反例均拒绝。
- `examples/linux_file` 在 Daily 和 STS 1.2.0 上分别以正常静态归档通过，含 `PASS atomic-file`，未链接资格探针。八项实现与回归输入清单 SHA-256 `0fa6789da089b7d2e4167e360bce5042400ed323dd3084ae789d3c33916345d9`，定向校验清单 `736f4fc458af823ded2b232face031411672349f60fe2a91d27ebddae937960b`。下一步在新冻结候选重跑完整 Daily 和双打包，检查 `ol_file_stage_begin_v2` 同版链接；不把 STS 定向结果列为支持。

**Y06-PATH，单点括号语法。** 源码核对确认 `$.[0]` 误入括号选择分支；限定带点的括号选择必须使用 `..`。`JsonPathTest.rejectsSingleDotBeforeBracketSelection` 覆盖根路径和过滤子查询拒绝及原始字节偏移，并保留合法的直接与后代选择。在 Linux x86_64 GNU、Daily `1.3.0-alpha.20261126001016` 下，基线 `3c00501` 加入该用例后因未抛出 `JsonException` 失败；`cf0ec9f` 定向用例通过，`src/json/json_algorithms` 全部 132 项通过，零跳过。验证范围限于该模块。

**D-011：W1–W6 Linux 可观察行为补证，未完成全量迁移。** [58 条变动](../../evidence/wirestack/wirestack-d011-observable/changes.tsv)新增 3 定向、12 独立替代、43 原判重绑。[七包余额](../../evidence/wirestack/wirestack-d011-observable/assertion-balance.tsv)：99 原文、538 定向、71 替代、217 候选、159 未映射。替代不计等价通过，仍有 376 项待处理。

- [本轮验证](../../evidence/wirestack/wirestack-d011-observable/scope.md)：六包 1,068 项；Daily 2,134 核心、198 场景、97 行矩阵通过。独立协议全输入匹配；[双轮 146 项制品、重定位和 TLS 消费](../../evidence/wirestack/wirestack-d011-observable/delivery.sha256)通过。仅本轮包含后续并行 UTF-8 调整。下一步评审 `Http2Connection.tryOpenPooledRequest` 的一体开流与 `Http2StreamTerminationRegistry` 的显式预留；不以普通并发替代两个已认领流的先后顺序，不把显式预留计作默认容量。跨平台、同机性能和混合长稳另验收。

**D-047：选配 HTTP 分层计量与同池回收通过 Linux 交付验证，Wirestack 全量迁移仍未签收。** [本轮明细](../../evidence/wirestack/wirestack-d047-resources/changes.tsv)重绑 89 项，新增一项分层限额定向证据。[余额](../../evidence/wirestack/wirestack-d047-resources/assertion-balance.tsv)：99 原文、535 定向、59 独立替代、227 候选、164 未映射；391 项仍待处理。替代不计等价通过。

- [验证范围](../../evidence/wirestack/wirestack-d047-resources/scope.md)：定向 963 项、复跑 220 项，最终 Daily 2,132 核心、198 场景、97 行矩阵通过。[独立协议](../../evidence/wirestack/wirestack-d047-resources/protocol-results.sha256)、[双轮 146 制品、重定位与 TLS 消费](../../evidence/wirestack/wirestack-d047-resources/delivery.sha256)通过。首次通知注销期间取消会立即归还回收批次等待票；HTTP/1 换槽保留原排队顺位。下一步按固定上游键处理 W1 生命周期及 W2–W6 差异，不以重复释放代替多所有者租约。其他平台、正式性能和长稳仍另验收。

**D-046：选配 HTTP 接纳组通过 Linux 合并树交付，Wirestack 全量迁移未签收。** [接纳组](../oros/api.md#同时停止多个-http-客户端接纳d-046)统一等待上限和封存时点，不合并物理、逻辑及缓冲账本。[90 条变动](../../evidence/wirestack/wirestack-d046-admission/changes.tsv)新增两项替代，88 项重绑。[余额](../../evidence/wirestack/wirestack-d046-admission/assertion-balance.tsv)：99 原文、534 定向、59 独立替代、228 候选、164 未映射，392 项待处理。

- [验证范围](../../evidence/wirestack/wirestack-d046-admission/scope.md)：定向 941 项、接纳复跑 210 项、Daily 2,110 核心、198 场景、97 行矩阵全过。独立协议、[双轮 146 制品与选配 TLS 安装](../../evidence/wirestack/wirestack-d046-admission/delivery.sha256)通过。下一步按固定上游键核对 W1 生命周期、W2 网络与 W3–W6 未覆盖项。D-046 不替代分层计量、共享所有权、非 Linux、性能和长稳验收。

**D-011：双工清理、Linux 网络和 HTTP/2 小窗修复通过合并树交付，非全量迁移签收。** [101 条变动](../../evidence/wirestack/wirestack-d011-flow/changes.tsv)中新增 8 原文、10 定向、25 独立替代，58 项重绑。[余额](../../evidence/wirestack/wirestack-d011-flow/assertion-balance.tsv)：99 原文、534 定向、57 独立替代、230 候选、164 未映射。替代不计等价。下一步按上游文件和方法核对 394 项；跨平台、正式性能及长稳另验。

- [验收范围](../../evidence/wirestack/wirestack-d011-flow/scope.md)：HTTP/2 以已确认的本地设置调整接收窗口，流超窗复位不连累兄弟流，连接超窗发送 GOAWAY。按 D-041 保留多路接纳，真实双提交后再拨号。测试双工只在包内登记延迟清理。旧隔离树缺两场景及定向 multipart 超时保留记录。
- [合并交付](../../evidence/wirestack/wirestack-d011-flow/delivery.sha256)：Daily 2,089 核心、198 场景、97 行矩阵全过，独立协议、双轮 146 制品、重定位及选配 TLS 消费通过。文件服务保留 D-041 原判并校验合并后新原生实现和两轮对端事件。

**D-043 至 D-045：冻结候选通过 Linux 交付门，非当前工作树整体签收。** [TC-01 至 TC-12](../acceptance/TRACEABILITY.md#终端消费扩展d-043-至-d-045) 的设计和实现已分域检视。Linux x86_64 GNU 上 Daily `1.3.0-alpha.20261126001016` 与 STS `1.2.0` 均通过 `examples/linux_file` 和 `examples/process`；STS 只用于本地下游验证，不扩大 SUPPORT。

- 首轮 `scripts/release_runner.py` 冻结清单（分组按路径排序的 JSON SHA-256 前缀：common `0157174c7c68`，daily `8e7907636cb0`，packaging `ffc366c4a433`）核心 2,078/2,078，消费与门槛 196/197，矩阵 96/97。`net-stream-parity` 首轮和原程序隔离复跑均退出 124，最后进入第一次带停止的 accept；未进入打包。新增 `FS-PUBLISH`、`PROC-TOOL` 通过。后续补测延迟通知的取消、改名后返回前取消及计时器注销异常，定向均通过，旧回执不替代新候选。
- 网络夹具修正为等待两个并发 accept 提交后再连接。下一轮 Daily 通过；独立检视发现暂存刷新与关闭同时失败时丢失次错，停止该轮打包。仅变更 `src/platforms/linux/src/file_publish.cj` 和 `tests/consumer/src/file_publish.cj` 后，实测原始 ENOSPC、次错 EIO 与原文件保留。
- 最终 `scripts/release_runner.py` 锚点 SHA-256 `401a20a027a0cf78ce994158ce5a964b722c0c42f19e0493c8eeb5c7869b8a4a`，Daily 回执 `5bbf0359a8f72dc6bfde1986f7cf32067ccee424c205382fb6bdb7a0ae1aa201`。2,078 项核心测试、197 个场景、97 行矩阵通过；两轮 146 项制品及锁文件一致，`artifacts.sha256` 摘要 `a58863d1c62c9022bab2c846d0cb4687c47d44568c7969311c60b3667f9fd762`。独立副本删、重复、倒置新增事件的九个反例均拒绝。
- 独立协议门通过（`inputs.sha256` 摘要 `56481d1f447a34de63cf730b80648592e776ff372ea8d1ca6ad321946472d9a1`）；共享输入仅差独立文件发布的双错处理，HTTP 上传不调用该入口。下游 207 项输入的路径到 SHA-256 排序 JSON 摘要为 `0bfd1190f8afce27153dde7a4e9bce8f8af725b964e9ce5bfaca548fc80d12aa`。默认和选配 Studio 分别通过 23、30 项，真实 PTY 保存重开、冲突、退出恢复、默认链接隔离及三份 API 契约核对通过。独立下游与快速入门通过。仅本地使用，不发布下游或私有源码。
- 复审修正见追踪矩阵。`cloc 2.10` 相对 `2d72159e7c58` 的文件代码行：`ol_native.c` 2422 → 2363，`ol_process.c` 1893 → 1870；按目录租约、发布、信号控制和回收职责拆分内部头文件。历史超限未扩张；未校准的仓颉度量、认知复杂度与圈复杂度记 `not-run`，不声明自动通过。后续并行 HTTP/2、SSE、测试与 TLS 输入变化须按新清单验收；本轮不覆盖这些差异。

**D-011：Linux 现有契约补证，非全量签收。** [17 项差异](../../evidence/wirestack/wirestack-d011-linux-parity/changes.tsv)中 7 项定向、10 项独立替代。[余额](../../evidence/wirestack/wirestack-d011-linux-parity/assertion-balance.tsv)：91 原文、524 定向、32 替代、265 候选、172 未映射。新增两份 HTTP 测试，未改生产源码。定向 696 项通过；首轮 Daily 的 SSE 逐切分用例超时，原程序单跑三次通过，同源原限重跑 2,039 项、195 场景、95 行矩阵通过，原因未定。[证据范围](../../evidence/wirestack/wirestack-d011-linux-parity/scope.md)。下一步按上游键核对剩余 437 项；W7、非 Linux、性能和长稳另验。

**D-041：选配解析器快照与服务端处理器事件已通过 Linux 验证，Wirestack 全量迁移仍未签收。** [复核边界](../../evidence/wirestack/wirestack-d041-daily/scope.md)及[逐项映射](../../evidence/wirestack/wirestack-d041-daily/changes.tsv)。新增系统解析完成、DNS 排队与缓存、关闭排空三条定向证据。[余额](../../evidence/wirestack/wirestack-d041-daily/assertion-balance.tsv)：91 原文、517 定向、22 独立替代、278 候选、176 未映射。替代不算等价；454 条仍未关闭。

- 真实 DNS 对端及 HTTP/1.1、HTTP/2 处理器事件验证通过。轮换对端在首次满额拒绝后只读观察凭据回收，再一次发布第 65 代。并行基础库输入变化后重新冻结，定向 889 项，复跑 130 项，原生探针 269 项；最终 Daily 2,034 个核心用例、195 场景、95 行矩阵通过，副本重放一致。
- [交付清单](../../evidence/wirestack/wirestack-d041-daily/delivery.sha256)：两轮 816 项输入及 146 项制品与锁文件一致，490 个普通归档成员与解包字节匹配，重定位和选配 AWS-LC 独立消费通过。后续按上游键核对清理、网络与 TLS 生命周期、分层额度、客户端超时和观测差异；非 Linux、正式性能与 24 小时混合长稳仍单独验收。不扩大 SUPPORT。

**D-042（P1-01／P2-01，限定范围独立验收通过）。** [反向字节搜索和非空环境设置](../oros/api.md#反向搜索与环境设置)由 `examples/bytes` 的 `byteStorageChecks` 和 `examples/tools` 的 `qualify-environment` 验证。缺省、删除后直接查询由本轮补验，不回填旧打包记录。见[非网络增量复核](../oros/non-network-completeness.md#非网络增量复核)。

**D-039／D-040：有界测试传输及选配的 HTTP 内容缓冲额度已通过 Linux 验证，Wirestack 全量迁移仍未签收。** [主表](../oros/wirestack-assertions.tsv) 1,084 条中，91 原文、514 定向、22 条按不同契约独立验证、280 候选、177 未映射。与 D-037／038 相比新增 30 条定向、22 条替代；[七包余额](../../evidence/wirestack/wirestack-d040-daily/assertion-balance.tsv)仍有 457 条未关闭。替代不计等价。

- [D-039](../../evidence/wirestack/wirestack-d039-daily/scope.md)：测试双工复用真实管道，补齐监听队列、故障注入和 FIFO 放行。独立复审修正半关闭占槽与升级后加入的 close 结果；补测 Linux TCP、DNS 跨族缓存失效、TLS 双方释放、H2 跨连接接收与错误后连接窗口回收、gzip 首错。D-039 的 2,019 项 Daily、320 次复跑与两轮制品保留原绑定。
- [D-040](../../evidence/wirestack/wirestack-d040-daily/scope.md)：HTTP/1 和 HTTP/2 的 gzip、SSE 显式共用 `HttpBufferBudget`，不改变默认行为或合并物理池与逻辑请求账本。复审修正截止样本过期后误接纳及编码拒绝时退额晚于 abort。独立对端确认 gzip 占满时 SSE 不发送。三包 843 项、44 项各复跑 10 次；最终 Daily 2,031 项、195 场景、95 行矩阵通过，副本重放一致；独立协议、双轮 810 输入／146 制品、485 成员重定位与选配 TLS 安装消费通过。[新旧证据核验](../../evidence/wirestack/wirestack-d040-daily/negative-controls.tsv)的 39 个反例均拒绝。
- [D-039 交付清单](../../evidence/wirestack/wirestack-d039-daily/delivery.sha256)与 [D-040 交付清单](../../evidence/wirestack/wirestack-d040-daily/delivery.sha256)各自固定，与断言复核摘要分开。补测两份交付清单及其 28 个成员变异，连同原 39 项共拒绝 69 项。`scripts/verify_wirestack_intake.py` 按 cloc 2.10 为 772 行；保留统一的上游键与回执分派入口，已拆分逐行核验、证据读取，并复用新旧网络事件和摘要校验逻辑。
- 下一步按上游文件和方法核对未关闭项。W1／W2 尚有完成清理、网络错误坐标与解析器差异；W3 缺部分身份与生命周期证据；W4–W6 仍有代理与源站分层额度、独立客户端总超时、服务端与解析器观察等。非 Linux、正式性能和 24 小时安装长稳单独验收。不扩大 SUPPORT。语言感知复杂度门禁 `not-run`。

**D-037／D-038：Linux 请求接纳、逻辑观测、文件重放与可选 500 已验证，Wirestack 全量迁移未签收。** [34 条变动](../../evidence/wirestack/wirestack-d037-core/changes.tsv)中 24 条新增定向证据、10 条仅为候选。[主表](../oros/wirestack-assertions.tsv)共 1,084 条，91 原文、484 定向、304 候选、205 未映射；[七包余额](../../evidence/wirestack/wirestack-d037-core/assertion-balance.tsv)仍有 509 条未关闭。旧版统一缓冲池、服务端钩子等不能由逻辑请求额度替代。

- [核心](../../evidence/wirestack/wirestack-d037-core/scope.txt)：HTTP/1、严格 H2 和自适应客户端按发起源站接纳；修复时钟及嵌套观察重入、无效路由优先级和 H2 流关联。按 D-038 显式选择应用异常响应；文件经借用根独立重开，长度变化拒绝，重开失败后可再尝试。增量复审覆盖首次时钟采样、文件异域检查和恢复；前读者关闭失败分支仅静态核对。七包 1,220 项、22 项各复跑 20 次通过。cloc 近似口径下 `connection.cj`、`http2_client.cj`、`http1_client_pool.cj` 和 `http2_exchange.cj` 均缩小，语言感知复杂度自动判定仍为 `not-run`。
- [最终 Daily](../../evidence/wirestack/wirestack-d037-daily/scope.txt)：1,982 项、194 场景、95 行全过，副本矩阵一致。早期 `net-final-hint` 两种次序均有读入口未到达的超时；补真实读取入口屏障后，最终消费二进制复跑 20 次通过。进程依赖扫描复用冻结开关；托管管道及组合 JSON 消费出现并行扫描管道写满，改为限时串行，保留失败摘要。未改生产派发器或放宽判据。
- [协议及安装](../../evidence/wirestack/wirestack-d037-peers/scope.txt)：真实直连和 CONNECT 两种顺序、跨 ALPN 切换、文件重放、500 关闭及 AWS-LC 验证通过；18 项证据反例均拒绝。受信入口双轮 800 输入、146 制品及锁文件一致，481 成员导出可重定位。独立选配 TLS 安装 45 行输出一致，缺库拒绝。未扩大 SUPPORT。
- 下一步按上游路径和方法继续核对 W1/W2 原生解析和传输、W4/W5 连接资源与流生命周期、W6 观测和内容差异；非 Linux 平台、性能对照与 24 小时混合长稳仍独立验收。

**D-011／D-036：Linux 协议与安装复核通过，全量迁移仍未签收。** [593 项逐条处理](../../evidence/wirestack/wirestack-d036-reconcile/dispositions.tsv)按旧文件和方法关联[主表](../oros/wirestack-assertions.tsv)，[七包余额](../../evidence/wirestack/wirestack-d036-reconcile/assertion-balance.tsv)为 91 原文、460 定向、304 候选、229 未映射。新增 60 条运行证据，不将 111 条替代行为算作等价。54 条来自同源定向回归，6 条来自 AWS-LC 客户端首条记录、SPKI 及独立对端。未关闭项另有 304 条部分对照、77 条缺少落点或证据、14 条非 Linux 和 27 条性能或长稳义务。分类与主表状态是两个维度。

- [定向及 Daily](../../evidence/wirestack/wirestack-d036-reconcile/run.txt)：修复池中连接达到寿命后最后租约归还不回收、WebSocket 等待者无法被取消唤醒及活动 I/O 停止归类。过期回收被停止不重新无限等待，关闭竞争保留底层原因。普通 H1 零长度只认领不探读，TLS 区分单向告警与双向完成，gzip 源只释放一次。独立检视提出的上述边界及直接断言已复核。1,310 项定向通过，11 项各复跑 20 次通过；指定 Daily 1,933 项、194 场景、95 行全过，副本矩阵逐字节一致，另验真实 IPv4/IPv6 组播。
- [独立协议和安装](../../evidence/wirestack/wirestack-d036-peers/run.txt)：外部密钥构建复用进程扫描配置；轮换对端收到正常 TLS EOF 后先回告再等连接归零。597 项协议输入，7 项真实 TLS 池测试和 16 次单槽轮换通过，28 项证据反例均被拒。两轮 781 项打包输入、146 项制品与锁文件一致，导出归档 472 个成员。重定位和另配 TLS 的 43 条输出通过，移除 AWS-LC 后构建拒绝。标准归档不自带该选配组合。
- [早期失败](../../evidence/wirestack/wirestack-d036-reconcile/prior-attempts.sha256)单列。中间轮 M25 无关关闭 ack 早于原记录扣留，矩阵拒绝；另一轮并行依赖扫描的两个 stdout 管道各占满 8 KiB。最终轮未放宽判据，不能推断这两种验证环境风险已消失。旧超限文件按 cloc 的 C 近似口径 `http2_client.cj` 2052→2013、`websocket.cj` 1307→1306；池策略与快照归入 `http2_pool_policy.cj`。无正式语言感知度量，复杂度自动判定 `not-run`。
- 下一步先核对 D-025 第 601 项的双向直连／代理实网证据；603 的非 DATA 所有者额度和 HTTP 逻辑请求观测需要另行确定接入契约。非 Linux 系统解析、正式性能对照和 24 小时混合长稳单独验收，不扩大 SUPPORT。

**D-011／D-036：Linux 整合与交付验证通过，全量迁移未签收。** [断言余额](../../evidence/wirestack/wirestack-d036-daily/assertion-balance.tsv)对应固定树 `d496a242` 的 1,084 条旧断言：91 条原文运行、400 条定向运行、88 条候选、505 条未映射。`scripts/verify_wirestack_intake.py` 已核对 397 个源输入及 329 个历史门禁路径（4 项原树缺席）。本轮增加 42 条有证据的映射；候选不是等价证明，未映射也不一定缺实现。

- [Daily 和并发回归](../../evidence/wirestack/wirestack-d036-daily/run.txt)：核心 1,894 项、194 场景、95 行矩阵通过，副本重放一致；[八包定向](../../evidence/wirestack/wirestack-d036-daily/focused-results.tsv) 1,250 项通过，GOAWAY 与 SSE 原始用例各 100/100，[逐次日志摘要](../../evidence/wirestack/wirestack-d036-daily/stress.sha256)。另用同一个 Daily ELF 验证 IPv4／IPv6 组播和广播。历史失败保留在以下条目。
- [协议互操作](../../evidence/wirestack/wirestack-d036-protocol/run.txt)：594 个冻结输入，与 Daily 重合的 421 项完全一致。修复 DNS 零作用域的端点匹配、TLS 对端告警后的应用写入与截断证据、H2 字段数超限误杀连接、上传正文错误扣除文件限额。保留压缩错误及保留态 Push 的连接级拒绝。非作者检视的 DNS 错源与 Push 错误优先级反例均已复审；上传提交的源码和真正的框架通过行都纳入验证。
- [交付回执](../../evidence/wirestack/wirestack-d036-delivery/run.txt)：`scripts/release_runner.py` 两轮打包 779 个输入、146 项制品／锁逐字节一致；[导出归档](../../evidence/wirestack/wirestack-d036-delivery/export.sha256)重定位通过。选配 TLS 用标准归档的 Linux native、独立 AWS-LC 和协议构建的三个托管静态包另行消费，未将其算作标准归档自带能力。
- [独立服务器工作负载](../../evidence/wirestack/wirestack-d036-workloads/run.txt)：H1 16／64 MiB 流、单连接 H2 1／10／100 流正反序、100 个 H1 对照、TCP 短传输及 H1 2,000 次复用均通过功能判据。没有固定 stdx 对比、逐负载资源趋势或 24 小时安装制品混合稳定性结论。
- 下一步按[逐条映射](../oros/wirestack-assertions.tsv)处理剩余 593 项，优先验证跨来源接纳、公平等待、HTTP 调用链观测与凭据归还。原 `std.net` 传输语义、TLS 单向告警与双向关闭、gzip 清理次数等差异须按 D-011 单独裁决，不能改写既有契约换取等价。非 Linux 解析器、完整选配安装与 W7 独立验收仍未关闭，不扩大 `SUPPORT.md`。

**D-036 并发修复（待独立验收）。** 饱和队列用例超时发生在握手等待 ACK 时，尚未发起 GOAWAY：首请求因 ACK 占用唯一普通槽而报 `Http2WriteQueueFullException`。ACK 改为优先使用既有九字节专用槽，`queuedSettingsAckLeavesTheOnlyOrdinarySlotForTheFirstBatch` 在写任务启动前固定该窗口。SSE 关闭时即使不再发送 RST，短事件仍会留下待返还的连接信用；`closeAfterClientAbortSettlesPendingConnectionCredit` 固定中止先行，旧实现向已停止的调度器提交 WINDOW_UPDATE 失败。视图退役现在在写入接纳锁内区分停收与真实入队错误。下列 Daily 和双版本复核均为修复前证据，不作为修复后签收。

**D-036：Wirestack 基础能力整合，定向验证，未签收。** [接口与消费边界](../oros/api.md#协议字段和可选能力)。源码清单摘要 `8e9f828b99fae71fad73a704d3dc0cdb97efeb708440f4b30731808d22c47816`。指定 Daily 下网络、TLS、HTTP 及子包同一批二进制串行通过 1,092 项；并行轮 `saturatedWriterStillQueuesTheBoundedGenerationGoAway` 超时一次，单测复跑 10 次通过，原因未定。中间轮 SSE 末帧失败后的关闭竞争在整合前也复现。H2 隔离协议、写调度器和 RFC 7541 表复核通过。服务器九组微基准原始表摘要 `e3ecdbad9b1243a92265b9dcb9cd842ab2e7dae782f2299f56c9fd1a5047d9b9`；帧头保留定长写入特化。下一步复核并发窗口，按 D-011 重做同源交付验证；不改变旧断言签收状态。

**D-036 完整 Daily 与并发复核（未签收）。** 指定 Daily 核心 1,848 项、194 个场景和 95 项矩阵全部通过；531 个输入、6 项资格覆盖和 198 份日志复核通过，独立副本重放矩阵逐字节相同。`sources.sha256` 摘要 `59ca150ed96ee93e093ba2709231430b224a616835355308c9b6e1d236e7b8c6`，`daily-pass.sha256` 摘要 `bc7c875791cb058b4e82634290d94e8aa5c5aa9e76f394b831db55113133404f`。另用相同夹具、每例 15 秒、整合前后交替各 50 轮：GOAWAY 整合前超时一次、当前全过；SSE 整合前全过、当前一次在关闭时向不再接收帧的写调度器提交 RST。结合上一轮，两版都出现过这两种失败；不能据此判定发生率变化。`concurrency.tsv` 摘要 `9dd1011171c4a3fa33fba8268a2a929911d27df3c3556d57edd46073ca4052d6`。下一步定位 GOAWAY 等待点，复核 `Http2Connection.releaseView` 与写调度器终结的仲裁。

**当前实施目标：[Wirestack 全能力并入](../oros/wirestack-matrix.md)，D-011。** 固定来源为 `d496a242`；纯库、Linux 网络及可选 TLS 制品分别验收。全表不继承首版的资格。首版交接与试用照常，其结论仍限原源码和平台。

**迁移恢复点：** [D-011 分项矩阵](../oros/wirestack-matrix.md)与[1,084 项旧断言映射](../oros/wirestack-assertions.tsv)。[Daily AS](../../evidence/wirestack/wirestack-d011-daily-as/unit-results.txt) 在冻结 AO 加 Wirestack 改动、不含在途 JSON 的输入上通过 1,203 项核心用例、[184 个场景](../../evidence/wirestack/wirestack-d011-daily-as/scenarios.tsv)和[95 项既有矩阵](../../evidence/wirestack/wirestack-d011-daily-as/matrix.tsv)；未覆盖后续 SSE。历史 AL 的 M25、[AR 的 SR-COPY](../../evidence/wirestack/wirestack-d011-daily-ar/sr-copy-events.txt)、[AV 的 M25／NET-UDP](../../evidence/wirestack/wirestack-d011-sse-one-shot/earlier-daily-av-failures.tsv)及 [AW 的 process-wait-fence](../../evidence/wirestack/wirestack-d011-sse-one-shot/earlier-daily-aw-failures.tsv)仍各自保留。

**SSE 切片：** `SseSession.oneShot` 复用已有 HTTP/1.1 客户端与会话读取所有权；[40 项 SSE](../../evidence/wirestack/wirestack-d011-sse-one-shot/unit-results.txt)、[222 项 HTTP](../../evidence/wirestack/wirestack-d011-sse-one-shot/http-unit-results.txt)和[独立对端的 16 个场景／31 次请求](../../evidence/wirestack/wirestack-d011-sse-one-shot/sse.txt)已通过。取消对照能区分 HTTP 返回响应后由会话 abort 与误走正常关闭；`204` 的底层关闭失败先尝试 abort 再发布原异常。下一跨切片前置是识别可重试传输失败且保持原错误，再接显式 GET 重连；服务端 SSE、连接池、外部 TLS 密钥、H2 push／extended CONNECT 及发行性能尚未整包验收。

**SSE 同源验收：** [Daily AY](../../evidence/wirestack/wirestack-d011-daily-ay/unit-results.txt) 通过 1,211 项核心用例、[184 个场景](../../evidence/wirestack/wirestack-d011-daily-ay/scenarios.tsv)、[95 项既有矩阵](../../evidence/wirestack/wirestack-d011-daily-ay/matrix.tsv)。与独立协议门的 [277 份共同输入](../../evidence/wirestack/wirestack-d011-sse-one-shot/production-overlap.txt)均一致。扩大媒体类型夹具后仍用同一协议门二进制重放；实际工作区的在途 JSON 不属于这轮源树。

**W1 拨号错误切片：** `NetworkIOException` 区分六类已裁定 Linux TCP 失败与胜出的取消、到期、关闭；保留 I/O 类别、进度、native status 和候选异常。[77 项网络测试](../../evidence/wirestack/wirestack-d011-tcp-errors/unit-results.txt)、[原生 449 项断言](../../evidence/wirestack/wirestack-d011-tcp-errors/native-result.txt)及[真实对端拒绝后成功](../../evidence/wirestack/wirestack-d011-tcp-errors/dial-error.txt)通过。下一前置是 TCP 数据通路失败的来源归类与精确前缀，以及 HTTP 正文结束与中断的分流；当前不据此启用重连。

**W1 同源验收：** [Daily BC](../../evidence/wirestack/wirestack-d011-daily-bc/unit-results.txt) 通过 1,215 项核心用例、[184 个场景](../../evidence/wirestack/wirestack-d011-daily-bc/scenarios.tsv)及 [95 项既有矩阵](../../evidence/wirestack/wirestack-d011-daily-bc/matrix.tsv)；与独立协议门的 [279 份共同输入](../../evidence/wirestack/wirestack-d011-tcp-errors/production-overlap.txt)逐项一致。同轮协议门重新通过 SSE、TCP 监听／竞速及既有 TLS/HTTP 对端场景。此轮仍只覆盖冻结源树。

**W1 数据错误／W6 HTTP 截断前置：** [Daily BH](../../evidence/wirestack/wirestack-d011-daily-bh/unit-results.txt) 通过 1,219 项核心用例、[184 个场景](../../evidence/wirestack/wirestack-d011-daily-bh/scenarios.tsv)和[95 项矩阵](../../evidence/wirestack/wirestack-d011-daily-bh/matrix.tsv)；与[独立对端](../../evidence/wirestack/wirestack-d011-daily-bh/peer-results.txt)的 [279 份共同输入](../../evidence/wirestack/wirestack-d011-daily-bh/production-overlap.txt)完全一致。区分 TCP FIN／RST／EPIPE、TLS 无关闭告警和 HTTP 消息截断，精确前缀按层保留。该历史轮尚未启用 GET 重投。

**W6 显式 GET／W1 消费屏障同源资格。** [Daily BY](../../evidence/wirestack/wirestack-d011-daily-by/unit-results.txt)通过 1,250 项核心用例、[184 个场景](../../evidence/wirestack/wirestack-d011-daily-by/scenarios.tsv)及[95 项矩阵](../../evidence/wirestack/wirestack-d011-daily-by/matrix.tsv)，与独立协议门的 [280 份共同输入](../../evidence/wirestack/wirestack-d011-daily-by/production-overlap.txt)一致。[13 个明文 GET 场景／20 次精确请求](../../evidence/wirestack/wirestack-d011-daily-by/sse.txt)与 [TLS 1.2／1.3 六个场景](../../evidence/wirestack/wirestack-d011-daily-by/https-sse.txt)通过；[定向 SSE／HTTP 用例](../../evidence/wirestack/wirestack-d011-sse-reconnect/unit-cases.txt)保留。池与额度、H2 会话和服务端写入仍分开验收。

**W1 消费屏障前置。** [74 项 I/O 定向用例](../../evidence/wirestack/wirestack-d011-pipe-consumption/unit-results.txt)和[独立纯库消费者](../../evidence/wirestack/wirestack-d011-pipe-consumption/consumer.txt)通过。`DirectPipeWriter.awaitConsumed` 复用原写槽，消费与丢弃都可能令 `queuedBytes` 为 0，只有消费成功；退役前不暴露结果。下一前置是确定显式时钟准入和服务端生命周期的合成，普通 `flush` 不改义。

**D-019 显式管道时钟。** [82 项 I/O 定向用例](../../evidence/wirestack/wirestack-d011-clock-pipe/unit-results.txt)及[纯库消费者](../../evidence/wirestack/wirestack-d011-daily-by/managed-pipe.txt)通过；[同一生产源码追加的 worker 测试](../../evidence/wirestack/wirestack-d019-worker-resample/unit-results.txt)验证结算前代次变化必重采，83 项通过。新工厂与原工厂共用管道；在途读、写和最后一字节消费在唤醒尚未投递时仍核对期限样本。分块尾部回归同时覆盖未验证的尾字段和已经确定的禁止字段不凭 reset 重连。下一步是按[生产者验收表](../oros/wirestack-content.md#服务端写入验收w6)实现服务端写入。

**W6 服务端 HTTP/1.1 SSE。** [73 项定向](../../evidence/wirestack/wirestack-d011-sse-writer/unit-cases.txt)、[6 个真实对端请求](../../evidence/wirestack/wirestack-d011-sse-writer/server-peer.txt)和[九项逐断言迁移](../oros/wirestack-assertions.tsv)已核对。独占 body 不改变借用 `Http1MessageBody`；HEAD、预检拒绝、竞争认领、本地停止和真实 reset 各有独立断言。[Daily CF2](../../evidence/wirestack/wirestack-d011-daily-cf2/unit-results.txt)首次把生产者与物理退役前置纳入同一源码验证；H2 SSE 单独验收。

**W4 默认连接池。** [233 项 HTTP 定向](../../evidence/wirestack/wirestack-d011-http1-default-pool/unit-cases.txt)与同源码[真实 HTTP](../../evidence/wirestack/wirestack-d011-http1-default-pool/http.txt)、[HTTPS／WSS 对端](../../evidence/wirestack/wirestack-d011-http1-default-pool/https.txt)通过。默认在原账本内同时计一个旧连接和一个替换候选；迟到装配不交付，未确认退役仍占额。池门裁决响应交付／归还；关闭观察者可停止而不接管原清理。[Daily CI](../../evidence/wirestack/wirestack-d011-daily-ci/unit-results.txt)通过 1,274 项核心用例、184 个场景和 95 项矩阵。下一步是配置化硬上限、原点公平排队和生存期淘汰；没有用默认池证明代理／TLS 身份键或 H2。

**W4 配置容量、优雅退役和快照。** [同源 Daily](../../evidence/wirestack/wirestack-d011-http1-pool-retire/run.txt)通过 1,292 项核心、184 场景、95 项矩阵；[三个独立 TCP 源](../../evidence/wirestack/wirestack-d011-http1-pool-retire/http1-pool.txt)核对 3 次 accept、4 条准确请求、拒绝无新拨号、同连接复用及退役后归还。已接入配置硬限额、公平等候、两类寿命、`retire()` 与单账本观测；下一步是代理路由接线、共享预算与协议连接池，不能由本组代签。

**W4 明文正向代理。** [同源 Daily](../../evidence/wirestack/wirestack-d011-forward-proxy/run.txt)通过 1,294 项核心、184 场景、95 项矩阵。[HTTP 真实代理与直连旁路](../../evidence/wirestack/wirestack-d011-forward-proxy/forward-proxy.txt)验证四条连接、十个请求、407 正文和双向重定向；[WebSocket 两种路径](../../evidence/wirestack/wirestack-d011-forward-proxy/websocket.txt)验证真实 upgrade 和退役。下一步是复用同一分帧与归还契约实现 CONNECT，再接显式 TLS，不能让 HTTPS 在代理命中时回退直连。

**W4 低层 CONNECT。** [同源 Daily](../../evidence/wirestack/wirestack-d011-http1-connect/run.txt)通过 1,299 项核心、184 场景、95 项矩阵；[独立 TCP 对端](../../evidence/wirestack/wirestack-d011-http1-connect/connect.txt)验证 authority、103→204、预读一次性交付、407 保留正文及实际退役。普通 HTTP 与 CONNECT 共用有界（16）中间头读取；关闭、取消不能交付前缀。显式 TLS 接线需另做原生退役及代理网络验收。

**W3/W4 显式 HTTPS 代理。** [同源 Daily](../../evidence/wirestack/wirestack-d011-https-proxy/run.txt)通过 1,305 项核心、184 场景、95 项矩阵；[独立真实代理](../../evidence/wirestack/wirestack-d011-https-proxy/https-proxy.txt)核对认证隔离、拒绝后的无握手、源站名称校验；另有 77 个既有 TLS/HTTPS/WSS 对端组。原生 TLS 引擎与 TCP 退役分别取证，HTTP 核心不导入 TLS。下一步验证 HTTP/2 在 GOAWAY 后存量流仍可读写，再接协议连接池。

**W5 HTTP/2 本地 drain。** [同源 Daily](../../evidence/wirestack/wirestack-d011-h2-drain/run.txt)通过 1,309 项核心、184 场景、95 项矩阵；[独立 TCP](../../evidence/wirestack/wirestack-d011-h2-drain/h2-drain.txt)确认一次 GOAWAY、存量双向数据、兄弟流独立 RST、无新流及 TCP EOF。不同 initiator 的流号单独判断；被排除流的 HPACK 和完整带 padding DATA 的连接窗口仍推进。9 类定向边界覆盖队列满、早于 SETTINGS、已排队 END_STREAM、fatal GOAWAY 等。下一步分离首调用预算与连接寿命，再接入协议池。

**W5 HTTP/2 启动和退役；W6 代理 WSS。** [同源 Daily](../../evidence/wirestack/wirestack-d011-h2-start-wss-proxy/run.txt)通过 1,314 核心、184 场景、95 项矩阵。已验证前言精确失败前缀、启动观察取消与连接任务寿命分离、`finish` 与未发布启动竞争、暂拒 abort 的真实边界。[经 CONNECT 的 WSS](../../evidence/wirestack/wirestack-d011-h2-start-wss-proxy/wss-proxy.txt)另验证两级协议关闭与传输退役，407 和证书名称错误不升级。下一步：首流提交后才发布可复用 H2 连接；继续补齐有界等待、真实退役与协议适配证据。

**W5 对端 GOAWAY。** [同源 Daily](../../evidence/wirestack/wirestack-d011-h2-peer-goaway/run.txt)通过 1,315 核心、184 场景、95 项矩阵。[独立 TCP](../../evidence/wirestack/wirestack-d011-h2-peer-goaway/h2-drain.txt)确认保留流实际双向读写，排除流不重放或额外发 RST；带 1xx 证据的流不判作确定未处理。协议池与 HTTP/1 共用按源站轮转的接纳队列；HTTP/1 的包测试及真实池对端已回归。H2 连接池首次提交与物理容量另行验收。

**W3/W5 严格 H2 TLS 池、W6 H2 gzip。** [同源 Daily](../../evidence/wirestack/wirestack-d011-h2-pool-health-gzip/run.txt)通过 1,351 核心、184 场景、95 项矩阵。独立对端验证[明文跨源换槽](../../evidence/wirestack/wirestack-d011-h2-pool-health-gzip/h2-pool.txt)、[真实 PING](../../evidence/wirestack/wirestack-d011-h2-pool-health-gzip/h2-health.txt)、[H2 TLS 直连／CONNECT](../../evidence/wirestack/wirestack-d011-h2-pool-health-gzip/h2-tls-pool.txt)及 [H2 gzip 校验后 trailers](../../evidence/wirestack/wirestack-d011-h2-pool-health-gzip/h2-gzip.txt)。TLS 收拢实际的在途密文读后再发关闭告警；不新增基础设施。下一步核对 adaptive ALPN 缺失选值、H2 逻辑 CONNECT、H2 SSE 和 Linux socket 选项；以上证据不代签完整迁移。

**W3 单次 ALPN、W5 逻辑 CONNECT、W6 H2 SSE 客户端。** [冻结 Daily EM](../../evidence/wirestack/wirestack-d011-daily-em/run.txt)通过 1,394 核心、184 场景、95 项矩阵。另有 [TLS 1.2／1.3 单次装配](../../evidence/wirestack/wirestack-d011-guarded-alpn/peer.txt)、[逻辑 CONNECT 明文／TLS 独立对端](../../evidence/wirestack/wirestack-d011-h2-connect-peers/h2-connect-tls.txt)和[明文 SSE 兄弟流、游标与退役](../../evidence/wirestack/wirestack-d011-h2-sse-client/h2sse.txt)。ALPN 收尾故障路径待整改及重审；上述记录不签收自动协议池、显式 Push、H2 SSE producer 或正式性能。[EA 的 SR-COPY 失败](../../evidence/wirestack/wirestack-d011-h2-tunnel-review/earlier-ea-failures.tsv)仍保留。

**W3／W5／W6 HTTP/2 和 ALPN 整合。** [冻结 Daily FE](../../evidence/wirestack/wirestack-d011-daily-fe/run.txt)通过 1,419 项核心测试、184 个场景和 95 项矩阵。同批 [独立协议门](../../evidence/wirestack/wirestack-d011-protocol-fe/inputs.sha256)验证单次认证 ALPN、显式 Push 双向、RFC 8441 WebSocket、SSE 双向及逻辑 CONNECT。退役队列已复审并以跨代信用、12 字节预算下的拒绝及实际 RST 认领边界取证；Push 的方向错误、父取消 PING 栅栏及 GOAWAY 观察有定向回归。下一步是复审这些 Push/SSE 整改、补 Linux socket 控制和统一协议池，之后跑独立制品与正式性能门。不把 Daily 当成完整 Wirestack 签收。

**W2 Linux TCP 创建控制。** [冻结 Daily FG](../../evidence/wirestack/wirestack-d011-tcp-creation-fg/run.txt)通过 1,419 核心、184 场景及 95 项矩阵。458 项原生检查读回 TCP 内核生效值；公网无依赖的回环消费者分别验证监听关闭在接受移交前与移交后，前者 EOF、后者仍可双向传输。本条不签收连接建立后的 socket 查询／修改、UDP 或 Unix 能力。

**W6 HTTP/2 SSE 对端取消与终帧故障。** [冻结 Daily FH](../../evidence/wirestack/wirestack-d011-daily-fh/run.txt)通过 1,421 核心、184 场景和 95 项矩阵，同源码独立协议门通过。[红绿回归和双向 TCP 证据](../../evidence/wirestack/wirestack-d011-h2-sse-fh/run.txt)分别证明空生产者被唤醒、终帧保留已发正文及物理原因、兄弟流仍完成。此后评审另发现清理观察者可能掩盖主失败，须以后续批次验收。

**W5 正常早拒绝／W6 清理优先级。** [FM 定向证据](../../evidence/wirestack/wirestack-d011-h2-focused-fm/run.txt)核对完整响应加 `NO_ERROR` 保留响应和兄弟流，未认领的上传为 `Closed(0)`，不伪报调用方取消。FK 的 SSE 清理观察者即使抛错也不覆盖已经确定的正文前缀和主失败。

**W2 UDP peer、选项与组播。** [冻结 FN](../../evidence/wirestack/wirestack-d011-udp-fn/run.txt)通过 1,427 核心、184 场景、95 项矩阵；独立 namespace 实测 IPv4/IPv6 入组接收、退出后不再交付、16 项额度和 IPv4 广播开关。回环另证实默认 peer 筛选、更换 peer、原端口恢复与可重入时钟的关闭退役。UDP 并发停止的完整旧契约、显式双栈和 Unix 仍未签收。

**W2 Unix 地址值。** [79 项网络单测和独立纯库消费](../../evidence/wirestack/wirestack-d011-unix-values-fr/run.txt)通过；命名边界以字节计，保留原 pathname 拼写、抽象名内嵌／尾随 NUL，无名值与命名值分开。三个旧断言已映射。下一前置是按独立评审复用遇到背压仍可取消的原生授权，并区分路径 VFS 等待和原节点所有权。

**W3/W4/W5 单次自适应 HTTPS 池。** [FR 独立 AWS-LC 对端](../../evidence/wirestack/wirestack-d011-protocol-fr/run.txt)通过 HTTP/1.1↔HTTP/2 单物理额度切换；[同源码 342 项 HTTP 定向](../../evidence/wirestack/wirestack-d011-h2-focused-fr/run.txt)另覆盖迟到握手清理隔离、H1 主动释放和调用方取消的回调拒绝、H2 原生 abort 与兄弟 RST 竞争、最终响应与正文前缀。仍需为 H2 前任补充严格先退役后拨号的门控回归，并补晚取消精确进度对照与 HTTP/1.1 Expect。

**W3 托管私钥操作。** [FV 定向回归](../../evidence/wirestack/wirestack-d011-key-fv/run.txt)通过 88 项 I/O、343 项 HTTP、64 项 TLS。停止取既有调用状态而非等待通知；回调真实结束前不宣告原生退役。尚未提交的结果只拒绝一次；已由 provider 接收的结果不再撤销，但停止阻止会话移交。原始解密块被清除，普通异常保留原因、`Error` 原样传播。另以门控回归证明前任 HTTP/1.1 的认证退役凭据未确认时不拨后继源站；真实协议切换仍以 FR 对端结果为证据。

**W3 AWS-LC 外部私钥。** [FY 九条独立 TLS 连接、68 项 TLS 定向和编译反例](../../evidence/wirestack/wirestack-d011-key-fy/run.txt)覆盖同证书的不同 SNI 服务、原回调错误、身份构造拒绝错配 SPKI、静态 RSA 仅一次解密、ECDHE/TLS 1.3 不解密、两版本外部签名客户端 mTLS，以及外部回调不可读。[整合 FX Daily](../../evidence/wirestack/wirestack-d011-daily-fx/run.txt)通过 1,455 核心、184 场景、95 项矩阵；它早于身份构造验证、HTTP 优雅关闭反例和继承截止补测。原生取消、正式安装与性能仍不签收。

**一轮冻结制品门通过，最新源码尚未签收。** [FX 完整制品门](../../evidence/wirestack/wirestack-d011-packaging-fx/run.txt)核对 142 项制品及 206 条证据记录，越过了旧 JSON 及 HTTP 故障。FY [两项原样关闭故障回放](../../evidence/wirestack/wirestack-d011-http-close-peer-fy/run.txt)证明截断只在响应归还报告原生 EIO，已完整的超限正文只在关闭客户端时报告 EIO。GE [351 项 HTTP、90 项 I/O 和独立 TCP](../../evidence/wirestack/wirestack-d011-h1-server-continue-ge/run.txt)又证明：宿主先关闭流时，HTTP 的首次 close／abort 即使为空操作也不能退还未确认的槽。服务端在首次需要从传输读取正文时才发 `100 Continue`，独立对端分别等到完整 `100` 后发送定长和分块正文，最终响应可不批准上传。

**W4 HTTP/1.1 `Expect: 100-continue`。** [GI 定向](../../evidence/wirestack/wirestack-d011-h1-continue-gi/run.txt)通过 360 项 HTTP 回归，加上双向独立 TCP 和六条真实 TLS 1.2／1.3 客户端连接。短等待到期不取消已开始的响应读取；有部分最终头仍能完成解析。拒绝先到不打开上传且不复用连接；不以 Wirestack 允许复用的旧断言代签。已验证待决解析器拒绝自等、关闭观察者须等待真实退役及停止后的迟到装配仍持有未确认槽。[整合 GI Daily](../../evidence/wirestack/wirestack-d011-daily-gi/run.txt)通过 1,473 核心、184 场景和 95 项矩阵；独立阶段预算、整套发布复现及正式性能仍待验收。

**W2 双栈与 W4/W5 物理退役。** [GL 整合 Daily](../../evidence/wirestack/wirestack-d011-daily-gl/run.txt)通过 1,477 核心、184 场景、95 项矩阵；实测 IPv6-only 与同端口 IPv4 并行 bind，显式双栈接收 IPv4 `G`、IPv6 `H`。仍未提供 TCP 运行时 `getOption`。[GM 365 项 HTTP 与认证对端](../../evidence/wirestack/wirestack-d011-http-gm/run.txt)覆盖 H2 构造／启动、自适应协议选定后取消及 CONNECT 的物理槽不早退；证实正文工厂仍在运行时保留原解析错误、硬停止不被通知解绑错误替换。[GP 366 项及真实 TCP 关闭后 EIO](../../evidence/wirestack/wirestack-d011-http-gp/run.txt)区分诊断、端点退役、任务汇合和容量归还；该对端证据仅覆盖严格明文 H2 池。

**整合 GR。** [1,482 项核心测试、184 场景、95 项矩阵](../../evidence/wirestack/wirestack-d011-daily-gr/run.txt)全通过；独立 HTTP/2 TCP 对端同时记录两次真实 connect，换槽失败不发起新 connect，且确认物理端点与协议任务各自退役。13 个旧 HTTP/1.1 解析／成帧用例和外部 TLS [重复签名算法／错配 SPKI](../../evidence/wirestack/wirestack-d011-key-peer-gr/run.txt)已有定向映射。

**GT 外部私钥停止。** [69 项 TLS、九条原有互操作及两条待决签名对端](../../evidence/wirestack/wirestack-d011-key-gt/run.txt)通过。托管层在真正委托前停止，显式拒绝同一待决原生请求；拒绝、引擎释放、真实 TCP 终止各有观察。密文写失败由独立定向用例证明，原生复跑未发现非零待刷密文窗口。当前源码的完整制品门和正式性能仍未签收。

**GW 完整独立协议门与主机路由；GV 制品门。** [GW 411 项冻结输入](../../evidence/wirestack/wirestack-d011-protocol-gw/run.txt)通过 DNS/TCP、H1/H2、HTTPS、代理、WebSocket、SSE、gzip 和选配链接边界。[GW 84 项网络回归与真实路由](../../evidence/wirestack/wirestack-d011-network-gw/run.txt)验证无 resolver 的数值路由及明文／认证竞速共用 `TcpConnector`，同一路线 ID 贯穿解析、拨号与交付，候选 ID 各自独立。[GV 单轮生产制品门](../../evidence/wirestack/wirestack-d011-packaging-gv/run.txt)通过 142 项制品与 206 条事件记录。复现签收、原生 Unix 和正式性能仍未完成。

**GW 整合门未全绿。** 1,488 项核心测试通过；`stream-half-compete` 的原生栅栏本轮未被观察到，依赖它的 `SR-HALF-STOP` 与 `PROC-CAPTURE-FAULT` 两项矩阵失败。同一冻结 ELF 定向重放通过，不覆盖原失败。原日志及源码留在任务目录，不将复跑写回冻结证据。

**HC 整合；HD HTTP/1 阶段。** [HC Daily](../../evidence/wirestack/wirestack-d011-daily-hc/run.txt)通过 1,501 项核心、184 个场景及 95 项矩阵。[HC 独立协议门](../../evidence/wirestack/wirestack-d011-protocol-hc/run.txt)确认三类阶段结果在真实 TCP、TLS 1.2 和 TLS 1.3 上按所属层报告进度。[HD 独立复审和定向回归](../../evidence/wirestack/wirestack-d011-http-hd/run.txt)补齐时钟回调自等待拒绝、软唤醒先提交已观察到的硬到期，以及服务端 `100` 累计短写前缀；HC 冻结轮早于这三项修正。

**HE 整合及独立协议门。** [1,505 项核心、184 场景、95 矩阵](../../evidence/wirestack/wirestack-d011-daily-he/run.txt)全通过。[同基线真实对端](../../evidence/wirestack/wirestack-d011-protocol-he/run.txt)覆盖 HD 修正，并核对 IPv6 先胜时 IPv4 未拨号、序号 2 跳过事件。原生 Unix 下一步先补现有网络获取的作用域与继承停止，不新增数据通道；安装复现和正式性能仍未签收。

**W2 网络获取作用域。** [HH Daily](../../evidence/wirestack/wirestack-d011-network-hh/run.txt)通过 1,505 项核心、185 个场景、95 项矩阵；[独立验收](../../evidence/wirestack/wirestack-d011-network-hh/scope.txt)核对预取消不触碰 native staging、已提交的 accept 由调用作用域取消、同一监听器随后成功交付字节。使用同一 ELF 在[独立 namespace](../../evidence/wirestack/wirestack-d011-network-hh/groups.txt)重验 IPv4／IPv6 组播及 IPv4 广播。不签收 native claim 前的停止胜序、强制登记失败、继承停止或原生 Unix。

**HI 网络结果；HJ HTTP/1 旧断言。** [HI Daily](../../evidence/wirestack/wirestack-d011-network-hi/run.txt)通过 1,505 项核心、185 个场景、95 项矩阵；原生 463 项断言区分 `Busy(-4)` 和未裁定哨兵，保留真实记录的零前缀与 errno。[HJ 382 项 HTTP](../../evidence/wirestack/wirestack-d011-http-hj/run.txt)和独立复审覆盖 `100` 许可／等待回退后已完整上传且响应头仍按原绝对期限失败。HI 不签收父停止传递；HJ 不承诺跨越响应头期限后继续发送正文。

**HK 父停止与托管状态。** [定向红绿和独立检视](../../evidence/wirestack/wirestack-d011-network-hk/run.txt)确认父链显式 `TimedOut` 优先于本地禁止排空、原生记录上的 `Busy(0)` 到达托管调用者且同一监听器仍能转交连接。95 项 I/O 与四个 Linux 消费场景通过；正常对象不含注入或 submit 重命名符号。下一步用原账本把活跃父停止同步交给 native claim，并用 Unix pathname／abstract 对端取证；本轮定向结果不代签整树。

**HL 同源整合；HJ 生产复现未签收。** [HL Daily](../../evidence/wirestack/wirestack-d011-daily-hl/run.txt)通过 1,507 项核心、185 个场景、95 项矩阵，含 463 项原生网络断言。[半关闭](../../evidence/wirestack/wirestack-d011-daily-hl/stream-half-compete.txt)先协作等待热启动所有者，再等原生许可栅栏；未放宽拒绝 `SHUT_WR`、未退额度、真实 fd 关闭及错误共享断言。[HK 的失败](../../evidence/wirestack/wirestack-d011-daily-hl/earlier-hk-half-failure.txt)保留。[HJ 冻结生产 A](../../evidence/wirestack/wirestack-d011-packaging-hj/run.txt)复核 651 份输入、142 项制品与 206 条事件；B 超时未生成收据，三门验证正确拒绝，不能算两轮复现。

**HO 继承停止的真实 TCP 对照。** [冻结红绿与独立检视](../../evidence/wirestack/wirestack-d011-inherited-ho/run.txt)移除快路登记后真实 accept 取走本应留给继任者的连接；恢复快路后，原请求 `Cancelled(0, errno=0)`，继任请求接收同一 peer 并读到 `i`，另验无 peer 时的普通唤醒退役。定向 I/O 97 项通过。独立检视只接收本对照；shutdown sweep 的晚停止胜序及 native 调试输出的阻塞须修复，不签收 D-012 或 Unix。

**HT Unix 流定向运行（未签收）。** [真实 AF_UNIX 对端](../../evidence/wirestack/wirestack-d011-unix-ht/run.txt)通过八类路径／抽象名、拨号拒绝、FIN、监听关闭后已接管的流继续、绑定后取消真实退役。旧快照在实绑后进入 `Clock.now()` 的重入 shutdown 并超时；修正先释放 opening pin，该调用返回且没有交付 listener。该冻结版本的 native fence 先后和观察一致性仍被独立检视拒绝；后续修复要求换源码重验，不以这组通过消除反例。

**HY 同源 Daily 与 Linux Unix 流签收。** [冻结验收记录](../../evidence/wirestack/wirestack-d011-integration-hy/run.txt)复核 1,530 核心测试、186 场景与 95 矩阵；342 项原生资格断言与八类独立 AF_UNIX 交换通过。独立审查接收 pathname/abstract 流获取切片：停止早于封存仍保留实际 `EADDRINUSE`，晚停止不改已封存失败，丢弃的拨号 fd 在结果可见前已被真实 peer 观察到 EOF。复用同一 Daily ELF 的独立 namespace 组播仍通过。Unix 数据报和 TCP 建连后的选项不在这组签收内；低层客户端 101 虽通过同轮真实对端，未通过独立审查的零正文探测预算与读取／关闭竞争。

**IY–JF 定向证据。** [IY](../../evidence/wirestack/wirestack-d011-network-iy/run.txt)复验 Linux 栅栏胜序及真实 Unix/TCP；[JE](../../evidence/wirestack/wirestack-d011-tls-preflight-je/run.txt)验证服务端候选预检、TLS 1.2/1.3 旧票据保护与新代次隔离；[JF](../../evidence/wirestack/wirestack-d011-connect-export-jf/run.txt)加入池化 CONNECT、失败传输原所有者退役及 exporter 任务收尾。下一步：把冻结配置接入现有客户端池和服务端接纳边界，保留同一物理配额；再做同源码 Daily 与独立验收。

**JJ–JL 评审修复及实网证据。** [池化 CONNECT、分离的直接／代理解析和 H2 晚 DATA](../../evidence/wirestack/wirestack-d011-pool-edges-jl/run.txt)通过定向验证；[固定上下文的服务端 accept 回执](../../evidence/wirestack/wirestack-d011-proxy-tickets-jj/run.txt)另经真实 TLS peer 退出验证。九条 exporter 旧断言已绑定[同源结果](../../evidence/wirestack/wirestack-d011-bounded-exporter-jj/run.txt)。整合 Daily、动态配置发布和制品复现仍未签收。

**JM / JN。** [整合 Daily](../../evidence/wirestack/wirestack-d011-daily-jm/run.txt)通过 1,637 核心、189 场景、95 矩阵；[选配 AWS-LC](../../evidence/wirestack/wirestack-d011-awslc-native-jn/run.txt)两轮独立构建全部七项逐字节一致。独立服务端 accept／客户端候选回执检查通过定向范围；仍需运行中多代配置发布、完整 Oros 双生产组装、性能及剩余旧断言验收。

**JQ–JS：** [独立协议门](../../evidence/wirestack/wirestack-d011-protocol-jq/run.txt)退出 0；[H1 封口](../../evidence/wirestack/wirestack-d011-http1-server-seal-js/run.txt)经过 464 项 HTTP 用例与真实 TCP 流水线验证，[不可变 DNS 输入](../../evidence/wirestack/wirestack-d011-route-inputs-jr/run.txt)保留原连接器及两腿隔离。它们为后续原子发布提供原语，不代签运行中配置切换。

**JW / KC：** [独立复审](../../evidence/wirestack/wirestack-d011-server-retirement-jw/run.txt)覆盖 H1 接纳／错误优先级／移交与精确退役修复；[独立 TLS 和 H2 对端](../../evidence/wirestack/wirestack-d011-server-protocol-kc/run.txt)验证真实 ALPN 选择及启动／运行中 GOAWAY。当前下一项仍是把冻结的配置和协议封口接进同一运行中的接纳事务，而不是再增加一套传输。

**KB / KE。** [KB 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-kb/run.txt)通过 1,647 项核心测试、189 个场景和 95 项矩阵。[KE 生产构建 A](../../evidence/wirestack/wirestack-d011-packaging-ke/run.txt)通过 142 项制品核对及 206 条事件校验。两者不是最新运行时配置切片的同源验收。

**KM：运行中服务端替换。** [独立对端](../../evidence/wirestack/wirestack-d011-server-rotation-km/run.txt)通过同一监听器的 H1／H2 优雅替换和安全替换四组，以及 97 个既有 HTTPS 对端组。该轮之后继续整改原协议任务自等、未登记 TCP 端点与 TLS 引擎启动仲裁；客户端原子配置发布不在该实现内。

**KR：实际期限归因。** [整合 Daily](../../evidence/wirestack/wirestack-d011-daily-kr/run.txt)通过 1,649 项核心测试、189 个场景和 95 项矩阵。[定向 DNS 及 TCP 证据](../../evidence/wirestack/wirestack-d011-dns-provenance-kr/run.txt)区分原生超时、阶段／调用期限，以及接管前后真正胜出的 deadline。

**KE 独立复现。** 首次重放没有最终回执；[独立重建 B](../../evidence/wirestack/wirestack-d011-packaging-ke-replay/run.txt)核对同一 684 项源码及 33 项规格，142 项产物逐项相同。此结论只覆盖 KE 冻结输入。

**LC／LE／LF。** [独立 TLS 对端](../../evidence/wirestack/wirestack-d011-server-rotation-lc/run.txt)三次通过八组，补齐旧 H1 空闲连接在 peer 仍持有时归还额度、旧 H2 流未释放时新握手启用 mTLS、单一连接槽循环复用，独立复审支持六条旧断言。[DNS TCP 对端](../../evidence/wirestack/wirestack-d011-dns-tcp-le/run.txt)记录了总期限的三字节前缀及分阶段期限后的备用服务器一次响应。[LF 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-lf/run.txt)通过 1,652 项核心、189 场景、95 矩阵。服务端关闭与发布双胜序、失败发布归属、客户端完整配置切换及正式性能仍未验收。

**LO–LW。** [LO](../../evidence/wirestack/wirestack-d011-daily-lo-failed/run.txt) 的 IPv4 伴随 bind 返回 `EADDRINUSE`，两项网络矩阵未通过；[LS 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-ls/run.txt) 通过 1,656 核心、189 场景、95 矩阵，未将 LO 的绑定失败记为已修复。[LW 独立复审](../../evidence/wirestack/wirestack-d011-server-publish-lw/review.txt) 确认关闭／发布两胜序和关闭后重新轮转拒绝，映射第七条服务端旧断言；并核对 worker、wire abort 与取消通知错误的优先级。[LU](../../evidence/wirestack/wirestack-d011-http1-retry-lu/run.txt) 验证显式 HTTP/1.1 重投及有期限的响应释放不能自等 DNS 退役，仅覆盖已证实的建连失败等切片；继续补齐写正文、Expect、H2／自适应策略和完整配置切换。

**LZ。** [冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-lz/run.txt) 通过 1,659 项核心、189 个场景和 95 项矩阵。严格 HTTP/2 的 [九组独立明文对端](../../evidence/wirestack/wirestack-d011-h2-retry-lz/run.txt) 验证 GOAWAY 排除及普通 RST、边界内、已见 103、已交付响应、禁止重投和 one-shot，均核对兄弟流与租约；明文 ELF 无 TLS 或 Wirestack 运行依赖。自适应仅回归原行为，尚未签收显式重投。

**MF–ML。** [冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-mf/run.txt)通过 1,662 项核心、189 个场景和 95 项矩阵。[MH 独立复审](../../evidence/wirestack/wirestack-d011-adaptive-target-mh/review.txt)确认自适应重投在两版 TLS 上切回原有空闲 H1 TCP 时仍用当前路径和查询字符串。[MJ](../../evidence/wirestack/wirestack-d011-h2-retry-mj/review.txt)证明交付后真实 GOAWAY 不授权重投；[ML](../../evidence/wirestack/wirestack-d011-retry-budget-ml/review.txt)证明重试与真实重定向的第二次 DNS 查询都继承原绝对截止时间，并补证了暂态 DNS 后成功的 GET。四条旧断言经独立复审可映射。

**MN–MQ。** [MP 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-mp/run.txt)通过 1,663 项核心、191 个场景、95 项矩阵；[新系统解析证据](../../evidence/wirestack/wirestack-d011-resolver-mn/review.txt)独立确认五类 EAI、独立 errno 及超时后真实原任务退役。[四十条旧用例](../../evidence/wirestack/wirestack-d011-daily-mf/assertion-review.txt)已独立核对并补录。[MQ](../../evidence/wirestack/wirestack-d011-continue-retry-mq/run.txt)修复 `Expect` 已进入上传时响应头预算先胜、错误包装后遗失的写入证据：原交换退役才重投，真实生产者错误和调用取消仍拒绝。

**MS–MT。** [冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-ms/run.txt)为 1,670／191／95。[WebSocket URL 与互操作](../../evidence/wirestack/wirestack-d011-websocket-authority-mt/review.txt)核对原始字节上限、合法转义与拒绝集，并在真实代理 H1 和 H2 握手保留显式默认端口及正确目标。实际解码验证超大分片被拒后，可继续发送并完成同一消息；两版 TLS 的直接 WSS 和代理 WSS 通过。

**MX–NH。** [NG 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-ng/run.txt)通过 1,675 项核心、192 场景、95 项矩阵。[详细系统解析](../../evidence/wirestack/wirestack-d011-resolver-na/review.txt)保留实际顺序、IPv6 scope、原生诊断和有界去重；取消后的晚候选未公开，原链表及任务实际退役。旧 native 归档因缺新 prepare 符号在链接期拒绝。[严格 H2 实网](../../evidence/wirestack/wirestack-d011-h2-opening-nb/review.txt)确认一次 TCP 拒绝和一次对端 GOAWAY 消耗同一重试上限；[写认领故障](../../evidence/wirestack/wirestack-d011-h2-active-ng/review.txt)在通知前归还准确的 12 字节与原流控许可。[客户端 TLS 装配](../../evidence/wirestack/wirestack-d011-tls-lease-nh/run.txt)在实际已取得的直连或隧道上拒绝已失效租约，仍保留原传输的退役责任；该切片晚于 NG。上游断言 397 条有运行证据、34 条候选、653 条未映射。客户端配置原子替换、H2 跨连接预算及独立服务器性能尚未验收。

**NJ–NO。** [SSE](../../evidence/wirestack/wirestack-d011-sse-limits-nj/review.txt)区分根截止、重连等待和真实 malformed chunk，按配置接受较长响应头。[NN 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-nn/run.txt)通过 1,681 项核心、192 场景及 95 项矩阵。[H2 活跃借用](../../evidence/wirestack/wirestack-d011-h2-late-upload-nm/run.txt)独立对端确认原本只写出 `ab`、兄弟流成功、旧借用退役后才可重投；普通生产者取消、预算耗尽及通知清理失败均不重投。[本地写额度](../../evidence/wirestack/wirestack-d011-h2-data-bounds-no/run.txt)在流控预留前扣除九字节帧头，明确旧限制的拒绝与短写差异。全量旧断言 400 条有运行证据、31 条候选、653 条未映射。协作读取消来源、活动 DATA 重投、跨连接额度、客户端配置原子替换和独立性能仍未验收。

**NQ–NU。** [源属 RST 独立复审](../../evidence/wirestack/wirestack-d011-h2-orderly-proof-nq/review.txt)确认别的连接即使真实发出 `RST_STREAM(NO_ERROR)`，也不能给当前流授权重投。[缩窗／截止／公平复审](../../evidence/wirestack/wirestack-d011-h2-flow-cutoff-nt/review.txt)验证两个已生效但通知被延迟的截止竞争、缩窗许可的准确归还、同一写被 WINDOW_UPDATE 恢复，以及一次授信服务 100 条兄弟流；[物理隔离](../../evidence/wirestack/wirestack-d011-h2-flow-cutoff-nt/peers.txt)单独通过 104 项纯协议测试及 32 组实际明文 TCP 对端。[NU 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-nu/run.txt)为 1,693／192／95。旧断言累计 403 条有对应运行证据、28 条候选、653 条未映射。D-020 池级发送额度与 D-021 TLS 客户端候选离线验证已经分别评审设计，实施和独立验收另记。

**NZ–OB。** [D-020 独立复审和对端](../../evidence/wirestack/wirestack-d011-h2-outbound-oa/review.txt)签收受管 H2 出站范围：明文两物理连接、TLS 1.2／1.3 两服务端代次、保护终结帧和活跃部分写退役；未把接收计入。旧断言累计 406 条有运行证据、25 条候选、653 条未映射。[D-021](../../evidence/wirestack/wirestack-d011-client-preflight-nz/review.txt)签收候选离线验证：独立 TLS 对端确认准确的 mTLS 身份，以及成功和失败预检间仍可恢复的原代票据。[OB 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-ob/run.txt)通过 1,697／192／95。客户端运行时配置代次、在途上传停止的授权来源、接收侧聚合和最终制品仍未签收。

**OJ–OL。** [H2 阶段期限与预留回归](../../evidence/wirestack/wirestack-d011-h2-stage-oj/red-controls.txt)证实原写入阶段到期不会开正文，提交前期满不推进 HPACK；真正 TLS 1.2／1.3 的响应头期满各保留三字节、零重投。两条 GOAWAY 并存时仍可使用完整流退役额度。[OK 逐帧接收](../../evidence/wirestack/wirestack-d011-h2-receive-order-ok/run.txt)证实先分派完整前帧再接纳 DATA，最终头已发布再到期仍不交付。[OL 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-ol/run.txt)通过 1,703／192／95。当前 407 条旧断言有运行证据、25 条候选、652 条未映射；聚合接收与客户端配置发布未签收。

**ON–OY。** [独立接收评审](../../evidence/wirestack/wirestack-d011-h2-direct-authority-oy/review.txt)签收旧断言 602 的替代行为：同次实际 TLS 读先校验 authority 再接纳 DATA，旧物理连接退役后、部分读取仍保留整帧；同源拒绝精确归还三个线字节，其他 authority 正常，原正文退役后恢复。不将旧内部转账 API 的反例改记已运行；实际代理键竞争（601）与无 DATA 的请求所有者行（603）仍未签收。[旧槽泄漏反例](../../evidence/wirestack/wirestack-d011-h2-header-red-ov/control.txt)与 [OX](../../evidence/wirestack/wirestack-d011-h2-header-final-ox/run.txt)证实无锁时钟取样、同一连接两个槽位复用、单槽 SETTINGS ACK 和已发布原调用取消。冻结 [OU](../../evidence/wirestack/wirestack-d011-daily-ou/run.txt)为 1,711／192／95，早于 OX 提交保护。旧断言现 408 条有运行证据、25 条候选、651 条未映射。

**OZ–PL。** [OZ 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-oz/run.txt)通过 1,713 项核心、192 个场景和 95 项文件矩阵，包含 OX 的提交保护。[PL 实网及独立评审](../../evidence/wirestack/wirestack-d011-client-resolver-pl/review.txt)签收旧断言 56 的替代行为：更新源站或代理 DNS 时，另一腿在同一 TLS socket 上复用；CONNECT authority、原 SNI 与选定 ALPN 不变。单槽 h2c、已取消的关闭作用域、四种上传停止的一个字节进度及旧回执自等拒绝另有证据。累计 409 条旧断言有运行证据、25 条候选、650 条未映射；DNS 安全发布及保留上限、运行时 TLS 配置发布未签收。

**PN–PP。** [PN 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-pn/run.txt)通过 1,718／192／95；[PP 定向门](../../evidence/wirestack/wirestack-d011-retirement-pp/run.txt)在收尾期间持有 GOAWAY 验证显式关闭不在池锁内取时钟，且携带错误的真实终结仍汇合原任务。TLS 临时预留放弃不封候选；外部密钥绑定被拒时工厂授权次数为零。它们是 D-028 的底层条件，不代表池已支持运行中凭据发布。

**PQ–PS。** [PQ 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-pq/run.txt)通过 1,721 项核心、192 场景、95 项文件矩阵。[独立复核](../../evidence/wirestack/wirestack-d011-h1-resolver-ps/review.txt)落实 55 与 59：已赢启动的旧 DNS 查询晚到仍只完成原 TCP 交换；64 个真实持有代次下新发布原子拒绝，不拨号、不耗序号。归还一个旧正文且 TCP 实际终结后，立即接纳第 65 代，其他正文逐个验证。累计 411 条有运行证据、25 条候选、648 条未映射。

**PY：严格 H2 TLS 的 DNS 代次与取消观察。** [真实 TLS 1.2／1.3 对端与独立复审](../../evidence/wirestack/wirestack-d011-h2-graceful-py/review.txt)核对同一 TLS 终端在观察者 `Cancelled(0)` 后保持打开，待第二个许可允许客户端显式关闭，才观察到 TCP 终结并汇合原回执；不拨后继。正常换腿保留正文，待旧 TLS/TCP 退役后在新 socket 保持 authority、SNI 和 ALPN。旧断言 494 额外核对同一优雅 GOAWAY 后协议注册表与流控账户均归零。累计 412 条有运行证据、24 条候选、648 条未映射。

**PZ：D-028 共用认证前置。** [51 项 secure 单测、172 组独立对端和非作者检视](../../evidence/wirestack/wirestack-d028-supplied-pz/review.txt)覆盖严格 H1、严格 H2 及自适应 ALPN。认证仅消费已取得的双工，按角色保留原阶段检查、原生回执和证书／ALPN 拒绝语义。不新增拨号、Transport SPI 或已接纳用途的归还点。池仍未发布运行中的 TLS 凭据代次。

**QB：单物理槽的 100 次空闲 DNS 替换。** [九组真实对端及独立签收](../../evidence/wirestack/wirestack-d011-h1-resolver-qb/review.txt)核对 101 个实际 socket 与查找／拨号、每次租约的接纳与归还、发布返回即完成旧空闲退役、原 jar 的精确 `Cookie`，以及关闭后的空账本。旧断言 54 用公开行为代替内部钩子计数，不签隐式 Cookie 或 TLS；55、59 在新夹具输入下重验。累计 413 条有运行证据、24 条候选、647 条未映射。

**W7 独立 TCP 工作负载。** [固定 SDK、产物摘要与功能回执](../../evidence/wirestack/wirestack-d011-tcp-partial/functional.txt)和非作者复审确认，一条实际回环连接完成默认 256 轮、双向 65,536 字节、校验和 4,161,536。历史 Wirestack 回放输入不变；本轮不记录正式性能。

**QC–QG：整合冻结、独立取消凭据与真实 H2 writer。** [QC 冻结 Daily](../../evidence/wirestack/wirestack-d011-daily-qc/run.txt)通过 1,721 核心、192 场景、95 项文件矩阵。[QD](../../evidence/wirestack/wirestack-d029-cancellation-qd/run.txt)验证原取消源在门内发布、门外通知，且首次失败不阻断后继通知；独立 API 消费通过，仍未接入 DNS 安全发布。[QG](../../evidence/wirestack/wirestack-d011-http-regressions-qg/review.txt)在原 64 流双向复位与通知计数之外，检查真实 writer 仍 `Open`、按胜序发出的 RST、准确归还四字节额度和同连接后继响应，签收 581。177 仍为候选，不能把两个不同的握手操作拼成逻辑完成证据。累计 414 条有运行证据、23 条候选、647 条未映射。

**QN：严格 HTTP/1.1 的 DNS 安全替换。** [独立复审](../../evidence/wirestack/wirestack-d029-h1-security-qn/review.txt)和[43 组实际对端](../../evidence/wirestack/wirestack-d029-h1-security-qn/peers.txt)验证源站、代理两种选择性撤销，以及已移交 CONNECT 跨两种替换和客户端关闭后仍由原调用方终结。537 项 HTTP、103 项 net 单测通过；竞速回调排空拒绝自等、代理在真实终结与关闭诊断并存时归还原槽。不代签 H2／自适应 DNS 安全替换或 TLS 凭据发布。旧断言 416 条有运行证据、23 条候选、645 条未映射。

**QR：真实 DNS QTYPE 与可归因的坏报文。** [109 项 net 单测、14 组真实 UDP/TCP 及独立复审](../../evidence/wirestack/wirestack-d011-dns-qr/review.txt)落实 896、905：观察九种 QTYPE，完整匹配后的单个坏回包保留原解析异常，错误区段不污染下一次查询。过大的报文不虚构原因；匹配前无法解码的包不抢先终结。936 因公开关闭分类不同仍是候选。累计 418 条旧断言有运行证据、24 条候选、642 条未映射。

**QT–QX：H2 原停止提交、DNS 缓存与服务端 WebSocket。** [QT](../../evidence/wirestack/wirestack-d011-h2-takeover-qt/run.txt)固定优雅与关闭抢占的两种模式选择，实际连线终结后仍按原 writer 的 join 发布结果；[QX HTTP](../../evidence/wirestack/wirestack-d011-http-qx/run.txt)有 567 项 HTTP 和 107 项 h2，验证原令牌已发布、有效通知尚未转发时私有头批次仍不能提交。[QX DNS](../../evidence/wirestack/wirestack-d011-dns-qx/review.txt)有 114 项 net 与 14 组实网，新增签收 906、908、909；907 仍为固定容量替代候选。[QU 服务端 WebSocket](../../evidence/wirestack/wirestack-d011-ws-server-qu/review.txt)独立验收真实 TCP 的 RFC 摘要、文本／二进制、关闭和普通 426／400，不代签 H2 WebSocket 或 177。累计 421 条旧断言有运行证据、25 条候选、638 条未映射。

**QZ：原生 HTTP/1.1 keep-alive 功能基准。** [独立接受的 M5-030 负载](../../evidence/wirestack/wirestack-d011-h1-keep-alive-qz/functional.txt)经真实单 TCP、一次拨号和接纳：200 次预热，2,000 次空响应，状态校验和 400,000。准备与退役在计时外，失败路径仍关闭并汇合两端。旧文件、TCP 模式重验。尚缺同一批准 SDK 的固定 stdx 对照与独立服务器采样；不签收 M5 流式、M6 内存多路复用或 M12 实网性能。

**RA／RD：严格 H1 自等屏障与 WebSocket 旧断言。** [RA](../../evidence/wirestack/wirestack-d028-h1-ra/run.txt)八个定向用例通过，含 DNS/TLS 交叉与整池停止回调；明文 HTTP 外部程序不带 AWS-LC 或 HTTP 加密归档也能构建并完成三组实网。HTTP 全包另有一个 multipart 用例触发运行上限，不记全绿；TLS 预读与活跃 CONNECT 的轮转仍需独立签收。[RD](../../evidence/wirestack/wirestack-d011-ws-wire-rd/run.txt)验收 193、197，以原种子执行 3,612 次有限线缆运行。累计 423 条原断言有运行证据，25 条候选，636 条未映射。

**RF：SSE 原始确定性语料。** [两份精确回执及独立源码核对](../../evidence/wirestack/wirestack-d011-sse-rf/run.txt)签收 1044、1045：保留两个原种子、594 个切分、1,536 个变体读法和原消费／保留上限；91 项 SSE 测试通过。累计 425 条原断言有运行证据、25 条候选、634 条未映射。

**RG：严格 H1 TLS 发布、内存基准功能。** [七组真实 TLS 对端及独立裁决](../../evidence/wirestack/wirestack-d028-h1-rg/review.txt)核对 HTTP 层预读和旧代的零交付，优雅及安全两种活跃认证 CONNECT 都重新建立 TLS 1.3 隧道；安全断开先于调用端清理。TLS 支撑的 101 仍由调用者收尾。证据不涉及身份或票据轮转，也不代签 H2／自适应。[内存基准](../../evidence/wirestack/wirestack-d011-http-memory-rg/functional.txt)通过 H1 16／64 MiB 和两个顺序的 H2 1／10／100 流、100 个 H1 所有者对照及失败收尾。正式性能仍未测。

**RI：UDP 运行时设置。** [独立 Linux 消费](../../evidence/wirestack/wirestack-d011-udp-batch-ri/run.txt)通过两项：IPv4 批次第二个设置前取消，IPv6 在三个位置实测 `ENODEV`。两者均检查内核实际前缀与同 socket 精确数据报。累计 427 条旧断言有运行证据、25 条候选、632 条未映射。

**RJ：H2 首流发布与注销。** [92 项定向结果与独立检视](../../evidence/wirestack/wirestack-d011-h2-regression-rj/run.txt)验证首流在协议接纳后、公开前仍是装配方所有；真实已收的未读 DATA 在交付拒绝及通知注销异常时均按原错误回收。两份既有 H2 断言同源重验；原生严格 H2／自适应配置轮转仍单列待验。

**RK／RL：H2 短前言与真实 TLS 优雅切换。** [RK 基线反例及 93 项通过](../../evidence/wirestack/wirestack-d011-h2-preface-rk/run.txt)核对 DNS／TLS 原停止、通知扣留及投递两种顺序；51 字节／5 次写变为精确 11 字节／1 次写。[RL 严格及自适应两种角色](../../evidence/wirestack/wirestack-d028-h2-graceful-rl/run.txt)使用不同信任根和同一 SNI，在真实 TLS 1.2 旧连接上验证 256 KiB 暂停正文及同 socket 兄弟流，接收 GOAWAY 后才拨 TLS 1.3。对端扣留自己的关闭告警时旧退役仍未完成。旧断言 57 仍为候选：还缺无效候选回滚、旧 drain 的安全撤销、撤销信任和最终账本。累计 427 条完整断言有运行证据，26 条候选，631 条未映射。

**RM：HTTP 请求正文。** [9 项定向及独立复审](../../evidence/wirestack/wirestack-d011-http-body-rm/run.txt)签收空／UTF-8 字节长度和单次认领。快照由调用方建立，42 保留候选；工厂生命周期及文件重放 45–48 未签收。累计 429 条完整断言有运行证据，27 条候选，628 条未映射。

**RN：严格 H2 的 TLS 安全替换。** [三个原生场景](../../evidence/wirestack/wirestack-d028-h2-security-rn/run.txt)均通过，含两项优雅对照。严格实网先拒绝无效 DER 且旧 socket 仍可复用；GOAWAY 后旧代的空读从正常 0 变为 `Closed(0)`，非空也不交付；真实 TCP 已终结时两份回执仍等原调用者释放旧视图。撤掉信任后两次独立握手均无 HTTP 字节；恢复信任后新 TLS 1.3 连接完成。57 仍为候选：原生上下文精确计数和准备成功后被拒的发布没有由本组取证。

**RO：gzip 完整原始语料。** [28 项模块测试与独立 zlib](../../evidence/wirestack/wirestack-d011-gzip-corpus-ro/run.txt)恢复 96 项原始种子夹具（52 个精确输出、44 个拒绝），核对坏树、合法空距离树、空块额度和跨成员历史归零。新增签收 21–25，2–7 同源码重验。累计 434 条完整证据、27 条候选、623 条未映射。

**RP／RQ：实网纳入常规门槛、正文快照。** [RP](../../evidence/wirestack/wirestack-d028-h2-protocol-gate-rp/run.txt)实跑新协议门区块 3/3；缺失、重复回执和未配置对端均拒绝。[RQ](../../evidence/wirestack/wirestack-d030-http-snapshot-rq/run.txt)验证正文自有快照、MultipartPart 副本行为及纯库消费；旧实现泄漏两个替换字节，修复后 18/18。新增签收 42；43–44、119–126 以当前测试重验。累计 435 条完整证据、26 条候选、623 条未映射。整库当前制品与正式性能仍未签收。

**RU：gzip 成员上限与连接归还。** [17 次独立 HTTP/1.1 交换](../../evidence/wirestack/wirestack-d011-gzip-members-ru/run.txt)重放上游双成员的精确线缆字节。默认在第 10 字节后拒绝，失败 socket 不复用；显式 2/60/20 上限在非空读取返回 0 时验证完整性，成功 socket 真实复用。29 从未映射转为候选，仍缺全局解码缓冲记账。累计 435 条完整证据、27 条候选、622 条未映射。

**RV／RW：整合 Daily 与 gzip 截止。** [RV 独立签收](../../evidence/wirestack/wirestack-d011-daily-rv/run.txt)：冻结 502 项输入，1,819 个核心测试、192 个场景、95 行矩阵；196 份原始日志的摘要可核对。[RW](../../evidence/wirestack/wirestack-d011-gzip-deadline-rw/run.txt)在后续仅测试变更上通过 gzip 模块 29/29：截止于首次读取前及部分输出后两种分支都精确 `TimedOut(0)`，并只退役源一次。签收 8；2–7、21–25 重验。累计 436 条完整证据、27 条候选、621 条未映射。RV 不签收独立协议门或安装制品。

**RX：独立协议门全程通过。** [冻结 543 项输入](../../evidence/wirestack/wirestack-d011-protocol-rx/run.txt)，核对 65 份独立对端记录、Unix 内核探针、三项实网 TLS/H2 测试及明确选配的最终链接。本轮与 RV 的 383 项共享输入仅新 gzip 单测不同；不签收之后的 H2 生产变更或安装制品。

**RY／RZ：H2 整池凭据退役。** [D-031](../../DECISIONS.md#d-031h2-整池退役回执包含已接纳的-tls-绑定)明确整池回执不能先于绑定实际归还。[21 项定向及独立复审](../../evidence/wirestack/wirestack-d028-h2-credentials-ry/run.txt)验证空池两种模式、已有 HTTPS 计划与同池明文对照、归还失败保持原异常且不重试；三项新增测试在旧源码均不能通过。释放空间后，[RZ 同源码实网重验 3/3](../../evidence/wirestack/wirestack-d028-h2-native-rz/run.txt)；不代签实际工厂与整池关闭竞态，也不签收 57 的缺失断言。

**SA／SB：H2 帧分次写入、gzip 并发拒绝的所有权。** [SA](../../evidence/wirestack/wirestack-d011-h2-short-writes-sa/run.txt)补齐 472：每次至多 2 字节，最后逐字节保留完整 DATA 帧，调度器 25 项、内部 H2 107 项通过；`H2FRAME` 32 条已逐项绑定。 [SB](../../evidence/wirestack/wirestack-d011-gzip-overlap-sb/run.txt)签收 13：内层读取拒绝不触碰已移交源，外层完整解码并只归还一次，gzip 模块 29/29。累计 438 条完整证据、27 条候选、619 条未映射。

**SC：更新后的 Daily 全程通过。** [独立签收](../../evidence/wirestack/wirestack-d011-daily-sc/run.txt)核对 502 项冻结源、1,824 个核心测试、192 个场景、95 行矩阵。与 RZ 共有源码中仅两个测试文件不同；与此后 SF 生产变更不是同一源码收据。

**SF／SG：H2 候选失败回滚、确切 TLS 凭据所有者。** [SF 红绿对比](../../evidence/wirestack/wirestack-d028-h2-rollback-sf/run.txt)复现两种角色因候选失败而提前断开旧 TLS；修复后均发送 `close_notify`。[SG 独立签收](../../evidence/wirestack/wirestack-d028-h2-owners-sg/run.txt)实测原 Wirestack 指标对应的已部署凭据所有者 2／1／1／0，以及撤销信任后物理槽为零、两次拒绝均无 HTTP 字节。57 签收，仅统计凭据所有者而不推断 `SSL_CTX` 分配数。累计 439 条完整证据、26 条候选、619 条未映射。

**SD：制品门分段证据。** [原调用后续补跑](../../evidence/wirestack/wirestack-d011-packaging-sd/run.txt)在同一冻结输入完成了安装后的选配消费者、纯库和最终链接检查，共核对 142 项制品／锁与 206 条日志。原调用因磁盘不足退出 1，准确续跑五个检查，不颁发完整制品门回执；亦非可复现性双轮。

**SH／SI：真实晚到工厂与当前 Daily 前缀。** [SI 非作者签收](../../evidence/wirestack/wirestack-d028-h2-factory-si/run.txt)补齐 58：Graceful 允许已接纳的旧尝试用旧上下文完成 `none`，SecurityReplacement 返回 `Closed(0)`，旧 TCP 原始 EOF 前零 TLS 字节、零旧工厂调用。两者均复验新凭据不信任的握手和物理槽归零。独立协议门 H2 TLS 阶段 5/5；[SH Daily](../../evidence/wirestack/wirestack-d011-daily-sh/run.txt)通过 1,824 核心、180 场景后，纯托管 pipe 消费构建因空间不足退出 1，无矩阵。累计 440 条完整证据、26 条候选、618 条未映射。

**SK：百轮 TLS 更新、独立 DNS 代次及直接关闭。** [非作者签收](../../evidence/wirestack/wirestack-d028-h2-rapid-sk/run.txt)验证 100 次更新和有效对照后的 102 份实际副本、源密钥关闭后 DNS 不触发 TLS 预检，以及 `client.close()` 直接归还仍在用的最后一份。原生阶段六项均通过；61 签收。累计 441 条完整证据、26 条候选、617 条未映射。

**SL：选配文件下载单次内核解析。** [D-032 同源红绿及回环](../../evidence/wirestack/wirestack-d032-confined-download-sl/run.txt)验证中间／末端链接拒绝、普通嵌套文件精确交付，以及内核不支持／无法确认时保留 errno 且不降级。选配归档仍只有原 11 个符号；不签收调用线程 VFS、上传并发退役或完整 `FILES` 工作包。

**SM／SO：mTLS 身份替换及 H2 启动原错误。** [SM 同夹具红绿](../../evidence/wirestack/wirestack-d028-h2-mtls-sm/run.txt)证明匿名握手被真实对端拒绝，调用方得到 `ClientCertificateRequired` 而非普通 `Closed`；恢复身份时重新认证。 [SO 最终源码](../../evidence/wirestack/wirestack-d028-h2-mtls-so/run.txt)收拢读取侧桥接并独立复验 103 项定向和 7 项原生，签收 63；[17 条受影响的旧映射](../../evidence/wirestack/wirestack-d011-h2-refresh-so/run.txt)同源重跑，原断言未改。累计 442 条完整证据、26 条候选、616 条未映射。

**SR：固定 Daily 门槛完整通过。** [独立复验](../../evidence/wirestack/wirestack-d011-daily-sr/run.txt)核对 507 个冻结输入、1,825 项核心测试、192 个场景、95 项文件矩阵和封存摘要。替代 SH／SJ 的空间不足结果；不代签当前选配文件夹具、真实协议或打包。

**SN：选配上传所有权。** [独立检视、Guarded 红绿与真实 HTTP](../../evidence/wirestack/wirestack-d011-upload-owner-sn/run.txt)通过：写入与发布不会并入同一 staging 句柄，中止等待真实完成，当前原生 ABI 不变。下载与上传的 worker 转换未由此签收；下载接纳与退役按 [D-033](../../DECISIONS.md#d-033描述符相对获取使用既有文件-provider-的普通仲裁)推进。

**SS：指定协议整轮通过。** [独立复核](../../evidence/wirestack/wirestack-d011-protocol-ss/run.txt)绑定 549 个固定输入、3 个原生归档、68 个运行阶段。明文 H2 不链接 TLS；只有明文 WebSocket 显式选择系统 `libcrypto`。与 SR 重合的 383 个输入逐字节一致；该轮早于 ST 的信息响应限额。

**ST：H2 信息响应上限及首部映射。** [独立复核](../../evidence/wirestack/wirestack-d011-h2-heads-st/run.txt)覆盖 423、427、428、539、540；旧实现错误接受第 17 个信息响应，现仅重置该流。同源码 99 项通过。419 的原 `:authority` 拼写与 Host 消隐不等价，尚未映射。累计 447 条完整证据、26 条候选、611 条未映射。

**SU：打包未封存。** [独立新目录的原始输入与失败前缀](../../evidence/wirestack/wirestack-d011-packaging-su/run.txt)在 `oros_tools_example` 写 LLVM 产物时空间耗尽；九个已有独立消费制品不替代生产门槛。

**SV：完整 H2 精确保留 Host 投影。** [D-034 红绿及独立签收](../../evidence/wirestack/wirestack-d034-h2-head-projection-sv/run.txt)通过 117 项，修复 419／422：精确发 `:authority`、不再发普通 Host、拒绝歧义请求和非法 Trailer 声明。五项 ST 映射同源重验；432 的压缩限制归错仍未签收。累计 449 条完整证据、26 条候选、609 条未映射。

**已交付的首版基线：[限定平台首版交接](../oros/first-delivery.md)。** 归档 `11baa5ca…` 对应首版冻结的公开指南和两个描述符接管入口。三门记录：189 项核心测试、184 个场景、95 行矩阵，两轮独立构建的 95 个制品逐项相同；[同轮裁决](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/signoff/attestation.json)与 66 份补证重放，1,079 项通过、原定 20 项不适用。历史包 `1d0cd5a8…` 的[整改签收](../oros/release-signoff.md)按原样保留，不替代新源码。

**试用入口：** [发布接收工具及实测记录](../oros/trial.md)。分别从归档安装纯库和显式 Linux provider，接收同一发布数据；后续优先处理真实接收端的权限、数值表示与测得的瓶颈，而不是扩展 P4。

**历史恢复点（不继承）：** R1 归档 `2b14dc1d…` 的 188 项核心测试和迁移消费保留在[独立交付审查](../oros/delivery-audit.md)；更早 `E-P0-015` 指定 Daily 与两次生产构建的 81 项制品见[发布账本](../oros/release-ledger.md)。两者都不签收当前源码。

## DR-04：网络第二阶段候选（未签收）

基线 `4281dd5` 加 [READY、NOTIFY、DIRECT](../acceptance/TRACEABILITY.md#dr-04网络第二阶段)。
Linux x86_64 GNU、`cjc 1.3.0-alpha.20261225001009`、`-O2`。Direct 流读写只等待一次交付；
Async、文件、半关闭、TCP 控制和终结保留原有句柄语义。独立静态复核通过，通知首发注入与测试清理
问题已复核关闭。Daily 核心 2401/2401、场景 203/203、矩阵 97/97；最终矩阵脚本仅合并写表与计数，
使用独立日志副本重放，结果逐字节一致。未重签 Daily，未运行该候选双轮打包。
仓外 `receipts.sha256` 摘要 `f4c471140e4c6052dfe5edb506f0aecc9f1982c124efce971ab2085c40c8c480`，
绑定 Daily 收据、重放表、测量索引及八项源码。早期混版 SDK 数据、重组前样本与竞争超限轮不用于结论。

独立服务器固定 CPU 12–15、NUMA 0、4 个处理器、256 MB 堆，四个静态消费程序按轮换序、反序执行。
循环前读 32 字节预热，按字节核对内容，计时后检查 EOF。预热一整轮，再保留八轮；轮首尾采样可见
的其他单进程 CPU 增量达到单核 10% 即拒收。首次未凑足样本，重采剔除 1 轮，接收轮最高 7.60%；
窗口内启动并退出的短进程可能漏计。表中为读取循环耗时中位数（ms），末列为逐轮配对比值中位数。

|路径与负载|基线|仅原生|仅托管|两者|两者／基线|
|---|---:|---:|---:|---:|---:|
|Direct 单字节 × 1024|95.643|86.854|89.820|85.131|0.875|
|Direct 单字节 × 1024，共享 30 秒截止|115.612|110.710|114.933|110.137|0.952|
|Direct 1 MiB，64 KiB 目标区|20.661|20.277|21.339|20.052|0.964|
|Async 单字节 × 1024|94.291|87.423|93.944|87.163|0.925|
|Async 单字节 × 1024，共享 30 秒截止|118.306|112.389|117.801|112.680|0.952|
|Async 1 MiB，64 KiB 目标区|21.096|20.219|20.683|20.039|0.939|

无截止的 Direct 单字节负载中，基线范围 83.950–100.417 ms，组合 64.165–88.422 ms，八轮均更快。
未观察到 GC。每轮 1024 次读取前后的已用堆增量中位数由 2,936,400 降至 2,691,016 字节，
按读取次数均摊为 2867.6 和 2627.9 字节／次；不是累计分配量，也不是单个对象大小。
Async 同负载固定原生候选时，增加托管改动的配对比值为 1.021，不能宣称每个切片均提速。
`cloc 2.10`：`engine.cj` 1518→1476，流传输单列 73；`ol_stream.c` 3589→3547，通知单列 78；
`matrix.py` 1536→1529。既有超限仍在，其他未可靠测量的复杂度指标为 `not-run`。
下一步独立复核测量、重跑同源发布三门；不外推 HTTP 或长稳结果。

### 前序仓外实验

[候选设计](IMPLEMENTATION_PLAN.md#p3-01--dr-04网络第二阶段候选设计)基线 `4281dd5`，Linux x86_64 GNU、
Daily `1.3.0-alpha.15`。仓外 READY 与 READY + NOTIFY 各通过 58 个消费场景和 5 个原生探针；
仅以本轮日志重放矩阵，各 37 项通过、60 项未执行。非探针 `-O2` 进程在 loopback 预发数据，
32 次预热、128 次单字节读并核对 EOF。全进程 `poll` 次数按基线、READY、叠加 NOTIFY 排列：
Direct 为 505、344、185，Async 为 506、346、185。仅为单次系统调用计数，不代表耗时或吞吐。
此处数据仅绑定当时的仓外原型，不覆盖 Direct 结果存储或后续通知模块拆分。

## DR-04：网络第一阶段重验

[D-066](../../DECISIONS.md#d-066网络第一阶段优化与原生复制) 的 Linux x86_64 GNU、Daily
`1.3.0-alpha.15` 冻结快照通过三门：核心 2413/2413（含历史 41 项）、场景 203/203、
矩阵 97/97，双轮各 167 项制品一致，集合 8/128 MB 各三项和 JSON 加速器安装消费均通过。
仓外 `release-anchor.json` SHA-256 `67a3021df5b8b70f41bba1681748a2bb51e8695c5606ce7a7450bcfcd89c868a`。
该快照含并行集合及协议改动，不为拆分提交或后续源码背书。下一步按
[实施计划](IMPLEMENTATION_PLAN.md#p3-01--dr-04网络第一阶段)评审已就绪 TCP、Direct 和通知路径；
不改变接纳、停止、精确进度与退役协议。W7 长稳仍未签收。

## 非网络验收收尾

**B3：打包输入已恢复，交付和本地资格回放通过，Y08 未重签。** `defc8f16d1` 加 `compare_java_fixtures.py` 的宏名修正，固定 Daily、`cjProcessorNum=8`，2,143 项核心、199 场景、97 行矩阵通过，146 项制品与锁文件两轮一致。[独立裁决与失败轮次](../oros/non-network-completeness.md#b3-交付复核)及[外部摘要索引](../../evidence/non-network/non-network-defc8f1/external.sha256)。4,055 个旧键已建立候选索引，下一步复核现行 API、替代断言及分组证据，另审新候选正式性能方案。未覆盖后续 D-048/D-049，不扩大 SUPPORT。

`ea48b6a` 生产源码，Linux x86_64 GNU 指定 Daily。[分项裁决](../oros/non-network-completeness.md#非网络增量复核)及[补验回执摘要](../../evidence/non-network/non-network-ea48b6a/supplement.sha256)：B1、B2、B4 指定行为和 E1 只读试用通过。原读写入口遇到只读副本拒绝，三绑定目录能力与标准库逐次对照通过，无须扩展文件 API。原索引的 `install-inputs.sha256` 仅用于当时 JSON 组装，工具断言另按 `scoped.sha256` 和 `tools-final.log` 绑定。

## JSON 集成

[D-035](../../DECISIONS.md#d-035json-使用-oros-的命名和基础能力) 统一类型化入口与同版生成代码命名；内存流、tape 定宽读取和 Path／Pointer 整数解析分别复用 Oros 基础包。字符串列表快速读取报告出错元素的下标；嵌套 codec 的重复键断言核对解码后字段名和 RFC 6901 转义。指定 Daily 复跑核心 JSON／序列化 609 项、完整 codec 消费模块 156 项和独立流示例，均通过。

同版命名切换的上一轮定向验证中，JSON 选配重定位门、六个安装消费入口、3,074 项标准有效性结果和四项预期词汇表裁决通过；旧名编译拒绝，固定上游两种内存流的八个文档用例通过。未重签完整 Daily、发布复现或正式性能；历史准入校验在合入基线上已有原始源码摘要不符，原账本及冻结证据保持不变。

**Y06-PATH，切片整数诊断。** 切片分段保留原始字节区间，非法首项、终点和步长分别指向对应整数，而非共同指向选择器起点；过滤子查询覆盖 UTF-8 前缀，合法省略项和负步长保持不变。已静态复核，指定 Daily 校验文件返回 HTTP 418，模块回归待跑。

## yjson 独立恢复点

**Y01，来源与设计。** [固定双树、三份清单及许可](../oros/yjson-intake.md)，规范义务见 [TRACEABILITY](../acceptance/TRACEABILITY.md#yjson-并入义务)。Oros 对照取冻结时的 `9232f16cf401bc8e44b67ded1104345f3ddf8038` 工作树字节（754 项，含当时的非忽略工作树内容），[清单](../../evidence/yjson/yjson-y01/oros-baseline.tsv) SHA-256 `b87dac92c51ad937c84e848389a5c89b1e7a962d8a917281573de77e0ccce75c`，并非首版二进制。指定 Daily `1.3.0-alpha.20261126001016` 已选定；未把源码核对计为产品运行。

**Y01 准入结果。** 两个固定 checkout 的提交、树和宏配对一致；重新生成公开快照得到 1,128 行。带三个逐件校验语料归档及纯离线两种验证均通过，账本含 2,171 个文件、1 个 gitlink、4,055 条上游断言输入、58 条 Oros 义务。独立复审指出的间接宏依赖、许可固定、历史日志误用、分后端向量、数值诊断先后和借用流刷新差异已进清单及契约；准入数据本身不算产品运行。

**Y02–Y04，定向验证。** 指定 Daily 的 `json-stream`、`tools` 和 `TERM-JSON` 消费已实跑；纯库与 Linux 试用程序各对账历史归档三项实际中位数，均接受等值拼写、拒绝重算摘要后被篡改的值。独立复审补测数组分隔符优先级、解码重复策略、EOF 探测异常身份、binary64 单次舍入和极端 Decimal 预算。当前 [数值与流证据](../../evidence/yjson/yjson-number-and-stream/events.tsv) 含 4,594 例独立十进制 oracle 与 48 条逐项 Oros 结果。

**Y05–Y07，分制品验证。** JSON V1／`@Json` 和格式中立 `@DeriveValue` 分别实跑；另有 15 项预期编译拒绝、4 个精确文档输出、[6 个上游发布消费回放](../../evidence/yjson/yjson-external-replay/events.log)。纯算法 75 项；最新预检源码的固定语料 [Pure 2,741 项](../../evidence/yjson/yjson-standards/pure.tsv) 与 [IDN 333 项](../../evidence/yjson/yjson-standards/formats.tsv) 逐条通过。宏、算法、Custom、yyjson、加速和格式插件均已从搬迁后的制品消费；5 个选配仅安装自身与所需依赖。[C 原生检查](../../evidence/yjson/yjson-native-audit/results.log) 有 ASan／UBSan／泄漏及 10,000 例定种差分；[libFuzzer](../../evidence/yjson/yjson-native-audit/libfuzzer-summary.log) 另跑 20,000 例。[生产 archive 与 DSO](../../evidence/yjson/yjson-native-audit/production-colink.log) 分别与 yyjson 0.11.1 同进程实跑。

**Y08，门槛分开记录。** [独立复审版](../../evidence/yjson/yjson-three-gates-reviewed/results.log) 与[无分配数字预检版](../../evidence/yjson/yjson-three-gates-preflight/results.log) 分别通过同源码三门。后者有 1,175 项核心单测、184 个场景、95 项矩阵；两轮打包的 142 项制品逐件一致，含 29 项 JSON 制品。生产快照分别保留根模块的输出，实际搬迁的输入与执行文件会被摘要绑定；替换这两类数据的负例均被拒绝。

**直接舍入版 Daily。** [首轮](../../evidence/yjson/yjson-precision-daily/results.log)的 1,176 项核心单测均通过，但 `process-wait-fence` 报 `ProcessWaitError`（Linux `ECHILD`），两项进程矩阵失败，未签发收据。停止并行构建后用原冻结源码[复跑](../../evidence/yjson/yjson-precision-daily/repeat-results.log)：184 个场景、95 项矩阵均通过，且与两轮打包的源绑定、工具链及日志独立核对通过。进程场景的首轮失败仍保留；重跑不证明该故障已修复。此轮 JSON 浮点另有 [`Float32` 中点、最小次正规数和溢出证据](../../evidence/yjson/yjson-float-width/events.log)。

**直接舍入版独立打包。** 同一源码的[两轮打包](../../evidence/yjson/yjson-precision-packaging/results.log)均通过：142 项制品逐件一致，含 29 项 JSON 制品；使用第一轮安装包的 [6 个上游消费回放](../../evidence/yjson/yjson-precision-packaging/consumers.log)及[双版本 archive／DSO 同进程验证](../../evidence/yjson/yjson-precision-packaging/colink.log)均通过。

**Y08 资格输入补齐。** [七个程序入口和 333 个 Doc IR 契约](../../evidence/yjson/yjson-qualification-inputs/)、[十三个仓颉基准输入](../../evidence/yjson/yjson-qualification-cangjie-benches/)、[四个 Java 对照输入](../../evidence/yjson/yjson-qualified-java/)与[四个外部基准输入](../../evidence/yjson/yjson-qualification-external/)已绑定同批安装制品和各自的验证结果。[断言账本](../oros/yjson-assertions.tsv)共 4,055 条通过、0 条未运行。七库当前实跑范围是正确性预检，不是 11 轮正式计时；历史原始报告仅用于验证报告汇总器。

**Y08 性能归因，仍未签收。** [11 对绑核进程与单变量对照](../../evidence/yjson/yjson-perf-attribution/control-summary.tsv)显示：共享语义 reader 用于内存预检后，Typed 的退休指令数为基线 2.49–3.83 倍；仅在诊断副本移除预检后是 0.75–0.86 倍。DOM 移除预检后仍是基线 1.88–2.97 倍；可变树构造从专门的内存 cursor 改走 `JsonDirectReader`，诊断采样中仍可见运行时方法解析与类型检查开销。此对照不允许生产绕过预检。

**整数分配已定位。** [`ScannedNumber.MachineInteger` 的分配调用点](../../evidence/yjson/yjson-perf-attribution/integer-boxing.tsv)实测 1,792 次、每次 24 字节，恰为每个普通整数一个临时枚举对象；最终 `RawArray<Value>` [元素宽度](../../evidence/yjson/yjson-perf-attribution/value-layout.tsv)仍为 8 字节。这个新分配约为每份 4,096 整数文档 96 KiB（毛额，与[无 GC 的净堆增长](../../evidence/yjson/yjson-numeric-perf/allocations-summary.tsv)分开计）；不是数字字符串或大数对象。下一步：消除整数扫描的装箱结果，为同一文法的内存校验和 DOM 路径减少动态派发，再用原始阈值复验。计时 CV 仍超过 5%；Wirestack 和首版历史签收范围不变。

**Y08，去装箱与内存路径复验（未签收）。** 普通整数扫描改为值类型；内存预检与 DOM 共用具体 cursor 和结构遍历，生产仍在构建 DOM 前执行完整语法与预算预检。独立复审核对了输入边界、重复键的路径和位置、分片与原读取异常的身份。指定 Daily 跑过 [600 项 JSON／序列化测试、`json-stream` 和 4,594 个数值 oracle](../../evidence/yjson/yjson-cursor-regression/counts.log)；C 侧 [ASan／UBSan、10,000 例定种差分和 20,000 例 libFuzzer](../../evidence/yjson/yjson-cursor-regression/native-results.log)通过。

**Y08，当前性能门。** 两份 4,096 整数文档的内存／流解析 [无 GC 堆增长](../../evidence/yjson/yjson-cursor-regression/integer-allocation.tsv)均为 **274,432 字节／文档**，与冻结的 Oros 整数基线一致。[Typed／DOM 硬件计数诊断](../../evidence/yjson/yjson-cursor-regression/typed-dom-instructions-summary.tsv)相对固定的 yjson 基线仍分别为 **1.42–1.59×／1.57–1.76×**。[生产和基准输入核对](../../evidence/yjson/yjson-cursor-regression/perf-source-binding.tsv)只发现两个测试文件有差异。11 对、每进程 96 次的诊断样本分别保留 [Value](../../evidence/yjson/yjson-cursor-regression/value-summary.tsv)、[Typed／DOM](../../evidence/yjson/yjson-cursor-regression/typed-dom-summary.tsv)、[Native](../../evidence/yjson/yjson-cursor-regression/native-summary.tsv)和[仅候选方的混合精确数字](../../evidence/yjson/yjson-cursor-regression/value-exact-summary.tsv)；所有行的 CV 超过 5%，不替代默认每进程 48 次的正式队列。正式阈值不变：候选／基线 ≤1.05，双方 CV ≤5%。Wirestack 和首版支持范围不变。

默认每进程 48 次、11 对的正式队列亦已保留：[Value](../../evidence/yjson/yjson-cursor-regression/formal48-value-summary.tsv)、[Typed／DOM](../../evidence/yjson/yjson-cursor-regression/formal48-typed-dom-summary.tsv)、[Native](../../evidence/yjson/yjson-cursor-regression/formal48-native-summary.tsv)、[候选方精确数字](../../evidence/yjson/yjson-cursor-regression/formal48-value-exact-summary.tsv)。所有行仍超出 5% CV；Typed 解析中位数是基线的 1.27–1.35×，DOM 解析是 1.30–1.53×，不能判为无回退。

**Y08，当前 Daily。** [本轮锚定收据](../../evidence/yjson/yjson-cursor-regression/daily.log)绑定去装箱版源码：1,204 项核心单测、184 个场景和 95 项矩阵通过。[596 个核心断言输入](../../evidence/yjson/yjson-cursor-regression/core-assertions.tsv)逐项匹配本轮执行事件。两条收据程序从同批 Oros 源码重新构建，旧归档仅作固定数据输入；[可执行文件与四项结果](../../evidence/yjson/yjson-cursor-regression/receipt-current.log)分别绑定。剩余开销的 [CPU 叶采样](../../evidence/yjson/yjson-cursor-regression/typed-dom-hotspots.tsv)集中在整数窗口、结构遍历和空白扫描；采样不替代签收计时。

**Y08，打包和选配复核。** [分次结果](../../evidence/yjson/yjson-cursor-regression/qualification-followups.tsv)：第一轮打包已锚定 142 项制品，其中 29 项为 JSON 选配；第二轮在 `oros_linux` 编译阶段报找不到 `oros.process`，两轮源码清单相同，第二轮未签发回执，未执行导出消费回放。新目标目录串行编译 `examples/process` 并运行成功，只作编译顺序诊断，不替代第二轮打包。[选配原队列](../../evidence/yjson/yjson-cursor-regression/optional-cases.tsv)保留 294 条通过和 1 条超时；该项用同一二进制、夹具和 30 秒时限在无构建作业时单跑通过（12.26 秒）。

`-j1` 的定向构建通过，但完整打包重跑仍先编译 `oros_linux`，未签发回执。指定 `cjc --scan-dependency` 的默认图和禁用图均无 `oros.process`，显式启用图才有该边。打包脚本现只对启用进程后端的消费构建补齐扫描用 CFG；真实编译仍读取消费清单，默认关闭路径不变。

**Y08，同源码三门与导出回放通过。** [新锚点](../../evidence/yjson/yjson-cursor-regression/scan-cfg-release.tsv)绑定 Daily 184 个场景、95 项矩阵与两次逐件一致的独立打包：142 项制品中含 29 项 JSON 选配。首次导出误判固定 PSL 上游的 IANA 公共 URL；只对通过已审核摘要的两份 PSL 原字节限定例外，原有本机路径拦截与篡改拒绝自测均通过。[归档摘要](../../evidence/yjson/yjson-cursor-regression/export-sha256.tsv)绑定 377 个成员；实际搬迁运行 `json-stream`，核对加载的归档 `liboros.so`。[回放逐项证据](../../evidence/yjson/yjson-cursor-regression/exported-replay-summary.tsv)记录 6 个发布消费、双版本 archive／DSO 同链接、7 个程序、3,074 个标准向量、333 个 Doc IR 例子、13 个固定基准输入、Java 对照及七库正确性预检。[58 条 Oros 义务](../../evidence/yjson/yjson-cursor-regression/current-oros-obligations.tsv)逐项绑定执行记录。七库预检和打包通过均不替代 Y08 性能门。

[39 条资格输入](../../evidence/yjson/yjson-cursor-regression/qualified-inputs-current.tsv)逐条记录上游摘要和证据类型：36 条关联该归档回放；Java 启动器、历史报告汇总器和 cjfast 启动器是各自的工具校验，不表述为归档回放或正式计时。

共享的 process-only 扫描脚本已纳入[下一份同源三门锚点](../../evidence/yjson/yjson-cursor-regression/shared-process-release.tsv)：Daily 184 场景、95 项矩阵，两次独立打包的 142 项制品一致。[从新解包目录](../../evidence/yjson/yjson-cursor-regression/shared-process-export.tsv)按 README 构建并运行 `PASS linux-process`；归档的标准向量和 Doc IR 通过，后续基准输入编译在 120 秒超时，回放不算全绿。该锚点早于整数数组预检优化。

**Y08，整数数组预检优化后仍未签收。** 完整预检及原预算保留：无活动值预算的内存数组可连续验证完整整数项；遇到未证实的项回到原遍历。整数幅度在第 19 位才需要检查溢出。[固定工作量计数](../../evidence/yjson/yjson-cursor-regression/window-instructions.tsv)相对上游：Typed 解析 0.99–1.04×，DOM 1.04–1.29×；小整数 DOM 仍在结构遍历、整数窗口和空白／可用性检查消耗指令。Native `yyjson` 为 1.08–1.10×；相同零标志下 Oros `LastWins` 先走独立验证，上游将验证融合进源字面回放。这是指令诊断，不替代计时。两份文档的 [无 GC 堆增长](../../evidence/yjson/yjson-cursor-regression/window-allocation.tsv)仍与基线一致。

同一版本按原 11 对／每进程 48 次重跑：[Value](../../evidence/yjson/yjson-cursor-regression/window-formal48-value-summary.tsv)、[Typed／DOM](../../evidence/yjson/yjson-cursor-regression/window-formal48-typed-dom-summary.tsv)、[Native](../../evidence/yjson/yjson-cursor-regression/window-formal48-native-summary.tsv)、[候选方精确数字](../../evidence/yjson/yjson-cursor-regression/window-formal48-exact-summary.tsv) 的 22 行均超出 5% CV。中位数只作诊断：Typed 解析 0.85–1.00×，小整数 DOM 1.45×，`yyjson` 1.09–1.10×；不签无回退。发布和 Wirestack 支持范围不变。

[51 条重绑义务](../../evidence/yjson/yjson-window-witnesses/witnesses.tsv)用新版 `json-stream`、`tools` 和搬迁后的动态制品回放；本轮指定 Daily 的 600 项 JSON／序列化测试、4,594 条数字 oracle、两项示例与完整输入账本检查通过。归档的流程示例现携带与打包共用的 process-only 扫描脚本。优化后的[首次 Daily 全门](../../evidence/yjson/yjson-cursor-regression/window-daily-attempt1.tsv)未签发收据：M25 对端 ack 出现在扣留标记之前，NET-UDP 的 `net-final-hint` 等待 Latch 超时；保留两项失败，不修改无关路径与门槛。上面的三门与归档是前一版结果，不用于签收本版。

[同源码重试](../../evidence/yjson/yjson-cursor-regression/window-release-retry.tsv)通过 Daily 184 个场景、95 项矩阵和两次独立打包；142 项制品逐项一致，其中 JSON 选配 29 项。首次失败记录保留。[优化版归档](../../evidence/yjson/yjson-cursor-regression/window-export.tsv)的新解包目录运行了 README 进程示例并加载归档自身的 combined `liboros.so`；[10 类回放](../../evidence/yjson/yjson-cursor-regression/window-exported-replays.tsv)通过。[39 条资格输入](../../evidence/yjson/yjson-cursor-regression/window-qualified-inputs.tsv)中 36 条关联此归档，另 3 条为固定工具输入校验。七库仍只通过正确性预检。

发布构建结束后的原协议复测：[Typed／DOM](../../evidence/yjson/yjson-cursor-regression/window-after-release-typed-dom-summary.tsv)和 [Native](../../evidence/yjson/yjson-cursor-regression/window-after-release-native-summary.tsv)各有一条达标，另有 17 条对照或候选行超出 CV，2 条仅候选精确数字稳定。Native `yyjson` 端点数组确认回退：**1.075×，CV 0.94%／1.47%**。同一发布库、相同无重复数据，关闭额外验证遍历的 [Reject 策略对照](../../evidence/yjson/yjson-cursor-regression/window-yyjson-policy-control.tsv)少用 5.7%–12.0% 指令；对照不替换 LastWins 的验收口径。Y08 仍未签收。

随后只缩减工作量，不改策略：`yyjson` 的原独立验证遍历只递归进入容器，标量仍做同一深度检查与计数；[LastWins 同策略对照](../../evidence/yjson/yjson-cursor-regression/native-array-validation-probe.tsv)少用 8.3%–11.4% 指令，混合节点、深度边界与 `Reject | Separate` 嵌套重复键通过 [ASan／UBSan 和定种 fuzz](../../evidence/yjson/yjson-native-array-validation/witnesses.tsv)。[匹配打包编译器](../../evidence/yjson/yjson-cursor-regression/native-matched-context.tsv)后重链，未动的 custom／primitives 归档与上一版逐字节一致；[原协议 Native 复测](../../evidence/yjson/yjson-cursor-regression/native-matched-formal48-summary.tsv)的端点 `yyjson` 降为 **0.885×**，小整数 `yyjson` 仍超 CV。编译器不一致的样本另存，不作产品判定。

DOM 同时合并字节前瞻和 EOF 检查、移除遍历中的重复空白检查，[固定工作量](../../evidence/yjson/yjson-cursor-regression/dom-dispatch-probe.tsv)较上一版少用 5.8%–8.2% 指令；[计时](../../evidence/yjson/yjson-cursor-regression/dom-dispatch-formal48-summary.tsv)的小整数 DOM 中位数为 1.061×，CV 未达标。[最新版无 GC 堆增长](../../evidence/yjson/yjson-cursor-regression/dom-dispatch-allocation.tsv)仍为 274,432 字节／4,096 整数文档。两处改动经独立代码复核，600 项 JSON／序列化、两项示例和 4,594 条 oracle 通过。

[最新版同源码三门](../../evidence/yjson/yjson-cursor-regression/native-dom-release.tsv)通过：Daily 184 场景、95 项矩阵，两次独立打包的 142 项制品一致。三个 Native 静态库与计时输入逐字节一致，DOM／Value 的游标源码匹配同一锚点。[新归档 `3ab24bc8…`](../../evidence/yjson/yjson-cursor-regression/native-dom-export.tsv)通过从新解包目录的 [10 类回放](../../evidence/yjson/yjson-cursor-regression/native-dom-exported-replays.tsv)。用同源源码和归档原生库重建两条收据接收路径，[4 项等值及篡改拒绝](../../evidence/yjson/yjson-cursor-regression/receipt-native-dom.tsv)均通过，旧归档仅作固定数据。[39 条输入](../../evidence/yjson/yjson-cursor-regression/native-dom-qualified-inputs.tsv)中 36 条绑定归档，另 3 条是固定工具输入；其中 [cjfast 启动器](../../evidence/yjson/yjson-cursor-regression/cjfast-launcher-prepare.tsv)已独立实跑干净的准备步骤，七库预检调用的是另行构建的可执行文件，不是该启动器，不计入正式计时。

**工作站计时未通过。** [同源码工作站样本](../../evidence/yjson/yjson-cursor-regression/native-dom-final-timing-receipt.tsv)的 20 条配对中 10 条达标、10 条 CV 超限；[授权运行机首次完整计时](../../evidence/yjson/yjson-cursor-regression/runner-initial-timing.tsv)为 19 条达标和 1 条 CV 超限。两轮均单独保留，不与后续通过轮次拼接。

**Y08 已独立签收，仅限冻结归档 `3ab24bc8…`。** Linux x86_64 GNU、Cangjie Daily `1.3.0-alpha.20261126001016`。[义务清单](../acceptance/TRACEABILITY.md#yjson-并入义务)与[发布锚点](../../evidence/yjson/yjson-cursor-regression/native-dom-release.tsv)对应同一源码。在授权的运行机上绑定单 CPU 和本地 NUMA 内存后，[完整 11 对 × 48 次计时](../../evidence/yjson/yjson-cursor-regression/runner-numa-local-timing.tsv)的 20 项对照全部达标：最高未舍入比值 **1.04951×**、最高 CV **3.63%**；2 项精确数字仅候选，单列。独立复核重算 462 个样本并核对归档绑定。[`pyperf --rigorous`](../../evidence/yjson/yjson-cursor-regression/runner-numa-local-pyperf.tsv)只测外层命令耗时，不用于签收。证据仅覆盖该归档，不签收工作区内其它变更，也不改变历史首版或 Wirestack 的范围。

## P1-04 验收记录

**对象。** `3c81a711c3`，继承立即内存 I/O `8fdb051e04`、Async／Direct 组合层 `026b778807`、D-012 记录 `904a8a0184` 和工厂修复 `230e37632f`。验收配置为 Linux x86_64、Cangjie Daily `1.3.0-alpha.20261126001016`，静态独立消费。固定容量管道是一个读方向和一个写方向并进的托管单向管道，不是 TCP／OS pipe provider。

**判定：已独立签收。** 签收立即内存 Async／Direct 载体、固定容量托管管道、整段工具、缓冲与组合读、严格 UTF-8；不授予 Linux 叶子文件 M1–M36、`P2-03` 原生 TCP／OS pipe、combined 或其他平台资格。本节为 `P1-04` 的历史签收，限 `E-P1-049` 对应源码。

独立工厂复审确认签名、共享时钟、外部负编译和迁移后的待决窗口。整包独立复审将既有缓冲、父停止和终结窗口重新锚定到 `E-P1-048`，将 `readToEnd` 表示上限列为唯一代码阻塞；单独复审通过该修复的算术与变异断言后，整包复审按 `E-P1-049` 接受 `3c81a711c3`。

| 证据组 | 运行与源码锚点 | 观察结果 |
| --- | --- | --- |
| `E-P1-048`（管道工厂签名对齐） | `904a8a0184` 叠加 `230e37632f` 的精确补丁；Linux x86_64，指定 Daily；`sources.sha256` 摘要 `e1ddf8547040a698b2db19acf35ee4de172b0a0d5d1a79da45a5d3b143d65189`。同 core 的纯包消费摘要 `694de5dad0f7954c1e6b13f894572856f2b43fdceec9b2e1d320189868a2ddfa`。 | 串行运行 110 场景、48 矩阵行通过，退出 0。外部 `clock:` 两处分别由旧版本编译成功变为新版本参数诊断；`managed-pipe` 验证系统时钟、过期、EOF 与视图；四个包内管道定向案例通过。`pure-composition`、`managed-pipe` 最终链接不含 Linux provider。首轮同清单的全部 P1-04 目标同样通过，但既有 TCP reset 断言失败、`SR-WRITE` 为 `fail`，保留该轮证据，不归因于管道改动。 |
| `E-P1-049`（`readToEnd` 表示上限与整包签收） | `230e37632f` 仅叠加 `3c81a711c3` 的精确补丁；相同 Daily；源码清单摘要 `e0bd9f7b0ad7e51ceaaf827f87b6dcb6ce54b664dc392a786f214fd71d43b6a0`。同 core 纯包消费摘要 `6a6e5aba257d3537b55a3904be2a1fd9ab577bf8e840d121b690d3fa7df3fe47`。 | 110 场景、48 矩阵行通过，退出 0；把探测分支变异回旧算术会触发 `core-tests.log` 的新断言；修复后通过。`async-tools` 仍通过，两独立消费最终链接无 Linux provider。不宣称实际传输 `Int64.Max` 字节。 |

下表按 `E-P1-049` 的可复建输入判定；先前轮次保留复审、变异和先后窗口的依据，不把更窄的旧观察扩为新资格。

| 义务 ID、来源与工作包 | 实现分支 | 测试与断言 | 证据与判定 |
| --- | --- | --- | --- |
| `ASYNC-PIPE-FACTORY`：Async §7.1、D-012，`P1-04`；容量是唯一工厂参数，两端共享系统时钟 | `pipe.cj` 两工厂各创建一个持有 `SystemClock` 的 `PipeState` | `pipe-factory-clock-negative` 对两模型分别拒绝 `clock:`；`expiredDeadline` 验证共享对象、相互使用 clock 取得的 deadline 及 `TimedOut(0)` 后槽复用 | `E-P1-048`，`pipe-factory-clock.log`、`managed-pipe.log`；旧版本编译通过同一负例 |
| `ASYNC-PIPE-CAPACITY`：Async §7.1，`P1-04`；正数硬容量，无隐式扩容 | `PipeState` 构造固定环，`progressWriteLocked` 限制可接受量 | `capacityValidation` 拒绝 0／-1，`partialRoom` 只把两个可用字节写入 | `E-P1-044`，`managed-pipe.log` |
| `ASYNC-PIPE-SLOT`：Async §7.1，`P1-04`；同方向拒绝而非排队 | `pipe_state.cj` `admitRead`／`admitWrite` 的单槽仲裁 | `temporaryEmptiness` 的第二个读端调用及 `slots` 和 `directPipeBackpressurePreservesPrefixThroughHalfClose` 的写端竞争均为 `Busy(0)` | `E-P1-048`，`managed-pipe.log`、`core-tests.log` |
| `ASYNC-PIPE-BACKPRESSURE`：Async §7.2–7.3，`P1-04`；满时等待并允对端并发读取，不返回零写入 | `progressWriteLocked` 保留占槽请求；`progressReadLocked` 释放环空间并唤醒 | `backpressure` 及 `directPipeBackpressurePreservesPrefixThroughHalfClose` 固定满载，读出 `ab` 才使待决写完成，核对 `cde`／`cdef` | `E-P1-048`，`managed-pipe.log`、`core-tests.log`；此处是一个读与一个写并进，不是双工 socket |
| `ASYNC-PIPE-EOF`：Async §7.2、§7.4，`P1-04`；仅在正常结束且读尽时报 EOF | `progressReadLocked` 区分临时空、读尽和异常 | `temporaryEmptiness`、`blockedReadAcrossClose`、`abnormalEnd` 区分待决、EOF 和 `BrokenPipe(0)`；已正常结束后的 abort 不抹掉队列 | `E-P1-044`，`managed-pipe.log` |
| `ASYNC-PIPE-FLUSH`：Async §7.3，`P1-04`；flush 共用写槽，方向结束时无操作 | `submitFlush`、`progressWriteLocked` | `slots` 和 Direct 背压单测在槽满时观察 `Busy(0)`；`finishedDirection` 收尾后 flush 成功且不再写 | `E-P1-048`，`managed-pipe.log`、`core-tests.log` |
| `ASYNC-PIPE-HALF-CLOSE`：Async §7.4、§8.2，`P1-04`；shutdownWrite 争写槽，不释放资源且保留队列 | `shutdownWrite` 在取得写槽后提交正常结束 | `shutdownSlot`、`normalShutdown` 和 Direct 背压单测分别断言 Busy、写端仍开放及队列读尽 | `E-P1-048`，`managed-pipe.log`、`core-tests.log` |
| `ASYNC-PIPE-CLOSE`：Async §7.4、§8.3，`P1-04`；写端关闭停在途写，不丢已接受数据 | `terminate`、`progressTerminalsLocked` | `closeWhilePending`、`closingRejectsData` 固定满载与待决写；`directPipeCloseStopsBorrowedWriteBeforeNormalEnd` 在 Direct 写槽确定占用时关闭，旧写 `Closed(0)`、对端仅交付 `a` 后 EOF | `E-P1-048`，`managed-pipe.log`、`core-tests.log`；不替代包装器拥有者停机链 |
| `ASYNC-PIPE-VIEW`：Async §5.6、§7.2、§7.4，`P1-04`；对端 abort 不破坏已发布 view | `pipe_state.cj` `progressReadLocked`、`consume`、`progressTerminalsLocked` 分离视图失效和逻辑队列结束 | `examples/pipe` `publishedPeekContent` 断言对端 abort 后视图仍为 `abcd`，失败的正量 consume 报 `BrokenPipe(0)` 且不改视图 | `E-P1-042` 静态消费通过；上述断言不外推到读端自身失效后 |
| `ASYNC-PIPE-ARGUMENT`：Async §1、§5.1，`P1-04`；纯 clock-domain 校验优先于缺少作用域 | `pipe_state.cj` `validateEntry` 先检查参数，再检查 `requireIOScope` | `argumentCheckBeforeScope` 在无作用域时断言 Async read／Direct close 的异常类型与 close 无副作用 | `E-P1-045`，`managed-pipe.log`；旧实现失败，修复通过 |
| `ASYNC-PIPE-DEADLINE`：Async §2.3、§5.1、§7，`P1-04`；已接纳的待决读随宿主时钟到期 | `pipe_state.cj` `StopSession.open` 注册时钟，读槽退休后可重用 | `pendingAsyncPipeReadTimesOut`、`pendingDirectPipeReadTimesOut` 在两个模型先用 `Busy(0)` 证实槽已占用，再推进包内测试时钟；`TimedOut(0)` 保留目的字节且后继读成功 | `E-P1-048`，`core-tests.log` |
| `ASYNC-MEM-STOP`：Async §1、§5.1、§6.3，`P1-04`；入口停止不访问内存，成功提交后晚取消不改结果 | `immediate_io.cj` `ImmediateSlot` 的占槽、接纳检查及内联提交；`contracts.cj` `IOOptions.checkClock` | `async-memory` 断言过期／预取消／作用域停止不改目的区和游标，晚取消不改已提交结果。`memoryQueueRefusesSameSlotUntilRetired` 固定实际队列槽，检查 Async 结果、Direct 和管理成员同步 `Busy(0)`、拒绝无副作用及槽复用 | `E-P1-028`／`E-P1-030`，上述窗口已独立复审；不外推至其他介质实际并发传输 |
| `ASYNC-MEM-MEDIA`：Async §3.8–3.9、§6.3，`P1-04`；内存两模型复用存储算法 | `memory_readers.cj`、`memory_stream_io.cj`、`byte_queue_io.cj` 共用 `BytesReader`、`MemoryStream`、`ByteQueue` 与 `ImmediateSlot`；Direct 不创建 `Operation` | `async-memory` 断言 BytesReader 共享源与重叠读、MemoryStream 写洞及定位、克隆与截断、ByteQueue 连续 peek／跨尾 read／转移及表示空间耗尽 | `E-P1-028`／`E-P1-030`，上述范围已独立复审；MemoryStream 重叠与其余极值路径未单独断言 |
| `ASYNC-PARENT-CLAIM`：Async §2.5，`P1-04`；父停止先胜时不得让后代权威先 claim | `composition.cj` `InheritedStopOffer` 在父快照公开前将原因送到 `engine.cj` `offerInheritedStop`；退役摘除包括已加入的父层 | `src/core/src/io/composition_test.cj` `composedStopWinsClaimBeforeParentNotification` 固定回调阻塞，覆盖原祖先、委托前 join、委托后 join 和仅 no-drain 四路；Linux `async-composition` 单独核对无 syscall、目的区和游标不变 | `E-P1-033` 定向断言通过；独立复审确认修复。回退祖先 fast offer 的隔离变异使 claim 测试在运行断言处失败。原生探针本身未固定通知延迟，不外推其窗口。 |
| `ASYNC-COMPOSE-COPY`：Async §4.2–4.3、§4.5，`P1-04`；精确 I/O 与 copy 的已读、已写和独立 pending | `async_tools.cj` 精确读写工具与 `runToolCopy` 在提交前检查父停止，失败只计算实计量 | `async-tools` 的 `toolParity` 验证两模型 readExact/writeAll 字节；双模型 copy 入口不调用端点，取消先于写时 pending `ab`、独立于调用方缓冲。Linux `AfterIO` 断言短写 pending `yz`、全量 pending 为空 | `E-P1-049`，`async-tools.log`、`async-composition.log` |
| `ASYNC-COPY-LIMIT`：Async §4.7，`P1-04`；进度空间耗尽时禁止多读探测 | `async_tools.cj` `copyReadTarget` 在读前缩小请求；无表示空间时返回 `LimitExceeded` | `copyReservesOnlyRepresentableProgressBeforeReading` 断言 `Int64.Max - 1` 只借用一字节，达到上限时报告精确累计量且 pending 为空 | `E-P1-049`，`core-tests.log`；验证数值仲裁，不宣称实传 `Int64.Max` 字节 |
| `ASYNC-READ-TO-END`：Async §4.4、§4.7，`P1-04`；探测至多一字节且必须可计数 | `async_tools.cj` `readToEndRequestSize` 在下层 read 前约束请求；`runToolReadToEnd` 在 EOF 转移 `ByteBuffer` | `toolReadToEndLimits`：限额 3 正确计入第四字节，保留第五字节，零限额可探测；`readToEndDoesNotRequestUnrepresentableProbe`：`Int64.Max - 1` 只请求一字节，上限拒绝并保留累计量 | `E-P1-049`，`async-tools.log`、`core-tests.log`；旧算术变异触发新断言 |
| `ASYNC-REMAINING`：Async §4.6，`P1-04`；计算剩余长度不改变游标 | `async_tools.cj` `runToolRemaining` 查询 length 与 position，钳位到 0 | `toolRemaining` 核对 Async 剩余 2、Direct 剩余 3，越尾位置 9 时返回 0 且位置仍为 9 | `E-P1-049`，`async-tools.log` |
| `ASYNC-WRAP-CACHE`：Async §5.1、§6.4–6.6，`P1-04`；缓存前 deadline，预读错误、逻辑位置与缓冲退役 | `async_buffered_reader.cj` 原子提取 `E`；`async_buffered_writer.cj` 状态由 seek／drain／dirty 逻辑维护；`async_reader_combinators.cj` 按实际交付扣限额 | `async-buffers`：缓存可用时过期不消费；入口取消不吞待报 `E`；下层已成功定位则晚取消不改结果且不复用旧缓存；失败 flush 不委托 seek、后续 close 重试一次；定位后的小写复用缓存。`async-tools`：Chain 只在正常 EOF 跳转，Limited 的短读与部分失败不超限 | `E-P1-039`／`E-P1-040` 通过；未强制父停止恰好发生在提交 `E` 与返回结果之间 |
| `ASYNC-PARENT-CLOSE`：Async §2.5、§8.3–8.7，`P1-04`；拥有关系、终结升级、必要释放及原因 | `composite_resource.cj` 合并收尾结果；`composition.cj` `escalate`；`pipe_state.cj` 在共享终结仲裁采样拥有者 | Async／Direct 子 close 入口升级对端见 `BrokenPipe(0)`、加入不改首次期限、程序错误保留先观察对象；core 分别断言拥有者携带 `TimedOut(0)`、两个子句柄实际是同一失败 Operation 时只记一次；`async-buffers` 断言 Direct 禁止重排空、借用写者 flush 后仍可用 | `E-P1-039`／`E-P1-040` 通过；Direct 入口夹具无在途调用方缓冲，模拟活动槽的单测不外推为借用存储退役证据 |
| `ASYNC-TEXT`：Async §3.12、§6.7–6.10，`P1-04`；严格 UTF-8、精确文本进度和粘性 EOF | `async_utf8.cj` `Utf8Decoder`、迭代器共享读槽；`async_utf8_writer.cj` `TextFault` 使用仲裁后的失败 | `async-text`：跨真实 pipe 多字节／CRLF、超限入参不消费、正常 EOF 不重活、零消费停止可重试、最后 LF 已接受仍报 `Cancelled(3)` 且 `Faulted(0)` 保留原错误；父取消先于下层 `Other(0)` 时不污染后续写入 | `E-P1-038` 窗口通过；不外推其他迟到错误的并发组合 |

## 历史证据

| 证据组 | 运行与源码锚点 | 观察结果 |
| --- | --- | --- |
| `E-P1-001`（历史） | `bash scripts/validate.sh <new-evidence-dir>`；Linux x86_64，Cangjie Daily `1.3.0-alpha.20261126001016`。`sources.sha256` 的 SHA-256 为 `9806075bb9c310a96d5f7f130f194fcace8e875008b3a3a901e6dfdcb47a79e4`。 | 51 项脚本检查通过，矩阵 35 项 `pass`、M23 `partial`。 |
| `E-P1-002`（历史） | 同命令、平台及 SDK；POSIX pthread／loopback 原型。25 项的 `sources.sha256` 清单摘要为 `3172a0dbb1743bc61833db4b6c64989862bb07b30d3984465523d83950a812a0`。 | 55 项通过，矩阵 35 项 `pass`、M23 `partial`；M34 有两次实际迁移。已核对原日志，工作树与 8 项源码摘要不匹配。 |
| `E-P1-003`（工作树基线） | 同命令、平台及 SDK；`sources.sha256` 清单摘要为 `4b889095f70c2d6f50974caf09fa79de9ab82ef770dda5f7bb0a1778d2ec6e36`。 | 55 项通过、`nm-m6-notify` 失败，退出 `1`。矩阵 35 项 `pass`，M6 `fail`；M23、M25、M29 的新断言在该版本实跑通过。 |
| `E-P0-001`（正常构建验收） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；同 Daily／平台。源码清单摘要 `d5e92a1e009a27b0b0289b5ccda2f739127564db9c7074743b40fef621edd0c2`；制品清单摘要 `a8733c4406abf9356098d4c24b162f33c39bb3fa1542c1bc1a947bc94d0af612`。 | 独立核对 17 项源码、5 项制品；纯库及正常 Linux 示例实跑，空 archive 目录拒绝构建。通过 `P0-01` 工程化范围。 |
| `E-P1-004`（M6 首轮修复） | 同指定 Daily；`sources.sha256` 清单摘要 `d3753213c6dbad5b50c5f585947ad772305a1133585db0b2193d3ffda1a95c26`。 | 56 项检查、36 项矩阵 `pass`，退出 `0`。红测在固定窗口重现 `Other(0)`；修复后 `Closed(0)`。代码检视发现该夹具仍可能被上一轮 drain 抢先，下一证据组已加栅栏。 |
| `E-P0-002`（含字节视图） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；同 Daily／平台。源码清单摘要 `7d2216e115d2d0f6b718a80bc11fa978eed1149a1a06f6d5ab65b0c3cccd395b`；制品清单摘要 `2aea2955c42c32e440ea161f362de2869387a07c5a8137abfec97b46881e88b0`。 | `PASS bytes`、`PASS pure-io`、`PASS linux-file`；bytes-only 最终只链接 Oros 的 `oros.bytes`，缺 archive 的 Linux 构建仍精确拒绝。 |
| `E-P0-003`（大重叠复制） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；同上。源码清单摘要 `79a4279d5804585ce307a55f9524ac3ce347325f4899ecf888dda51064a3aa64`；制品摘要 `38943bcd4c6bf03c775457365a7a2c763d2fee5fc533db67e01ebc2e645fe004`。 | `PASS bytes-large-overlap` 在 `cjHeapSize=8gb` 预算内跨越 `0x7FFFFFF8` 复制分块（拷贝 `0x7FFFFFFC` 字节）。直接 `Array.copyTo` 对照记录到边界字节被覆盖，旧委托路径因此不合 memmove；中间实现（错误阈值）的失败日志仅作修复过程证据。另有 bytes、pure-io、linux-file 与缺 archive 拒绝检查。 |
| `E-P1-008`（时钟域切迁移） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `2c23d22cd3c549ebff8182b7d67d244508a4caebab5eee3f72bebb328c35ae08`，制品 `3b3ecf9da53e3555307721dbbac1724cf865277dda1b14b380fd6d50670c59c0`；另有 `bash scripts/validate.sh` 全量轮次，摘要 `af1c5f8363b833966bd5336950f68c1a0fb48f2922a86de6e9643e170d9253fb`。 | `PASS time`：跨域比较/相减/系统时钟调度拒绝，同域序与 Duration 运算，手动时钟同时驱动 `now` 与到期；57 场景、36 矩阵行 `pass`，说明 `IOOptions.deadline` 改型未破坏 provider 路径。 |
| `E-P0-004`（字节存储） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `5bddaecada9779fcd4eb1a191fc1650bf2ee5ecbb9fd975f74b1371e58c6c6bb`，制品 `ad03fc2cf8808203b814623f8bdd3086c30ad4ec4dedd26c127272ca5b322a2f`。 | `PASS bytes` 覆盖增长、前缀复用、清理保留容量、旧视图跨增长仍可读、别名源在压缩与真正重分配两条路径、`Int64` 极值偏移报范围错误、字典序与前后缀、含起点搜索；该 bytes-only 消费方的最终链接无 provider 符号。评审发现的三个缺陷已修复并复审。 |
| `E-P0-005`（纯路径） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `aad70ac45385699f38778866064689ef8cfa778bdf3d6486426d8075eef646dc`，制品 `46afec1a1d42d3478e3c6c1a96e6ac3c14a10ec55bba180ba85553be616f23b5`。 | `PASS path` 覆盖 22 行词法矩阵（根、空、点、`..`、多重分隔、尾部斜杠、`\` 与盘符为普通字符、Unicode）、11 行 join、NUL 拒绝与按拼写等值；path-only 消费方最终链接无 provider。 |
| `E-P0-006`（并发与纯文本） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `be9abc3e7320c1254c03983b4e715309e0a6af6e55fb76b0b8c90a565934ae50`，制品 `e2edd8cfd6d09b450fdee246f5831e260625bbe58ebff6f39bd61ece11a0e9f2`。 | 八项 `PASS`：bytes、bytes-large-overlap、time、path、concurrent、text、pure-io、linux-file。并发断言用非阻塞 `tryAcquire`／`trySend` 判定容量，不靠时间窗；文本断言覆盖按码点切片、字节偏移、转义往返与非法转义。评审指出的 `Permit` 并发双关闭、`sliceRunes` 端点溢出与 `isTrimmed` 漏垂直制表/换页均已修；修复后的实现由 `E-P0-007` 重建并实跑。 |
| `E-P0-007`（`oros.io` 并入纯模块） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `1570d34201e16207c6ddbd2b7ff6fba1b724fefc41f957fa57d045cfa3a6ca3f`，制品 `e81cb7bc3116cccbf9fc333e86c7db68d2ca418ff070d9e22bea12bc2ef4d3f3`；Daily 摘要 `2c0aaf205c9052607a507309c1792581dd1fc66bef8827326a896a76f78f0cc3`。 | 八项 `PASS`，`oros_io`→`oros.io` 与 `oros_concurrent`→`oros.concurrent` 迁移后 57 场景、36 矩阵行仍 `pass`；负编译夹具改为 `import oros.io.*` 后仍命中三个预期诊断。 |
| `E-P1-011`（内存介质全集） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `dec83c38ed971f245b20a9a06da7973c79e7ec1a0b97996dd42e8fe580ce7cb3`，制品 `005547cfeaa7277c91376ed4f79cc5cebb68adcb9186d1b5f4226af72e0a8ff0`；Daily 摘要 `444f227011cdafa78a470140531fe25cde0503819cdff328797cb06d30991166`。 | 九项 `PASS`。`PASS sync` 新增：`BytesReader` 共享别名与独立游标、越尾 EOF；`ByteQueue` 的环形回绕与 `peek` 只给连续段；`MemoryStream` 的 `capacity`／`ensureCapacity`／`clone`／`takeBytes`；`peek` 在超出后备容量时返回空视图；`readToEnd` 在追加前判定越限。 |
| `E-P1-012`（严格 UTF-8 文本层） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `90d397208113871885592fc58bffb310ad39d5ce7a35dac169cf1c3044e5608a`，制品 `9a9e2225ce69eb9c2bcad38ef238df4ad46fd19de93e51423a3e7335d6993727`。 | 九项 `PASS`。`PASS sync` 新增：多字节 rune 与三种行结束符、裸 CR 不吞下一字符、`readUntil` 的保留／丢弃分隔符、按 rune 计数限额（`LimitExceeded(6)`）、`InvalidData` 后转 `Faulted(0)`、负上限不污染状态、`lines` 不虚构尾空行、`Utf8Writer` 的字节序列与 `writeLine`。 |
| `E-P1-005`（迁移与原生故障拒绝） | 同命令、平台及 SDK；`sources.sha256` 清单摘要 `d836fadd012fe3576abea11655fa06d557fb8a8e28f868908a718ea79716fc4b`。 | 56 项检查、36 项矩阵 `pass`，退出 `0`。M6 在上一条完成的空队列检查后固定硬故障；原读真实完成，拒绝的读零 native 副作用。`budget-negative` 仍命中三个预期诊断。此轮没有 managed 停接纳断言。 |
| `E-P1-013`（`oros.testing`） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `f1c8660a706ce739bec6c2da3b4af5db2cf1456853836a7c4cdf1dea9426f336`，制品 `8432a42a79970deefcd802ab29f8ebcf79b7f9c18dfb87f906df3c9057ac78ff`。 | 十项 `PASS`（新增 `PASS testing`）：`ScriptedReader` 的脚本化短读与「先交付前缀、下次再报错」、`ScriptedWriter` 的精确接受量与失败点、`ManualClock` 同时驱动 `now` 与到期唤醒、外来域调度拒绝；生产包不依赖 `oros.testing`。 |
| `E-P1-015`（Provider 扩展面：CallContext／StopContext／单绑定） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `4afd88be2668b3cc16e7e13c3379f947a8c04d6bd26cc1a9e1d0c6afc089222b`，制品摘要 `403bba55776a2045646f59149c797d9688e1d164d9b2d8ce9c8f63022aa9189e`；同源码 `bash scripts/validate.sh` 摘要 `a1b0d6152761b0afb252f7e88c63177b0d0f83b88dfcc57395fd4c03bdb73ae2`。 | 十一项 `PASS`；Daily 61 场景、36 矩阵行 `pass`。按 Provider §3.1／§3.3–3.4／§5／§7／§12 补齐扩展面：`CallContext`（`owner`／`stop`／`slot`／`direction`／`suspendable`，构造 internal）、`StopContext`（`state`／`register`／`unregister`）、`StopState`（`kind`／`forbidsDrain`／`termination`）、`TerminationMode`；`SlotKey` 改用资源自身的宿主身份，不再用调用者作用域。`suspendable` 在调用任务上采样并存进 `Admission`，因此 Close 虽在 worker 上分发仍报告调用者结论；引擎驱动的关闭不发挂起许可。`bindFile` 在 `attach` 之前原子预留绑定身份，同一绑定（含在途 `attach`）无法装配第二个资源。`StopNotifier` 把停止锁存、撤排空许可与订阅快照放在同一临界区，已锁存的停止在 `register` 返回前交付；Close→Abort 是第二次更严格的交付而非一次性回调。断言：普通请求无停止原因且允许排空；健康 close 报 `Close`；在途 close 被取消时 provider 收到通知、`kind` 已置、`forbidsDrain` 为真、顶层 `Cancelled(0)`；`hm-m14-engine`／`hm-attach-inflight` 用不带自守卫的绑定证明引擎拒绝二次与并发装配；`budget-negative` 新增 `CallContext` 不可构造。四项均做过变异验证（改回缺陷版本时矩阵失败）。第二轮复审又发现 2 项并修复：`StopEntry` 改为串行排空（交付中到达的再次通知合并为一次重跑，`unregister` 等整条排空结束），避免 Close→Abort 回调并发与提前返回；`requestStop` 把仲裁原因与 `StopNotifier` 提交放在同一临界区、投递移到锁外，避免 provider 看到 `Cancelled` 而顶层报 `TimedOut`。`a.stops` 仍保留“首个停止类胜出”。第三轮复审发现 Close→Abort 的结算竞争：判定与提交之间有一个未持锁窗口，并发的 `publish` 可能已结算该 Close。现合并为 `upgradeTerminal`：在仲裁锁内复核 `settling`/`published`/`decided`，再一次性提交原因、排空许可、Abort 意图与订阅快照，回调仍在锁外投递；已结算则整体放弃。独立评审已签收该切片。 |
| `E-P1-007`（M25 诊断行原子性） | `bash scripts/validate.sh <new-evidence-dir>`；同 Daily／平台。源码清单摘要 `fb03ba14713bbb60decb7d0a540d919ea39a63ef00ceba68499d58baa12454fd`。 | 57 项检查、36 项矩阵 `pass`，退出 `0`。M25 的 `[fault]` 标记原以裸 `write` 插入尚未换行的 `ol_trace` 行，导致行首锚点失配；标记改为自带前导换行后独立成行，语义断言未改。 |
| `E-P1-006`（managed 停接纳） | 同命令、平台及 SDK；`sources.sha256` 清单摘要 `57cbde55714b7882c60e98635681f1be722710fbad1171631006eba072085cd0`。 | 57 项检查、36 项矩阵 `pass`，退出 `0`。`hm-m6-admission` 只用宿主端口验证空请求、元数据和新绑定拒为 `Closed`，已接纳请求仍交付；Linux M6 在同一故障窗口继续观察 binder 与 native 计数。 |
| `E-P0-009`（发布范围与未验证义务清单） | 文档：[docs/oros/release-ledger.md](../oros/release-ledger.md)。依据 `E-P0-008` 同轮源码的 63 场景、35 `pass` + M20 `partial` 与 12 项打包验证。 | 新页把「可声明范围」「明确不在范围」「未验证或部分验证的义务」分成三张表，每条未验证项都写明缺什么与补齐动作；并给出可说／不可说的声明措辞。文档不新增长期结论，只汇总并链接既有证据组。 |
| `E-P1-024`（`BufferedReader` 与 close 缓存释放） | `bash scripts/validate_packaging.sh <new-evidence-dir>`：源码清单 SHA-256 `7c0bc39ddbee0902d283a9b7a497365c7514459569f0c5320e5ecfd8e2d0b109`，制品清单 `27f314a66ae25d6f5b8a704a684ae22b4590027b537307b90f6fb64859da0189`；`bash scripts/validate.sh`：源码清单 `7a7a35be90c2f484af1522f9d4dcf7c05e04aa6ab76abd7338d2b4d04e59759b`；定向 `sync-buffered-reader`。 | 打包 15 项 `PASS`；Daily 87 场景全 `pass`，矩阵 42 `pass`、M20 `partial`、0 `fail`（退出 3 仅因 M20）。`BufferedReader<R>` 覆盖共享游标、无构造预读、直读、前缀错误延迟一次、seek、`leaveOpen`；关闭在下层 close 前丢弃 backing-array 引用，下层 close 失败仍终结。独立复审确认修复，无剩余发现。 |
| `E-P1-025`（通用 `BufferedWriter`／读组合与同步工具背压） | `bash scripts/validate_packaging.sh <new-evidence-dir>`：`sources.sha256` 摘要 `0d94ae2ed4a6b41253533594f5396fc961c33a1662019b38d5c808f325a03097`、`artifacts.sha256` 摘要 `57a67ff435d9c0ea6a177972f2cc6db4658f7894e12dbb652b132ad2ac8181b2`；同源码 `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `05dcf5e53b4d74fee8d41e04b9db43fdee2c5ccba7f5ae1bed1d1c4bc2387d9d`。 | 打包 14 个消费目标全 `PASS`；Daily 89 场景全 `pass`，矩阵 42 `pass`、M20 `partial`、0 `fail`／`unexecuted`（退出 3 仅因 M20）。通用 `BufferedWriter<W>`、`ChainReader<R>`／`LimitedReader<R>` 的定位、pending 后缀、精确部分错误／重试与限额回归通过；`copy` 覆盖多块输入与单字节背压；`MemoryStream.peek` 覆盖有效视图及非失效 `toArray`。独立复审无剩余可行动问题。 |
| `E-P1-026`（SYNC-MEM 零容量与转移后生命周期） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `c873d616f14aabed49762bd147aef04f7fdb199797c38acadcfc043f0d85efe8`；场景 `sync-memory-zero-capacity`。`bash scripts/validate_packaging.sh <new-evidence-dir>`：`sources.sha256` 摘要 `7ab7b3de11c17fec5c1c93c1cd872e0e0503dc19cd9d7f4de02d11846cd2284d`，制品摘要 `82e6a1c8d1c0da9a0c2710aea94f23d0924187ceaac256e12f375d23cafb6b88`。 | 定向场景 `PASS`；Daily 所有场景通过，矩阵 42 `pass`、M20 1 `partial`、0 `fail`／`unexecuted`（退出 3 仅因 M20）；14 个打包消费目标 `PASS`。断言 `MemoryStream`／`ByteQueue` 的零初始容量、从零扩容、`takeBytes()` 后容量归零、队列 `consume(0)` 无操作及 `clear()` 保留容量。 |
| `E-P1-027`（SYNC-MEM exact-fit O(1) 转移） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `2c5b094a287475df3a80c89d637c95bc5cd1b31b3fe26ca2f7b49d76ab173f5c`；`bash scripts/validate_packaging.sh <new-evidence-dir>`：`sources.sha256` 摘要 `725a52555259f89b911f9b3f8f646adf7bcba83a38432bc79bbac2ce817af44d`，制品摘要 `8ec5baccdaecb4af5aee260dd72bb4690331e9cd1dddd3242a1863989dd31e03`。 | `sync-memory-zero-capacity` 与 Daily 场景通过；矩阵 42 `pass`、M20 `partial`、0 `fail`／`unexecuted`（退出 3 仅因 M20）；14 个打包目标 `PASS`。`MemoryStream.takeBytes()` 在 `used == bytes.size`、`ByteQueue.takeBytes()` 在 `head == 0 && count == storage.size` 时转移 backing array；其他布局只整理复制。转移后容量归零；测试还覆盖 exact-fit 后继续写入及环形队列整理。 |
| `E-P2-019`（M6 deferred 计数冗余断言收敛；历史状态） | `bash scripts/validate.sh <new-evidence-dir>`；源码清单 SHA-256 `7a7a35be90c2f484af1522f9d4dcf7c05e04aa6ab76abd7338d2b4d04e59759b`；定向 `nm-m6-notify`。 | 该证据组移除 `disconnect` 保存日志值后的重复 `deferred >= 2` 断言，保留日志；当时 `nmNotify` 的 `nmSettle` 仍有同阈值等待。后者在 `E-P2-022` 移除，当前实际计数日志仍由矩阵匹配。 |
| `E-P2-020`（M6 断连停接纳观测栅栏） | `bash scripts/validate.sh <new-evidence-dir>`；同源码 `sources.sha256` 摘要 `05dcf5e53b4d74fee8d41e04b9db43fdee2c5ccba7f5ae1bed1d1c4bc2387d9d`；场景 `disconnect`。 | 一次 Daily 暴露 `disconnect` 在首个获准 Direct 探测成功时提前判失败，早于异步 `host.stopAdmission`。现由 `LinuxProbe` 条件通知与 `disconnectForProbe` 等待停接纳事件，改为断连后断言 `Direct.length` 得 `Closed(0)`，并在 `finally` 释放在途读；不再用 sleep 轮询。最终 Daily `disconnect` 与 `nm-m6-notify` 均 `pass`，后者仍记录 `deferred=2`；矩阵 42 `pass`、M20 `partial`、0 `fail`。 |
| `E-P2-021`（`SR-HALF-STOP` 预取消与 Busy） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `59de0f2c53d588c9af3e0beabe55f6f10cd1abc1aab6acbc7bed40bdf4b03f4f`；`bash scripts/validate_packaging.sh <new-evidence-dir>`：`sources.sha256` 摘要 `0af4536c0d14cff341c2ef9d12ed47a77d892bcd70f9d864e833961dc9e1d9f6`，制品摘要 `70d16839d8fa94bb7707cd4b6085ade998b617e10395540a9fec3aadcad28715`。 | `stream-half-stop` `PASS`；Daily 矩阵 43 `pass`、M20 `partial`、0 `fail`／`unexecuted`（退出 3 仅因 M20）；14 个打包目标 `PASS`。预取消 Async／Direct 均为 `Cancelled(0)` 且 `SHUT_WR` 计数为 0；正数 TCP 写被栅栏扣住时两入口均为 `Busy(0)`，计数仍为 0。释放后核对首个短写前缀及续写组成的完整 payload；之后显式半关闭恰有一次 `SHUT_WR`，对端 EOF，fd 仍打开。 |
| `E-P2-022`（SR-NOPREFETCH；M6 冗余阈值等待移除） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `632be24b2f217d98057a0727d055bb722fbdca2624b4cd1bd219f30081d47aa8`；另定向运行 `nm-m6-notify`。 | `stream-lane` `PASS`；矩阵 44 `pass`、M20 `partial`、0 `fail`／`unexecuted`（Daily 退出 3 仅因 M20）。`SR-NOPREFETCH` 在 `ab`、`cd` 两段分别就绪且无请求时等待 native idle poll 轮次；读登记差与业务 read syscall 差均为 0；key 100／101 各注册 size=2 并实际读取其两字节前缀。删除 `nmNotify` 中冗余的 `nmSettle(deferred >= 2)` 等待，仍记录实际 `deferred`；定向与同轮 Daily 的 `nm-m6-notify` 均 `PASS`，日志值为 2。 |
| `E-P2-025`（`SR-CLOSE-RESERVE` 时钟登记失败与终结退役） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `ba265e7fc5e87f1cecba078ac7a16f160398b0251ad5243f1fcb16fd2f0e73b3`；场景 `stream-close-reserve`。 | 定向事件及 Daily 场景通过；矩阵 45 `pass`、3 `partial`（M20、`SR-COPY`、`SR-CLOSE-RESERVE`）、0 `fail`／`unexecuted`；退出码 3 仅因 partial。未来 deadline 的 `Clock.scheduleWake` 抛出特定异常后，Async close 仍关闭 fd 并以同一异常对象报告；复用 fd 后重复 close 不释放复用端点。`SR-CLOSE-RESERVE` 仍缺完成储备准备失败及作用域登记失败证据。 |
| `E-P2-026`（`SR-CLOSE-RESERVE` 终结结果储备准备失败） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `41fc54a995fd5a2a6f7bebfd02897c9da35099f7817420b2f01c466e9e4c7ff9`；场景 `stream-close-reserve-prepare`。 | Daily 场景通过；矩阵 45 `pass`、3 `partial`（M20、`SR-COPY`、`SR-CLOSE-RESERVE`）、0 `fail`／`unexecuted`，退出码 3 仅因 partial。引擎初始化时准备已完成成功结果，绑定提交前准备 Close／Abort 结果及终结 Admission；第 2／3 次存储准备拒绝均保留原异常身份、`attach=0`，调用方仍只释放自己的端点。正常 `shutdown` 使用已准备的终结结果，额外 `prepare` 差值为 0，Close 与 adapter shutdown 各一次。仍未证明作用域登记失败、终结序号余量、提交前启动终结 worker 或无分配 shutdown。 |
| `E-P2-027`（`SR-CLOSE-RESERVE`：终结登记失败禁止 drain） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `d2d166c6b0ddd0193f97978594b29e4952d03c51e3f4196d865cf28ed0cf4581`；场景 `stream-terminal-registration-failure`。 | Daily 场景通过；矩阵 45 `pass`、3 `partial`（M20、`SR-COPY`、`SR-CLOSE-RESERVE`）、0 `fail`／`unexecuted`，退出码 3 仅因 partial。`Clock.scheduleWake` 分别抛出 `Exception` 与 `Error` 时均保留原对象身份；Close dispatch 的公开 `StopContext.state().forbidsDrain` 两次均为 `true`。这证明 timer 注册失败的两类 catch 在 dispatch 前禁止 drain；不等同于 `TaskScope.registerRetirement` 自身失败，该路径仍未注入验证。 |
| `E-P2-028`（`SR-CLOSE-RESERVE`：终结序号余量） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `3fc343762779b4dddcb73823db1e4b6a0949b5e56560b8555e1ec7fcf707972e`；完整 Daily。 | 矩阵 45 `pass`、3 `partial`（M20、`SR-COPY`、`SR-CLOSE-RESERVE`）、0 `fail`／`unexecuted`。`assemble` 在同一绑定门控下为每个待提交绑定保留一个终结序号；普通 admission 不跨越余量，首次终结消费该预留，绑定回滚归还余量。Daily 验证正常绑定／终结与储备拒绝路径；尚无近 `Int64.Max` 的独立故障注入，序号耗尽边界仍是源码级证明。`SR-CLOSE-RESERVE` 仍缺 TaskScope 登记拒绝、预启动终结 worker 与无分配 shutdown。 |
| `E-P2-029`（`SR-CLOSE-RESERVE`：作用域登记失败、预启动 worker 与无快照收尾） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `0c5176fd85b364bae027f1a28d9fad9600f85754b986bcc24d70f3db3d50a57e`；场景 `stream-terminal-scope-registration-failure`。 | Daily 场景通过；矩阵 45 `pass`、3 `partial`（M20、`SR-COPY`、`SR-CLOSE-RESERVE`）、0 `fail`／`unexecuted`。作用域退出触发 provider stop 回调；回调内 Async close 遇到实际 draining `TaskScope.registerRetirement` 拒绝，公开观察到 `IllegalStateException`，provider 在 Close dispatch 时见 `forbidsDrain=true`，资源关闭且 adapter 仅 shutdown 一次。attach 失败回滚场景也通过。每绑定终结 worker 在提交前启动；shutdown 遍历 intrusive binding／admission 链，StopNotifier 以预登记节点和边界遍历替代数组快照。剩余：近 `Int64.Max` 序号边界、作用域登记 `Error` 注入、混合 shutdown 的分配拒绝证据。 |
| `E-P2-030`（`SR-WRITE` 零写与真实 TCP 背压终态） | `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 摘要 `86c920d47abf45b4343d5edca1ffc8144e93970910e4879056140e38a8a07250`；场景 `stream-write-zero`／`stream-write-backpressure-error`。 | 新增两个场景与 Daily 的全部场景均 `pass`；矩阵 45 `pass`、3 `partial`（M20、`SR-COPY`、`SR-CLOSE-RESERVE`）、0 `fail`／`unexecuted`，退出码 3 仅因 partial。`stream-write-zero` 用 test-only 注入模拟非空 native 写返回 0，断言 `WriteZero(0)`／native 0，随后写仍由对端收到 `z`；`stream-write-backpressure-error` 真实填满 TCP 发送队列，在栅栏观察到 `EAGAIN` 且 `Operation.isCompleted=false`，RST 后断言 `Other`、`transferred=0`，本轮保留 native `ECONNRESET=104`。 |
| `E-P2-031`（`SR-CLOSE-RESERVE` 共享宿主关闭储备拒绝） | `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 摘要 `aeaa2823a7d98b5fa3dbe192889fae6aaaf5d57db2978e941edb0bbc505bee73`；场景 `stream-terminal-mixed-shutdown`。 | 新增场景 `pass`；矩阵 45 `pass`、3 `partial`（M20、`SR-COPY`、`SR-CLOSE-RESERVE`）、0 `fail`／`unexecuted`，退出码 3 仅因 partial。该场景在同一 `ProviderEngine` 上用注入的 File／Stream binding 验证未来 `CompletionStorage.prepare()` 全拒绝时仍可重复 shutdown：初始储备 5、关闭期间无新增 prepare、两类资源各关闭一次且 adapter 各 shutdown 一次。仅证明宿主控制路径；不证明真实 `LinuxCombined` 混合原生资源关闭。 |
| `E-P2-032`（`SR-CLOSE-RESERVE` 真实 LinuxCombined 混合关闭储备拒绝） | `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 摘要 `dec44a949217695d42fe086ff0447634992d746026e8d930fc2142a6389871b9`；场景 `stream-mixed-shutdown-storage-refusal`。 | 新场景与 Daily 的全部场景均 `pass`；矩阵 45 `pass`、3 `partial`（M20、`SR-COPY`、`SR-CLOSE-RESERVE`）、0 `fail`／`unexecuted`，退出码 3 仅因 partial。真实 `LinuxCombined` 同时装配文件与 socketpair stream；`ProbeStorage` 被设置为拒绝未来储备后，Async 文件请求观察到同一拒绝异常（准备检查 5→6），重复 shutdown 后仍为 6；两类视图均 closed，combined `stopped=true`。此证据覆盖真实混合资源控制关闭；近耗尽序号和 TaskScope 登记 `Error` 仍未覆盖。 |
| `E-P2-033`（`SR-COPY` 逐代 trace 初证；已被后续排序修复证据取代） | `bash scripts/validate.sh <new-evidence-dir>`；历史 `sources.sha256` manifest 摘要 `436d987b384891a573f9c3d1904e3907335b25bc7e44b65163d63d6910c57e76`；场景 `stream-copy-records`。 | 当轮 Daily 102 场景通过，矩阵 45 `pass`、3 `partial`。后续独立评审发现 submit 后记录 enqueue 的 trace 可能被 dispatcher 的 record 事件超越；该轮未固定事件日志顺序，不再作为确定性逐代顺序证据。由 `E-P2-034` 取代。 |
| `E-P2-034`（`SR-COPY` enqueue 顺序与 I1–I4 逐代 trace） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` manifest 摘要 `f1a135010d9af82a4daf0905fa58a8f4f36bf6521f3ac87f67d5b6b5c4c0a704`；场景 `stream-copy-records`。 | Daily 102 场景全 `pass`；矩阵 45 `pass`、3 `partial`（M20、`SR-COPY`、`SR-CLOSE-RESERVE`），0 `fail`／`unexecuted`，退出码 3 仅因 partial。Probe 在同一 trace lock 内执行 native submit 并记录成功 enqueue，dispatcher 记录 matched record 也需该锁，因此日志不能倒序。现由已有 `LinuxProbe.trace` 级别输出逐代 trace，矩阵精确匹配 32 个事件；未新增 probe 常量或 getter。复制字节／循环迭代、ack、seal 与四个 await 结果精确匹配；2 个 completion credit 与 16384 字节使 seal 时 `Busy` 不归因于额度耗尽。`SR-COPY` 仍因 `ProviderEngine.authorityRetired` 内资源归还／公开提交边界未独立固定而为 partial。 |
| `E-P2-035`（P2-01／P2-02 评审修复与外部消费复验） | `bash scripts/validate_packaging.sh <new-evidence-dir>`：`sources.sha256` 摘要 `96d3058cab355248acd72ceb03727a9a82036663e1cccafb563f8fe7760b5bd9`，`artifacts.sha256` 摘要 `bc3a81e4def83c39b6c82f85449d0b72c39c3da35ebd9ea071eba888ca3f1a51`；同源码 Daily manifest 摘要 `f1a135010d9af82a4daf0905fa58a8f4f36bf6521f3ac87f67d5b6b5c4c0a704`；`examples/tools`。 | 14 个打包消费目标全 `PASS`，Daily 102 场景全 `pass`；矩阵 45 `pass`、3 `partial`，无 `fail`／`unexecuted`。修复并复核解析首个不匹配／EOF 诊断与稳定排序、别名输入 hex 编码及 CLI 名称含 `=` 的拒绝；别名回归现在强制 ByteBuffer 原地压缩。该轮不覆盖流式 JSON、派生宏或 `oros.collection` 容器。 |
| `E-P2-036`（`SR-CLOSE-RESERVE` 近耗尽序号与登记 Error 证据） | 同源码 `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` manifest SHA-256 `81a17f8ccb48aae89a14eb525ae927c34c76296c03b64f48929b729d69bf2ce8`；`bash scripts/validate_packaging.sh <new-evidence-dir>`：源码 manifest SHA-256 `a457ff6d275c0aab4ac89f3233e41a2a4269698f0eeb0158b9b8fd2082b12636`、制品 manifest SHA-256 `580020a03056a3970585de7b32f8499312f7954b2777b6531c35c1776a2db961`；矩阵场景 `core-lifecycle-tests`。 | Daily 103 场景全 `pass`；矩阵 46 `pass`、2 `partial`（M20、`SR-COPY`）、0 `fail`／`unexecuted`，退出码 3 仅因 partial；14 个打包消费目标 `PASS`。三项 core 测试分别注入 `next=Int64.Max-1` 验证终结序号用尽边界、在 ProviderEngine 的 TaskScope 登记调用边界注入同一 `Error` 验证关闭清理和身份保留、在 TaskScope 本身注入登记 `Error` 验证计数回滚后 scope drain 完成。生产构建不含测试注入。`SR-CLOSE-RESERVE` 矩阵转为 `pass`。 |
| `E-P2-037`（`SR-COPY` authority return／公开提交边界；文件 M20 两个 shutdown 窗口） | 同源码 `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` manifest SHA-256 `917e0a6326612c91e75e06853d325400e8998ff449ccec581fd44f912b787cde`；`bash scripts/validate_packaging.sh <new-evidence-dir>`：源码 manifest SHA-256 `15a74a39004f2e94a984339670f4a9870a2a168ec60646bd2b463702c024bbcf`、制品 manifest SHA-256 `8c4b967fa649c95295faa45772de3e2877421a72cac781c7b60ee5da4a8de276`。 | Daily 103 场景全 `pass`，矩阵 48 `pass`、0 `partial`／`fail`／`unexecuted`；14 个生产消费打包目标全 `PASS`。`authorityRetirementReturnsResourcesBeforePublicCompletion` 在 `returnBudget` 后、公开交付前停住，证明同方向第二写完成时首个 `Operation.isCompleted=false`；`admittedFileRequestStoppedBeforeProviderInvokeSettlesBeforeClose` 用 `bindFile` 在接纳后、provider invoke 前停住，观察 `Closed(0)`，并断言 `publish-return < Close invoke < adapter shutdown`。`hm-m20-dispatch` 以 stop callback 固定已派送／未发布窗口。两个 M20 窗口均由原 file binding 结算；`SR-COPY` 与 M20 分别按其范围矩阵 `pass`。栅栏仅存在于 test build，不进入生产制品；P2-03 仍有其他未验义务。 |
| `E-P2-038`（流外观、ManualClock 与混合宿主初证） | 源码快照 `bash scripts/validate.sh <new-evidence-dir>` 的 `sources.sha256` 清单摘要 `ee6df2dd19b82137f3515d775de3a892c29c574c2005569e359c40159bba7d8a`；更早的生产打包快照清单 `2c321eb1d6d9e06a4ef625c6f417b081d729e0adb97c6810551cb61e5f967ffb`，制品 `c16990ada338df292fb1e875325ca51ebdcaaa50ebd7cfcb37ceca73e5926ef5`。 | Daily 105 场景、54 个已列矩阵行全 `pass`；打包 15 项 `PASS`，含资格观察接口负编译、native 探针符号排除。`SR-SURFACE` 门控两个外观的三种方向与 10 条成员拒绝；`SR-CLOCK` 在 TCP／OS pipe 分别验证 `TimedOut(2)`／`abX`、外域零分发和旧 deadline 注销。混合初证观察到文件与流在关闭前后共享账本、fd 原样接管和绑定归还；独立评审指出分摊后的 native 元数据限额、额度拒绝归因、封存窗口、内核种类及实际释放顺序须补强，初证不签收 `SR-MIXED*`。 |
| `E-P2-039`（混合宿主评审修复与 M6 旧门控纠正） | 原始 Daily `sources.sha256` 清单摘要 `72993834a8dd1b906d0525aee35017375b499f70aa36adcc98b2904bf3350cc2`；另对日志副本运行 `python3 scripts/matrix.py <evidence-copy>`。 | 原轮 107 场景全 `pass`、矩阵 55 `pass`／M6 `fail`；`nm-m6-notify` 已真实交付，但日志值 `deferred=0` 与旧门控 `>=2` 冲突。新判据要求原代 ack 与公开发布，保留 `disconnect` 的双记录 `>=2` 不变；只重算后 56 行 `pass`，不是新运行。真实混合矩阵覆盖内核种类、正确额度归因、live／sealed 两窗、零分发、宽松额度正向对照和公开完成后复用；双 driver join／销毁与方向预算边界各有独立证据。 |
| `E-P2-040`（混合初始化回滚、隔离与独立退出） | `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 清单摘要 `ee62388cc136a8704521be7c1fc4da221d672357319de190b6e7c3c5c98be680`。 | 110 场景与 58 个已列矩阵行全 `pass`，退出 `0`。新增 `stream-mixed-init`、`stream-mixed-isolation`、`stream-exit-standalone`；rollback 原异常与逆序析构有记录，尚待同一实例 wake fd 关闭的独立核对；隔离初证只核另一侧存活。该轮不因此宣布 `P2-03` 完整通过。 |
| `E-P2-041`（加强混合原生身份与隔离证据） | `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 清单摘要 `e71f051079ae6db61f925c660a26e546134a3b2521ccee4519e8189cb3e92b29`。 | 110 场景、58 个已列矩阵行全 `pass`。混合初始化回滚核对同一 wake fd 已关闭；关闭一侧后，原 driver 能继续运行既有绑定并接管替代资源；接管回滚同时以实际 fd／进度与无提前释放取证。 |
| `E-P2-042`（流宿主接纳与委托前分配失败） | Linux x86_64 指定 Daily；以 `E-P2-041` 的 core 与消费分派为基底，叠加本次 Linux／stream 夹具和判据，未纳入并行开发的 `P1-04` 组合夹具。`sources.sha256` 清单摘要 `14ae39872a9ddc85f1adef9e92c5d0e0b76d1f738fb115413c3243760f9080f8`。 | 112 场景、62 个已列矩阵行全 `pass`。`stream-admission` 断言上下文、双工共槽、独立 bytes／credit 拒绝及普通额度耗尽时另一 binding 能关闭；`stream-allocation` 在真实 TCP 上核对 native 存储分配失败、原始 `Error`、交接前销毁、零 submit／ack 与同槽同额度复用。此结果不作为当前共享工作树全量验收。 |
| `E-P2-043`（native 流终结预留） | 在 `E-P2-042` 隔离基底上叠加终结适配器、native 分配与 pipe 探针；`sources.sha256` 清单摘要 `5f5ae2669e62c4a5a40b55a35387c6a309b6603efe5b4977267793cb3364d34a`。 | 112 场景、62 个已列矩阵行全 `pass`。绑定前同时准备 native 一次性 `Close` 状态与托管登记节点；终结复用宿主序号，不进普通请求表。pipe 探针在 `ShutdownWrite` 后复用原 fd，原生 `Close` 仍成功且不关闭复用 fd；早已武装的分配拒绝只由下一条普通请求消耗。 |
| `E-P2-044`（真实 TCP／OS pipe EAGAIN） | 隔离 Daily 继承 `E-P2-043` core；`sources.sha256` 清单摘要 `5a75ada3070fb2ecdeffca6e35037e14b917bb40e7223f3df73533fbdea06480`。 | 113 场景、62 行全 `pass`。两个独立资源各以实际 syscall 的 EAGAIN 唤醒等待者，断言该代仍 pending 且目的区 `XXX`，再收同代 `abX` 和另一代真正 EOF 0。两条门控绑定 fd、代际、请求与 ack 顺序。 |
| `E-P2-045`（独立 Linux mixed 生产制品消费） | 保留 `E-P2-043` core 的 `bash scripts/validate_packaging.sh <new-evidence-dir>`；源码清单摘要 `38bd139ba7f5e08ad7b7c2dfc414a85817f0376231e9d3dc3ea950d17d6f9f2a`，制品摘要 `d6ab73bbaf74b795b4edc74d1ee37f05f52ff39842f5d785bd2d8fbf79dab7c9`。 | 16 个 `PASS`。外部项目只经公开 `LinuxCombined` 装配文件和 OS pipe；管道交付精确前缀并关闭，文件仍可定位。显式 archive 缺失会拒绝；纯消费无 provider 原生符号／链接闭包；正常 archive 无夹具符号。仅为此 Daily 的正常静态制品，不是 `cjpm combined` 编译模式或正式发布资格。 |
| `E-P2-046`（托管 pipe 半关闭后的保留终结路径） | 隔离 Daily 基底同 `E-P2-044`；`sources.sha256` 清单摘要 `b47178aa4840d8b13af397174d198d4f8d9e1bae0521c8360b997cefd57028dd`。 | 114 场景、62 行全 `pass`。`stream-pipe-reserved-close` 公共 Async close 在半关闭后回收逻辑 binding、Direct 重复关闭不关复用 fd；下一读仍见原分配失败，重试真实 EOF。`SR-COPY` 同轮核对实际循环迭代和传输前缀。 |
| `E-P2-047`（流当前记录量不可信的故障收尾） | 隔离 Daily，继承 `E-P2-046` core；`sources.sha256` 清单摘要 `b821c4da4c3f9249eb26f8ee723c6c63ae42f6e772691cf45cb8b259332866e7`。 | 115 场景、63 行全 `pass`。真实 TCP 读消耗 2 字节后桥接层只对同代 withholding count；宿主拒绝空读及新绑定，另一可信代际照常 `Closed(0)`、关闭和退役。坏代不 ack、不复制、不公开，仍占 1 credit／4096 bytes 并保留 fd；8 秒 watchdog 内未报告 join 或销毁。 |
| `E-P2-048`（流通知硬故障停止接纳并退役） | 指定 Linux Daily 隔离轮次，沿用 `E-P2-047` core；`sources.sha256` 清单摘要 `cb59d106a1cef18962be7342832f69891b14118b1da6a39a6f90d346a60144ec`。 | 116 场景、64 行全 `pass`。切断真正的 wake socket：拉取端把 EOF 作为通知故障，停止接纳且不丢已决定的 TCP `abX`；原 pipe 读为 `Closed(0)` 而非业务 EOF，空读和绑定亦拒绝。双 peer 仍打开，两个本端 fd 已退役且真实 join／销毁先于返回；不涵盖暂不可写与重复通知。 |
| `E-P2-049`（真实流的首次许可、再次许可与晚取消） | 隔离 Linux Daily，沿用 `E-P2-048` core；`sources.sha256` 清单摘要 `6ca040eddc9254652c3ae4deac5ee33b1dd798f3dc9c2a4cef2c08d599b82f2d`。 | 118 场景、66 行全 `pass`。TCP／OS pipe：首次许可前停止零 syscall；真正 EAGAIN 后 Direct 停止先胜，仅一次 syscall，下一代读到原字节；Async 第二次许可先胜，第二次实际读 1 字节后 `Cancelled(1)`。独立 Direct 读在 native ack 后取消仍成功。范围限读侧及所测 EAGAIN 窗口。 |
| `E-P2-050`（同任务短收发、带量失败后立即续发） | 隔离 Linux Daily，沿用 `E-P2-049` core；`sources.sha256` 清单摘要 `eba0be10a725b0b5d48e207810ba3d580f9b5e21b4468251710292f7c0194909`。 | 119 场景、67 个已列矩阵行全 `pass`。单 credit／只够一项的方向预算下，Async／Direct 每种外观均在同一任务连续短读两次，TCP 带量 `Cancelled(2)` 后立即再读；OS pipe 每次请求 8192、实际写 4096，两次成功与一次 `Cancelled(4096)` 后立即短写，peer 各得独立前缀，无重试。 |
| `E-P2-051`（通知优先权、预启动收尾、未知量保持与 native 终结储备回滚） | 指定 Daily 的隔离轮次，`sources.sha256` 清单摘要 `1e6b9e22029e9dddd22e89659b85a60056c1f342e7348cfdcfb995b46139e0bf`。 | 119 场景、67 行全 `pass`。wake EOF 后、停接纳前接纳的真实 TCP 写，其命令 wake 为 EBADF；记录排队待消费，dispatcher 先停接纳才取记录，成功结果仍交付，预启动任务自动 join／销毁。坏记录则在 shutdown 调用方已等待的 250 ms 后仍保有账本、目标区和 fd，无伪完成；8 秒是进程 watchdog。阻塞 pipe 在 native 终结储备 ENOMEM 时保留原 fd 与 flags，同 fd 可重试、provisional detach 恢复阻塞且不关闭。 |
| `E-P2-052`（现有共享源码：真实流释放失败与写方向状态） | 指定 Linux x86_64 Daily 同一共享源码快照；`sources.sha256` 清单摘要 `bd054a1d52972f5f08ccb495c2d234a388394f1d26c82df4eb07412780fe5464`。 | 125 场景、67 个已列矩阵行全 `pass`。TCP 正常／预取消／已过期 close 都进行一次真正释放；注入 EIO 后保留首因、有序原因和零进度，复用 fd 不被再次关闭且没有额外半关闭。pipe 半关闭 EIO 后写方向仍结束，两外观重复半关闭不分发，非空或空写为 `Closed(0)`，全关闭仍成功且不关调用方读端。此轮包含并行组合场景，但不是对 `P1-04` 的代签。 |
| `E-P2-053`（`E-P2-052` 同源码正式归档及外部消费） | 指定 Daily `scripts/validate_packaging.sh`；与 `E-P2-052` 的 69 个共有清单条目摘要相同。源码清单 `1c41ef7d968333a9ac265cf6e2cdcada0abb58d1f77e97469c1a22640af9c752`；制品清单 `3e81f7984cb946fcb70f36dea530c7ca924fb1b97c20d5e8076816696092f0c5`。 | 16 个目标 `PASS`，包括纯库隔离、probe surface 负编译及外部 `linux-file`／`linux-mixed`；显式静态归档含真实流符号，混合消费同时操作实际文件与 OS pipe。是本平台的外部消费证据，不扩大 SDK、平台、构建模式或 P2-03 的资格。 |
| `E-P2-054`（共享源码：真实写后到原因、作用域退役、观察者及终结竞争） | 指定 Linux x86_64 Daily；`sources.sha256` 清单摘要 `8b089a7e15351b7c6d379d1572a036a2dd1594e80968779f83d2f5a84c011e38`。 | 131 场景、70 个已列矩阵行全 `pass`。真实 TCP Async 短写 `Cancelled(32741)`、两次观察同一结果、对端收到恰好该前缀，后到 EBADF 自身进度 0；Direct 真 reset 保留有序 EBADF、ECONNRESET。真实 TCP／OS pipe 丢句柄后，正常及异常退出都等原请求退役。四个 TCP 观察者跨 seal，隔离观察者取消并验证迟到停止零 native 转发。半关闭许可前取消保持读活；全关闭升级 abort 等待半关闭原代，三个观察者只等待一次释放。 |
| `E-P2-055`（共享源码：流 readiness 隔离、真实 wake 合并、读写重新取许可） | 指定 Linux x86_64 Daily，`sources.sha256` 清单摘要 `65319524b8ad0b041af028863c7a7c4ffbb019ae77ab484e77237db0696b25f8`。 | 134 场景、71 个已列矩阵行全 `pass`。旧驱动仅 poll 首条同方向请求，空 TCP 阻断已可读 pipe，定向基线失败；现在同一 native driver 的 pipe 可先读并关闭，TCP 仍待决、续收自身字节。真实命令通道写入 278 个唤醒提示后两个提交均遇 `EAGAIN`，空取与真实上报交错，三代各交付一次。真实满 OS pipe 各覆盖停止／许可先赢，注入的读写零进度 EINTR 不成为结果，成功重试恰两个调用边界。 |
| `E-P2-056`（`E-P2-055` 同源码常规发布构建） | 指定 Daily `scripts/validate_packaging.sh`，69 个共有清单条目逐项相同；源码清单 `4d23bc7b97927d6ebb8ea1a7caf0a5c55e287e587a966e7b20b4b3d64d4024e2`，制品清单 `0af124df4b933416d3b2e42783634883ce9c8054ac3364b830ef79a2777ab2c0`。 | 16 个目标 `PASS`；明确选择普通静态 native archive 的外部混合文件与 OS pipe 消费通过。独立评审随后发现通知桥等仍未闭合，不能据本轮签收 P2-03。 |
| `E-P2-057`（独立评审修复：先复制后 ack、文件 wake 触发混合自动退役、SIGPIPE） | 指定 Linux x86_64 Daily，源码清单 `a0d8d1d49aaa1c384090911e9d63a6d282820d0ecc6042d862fc8dd8a26e6142`；原生 `pipe-lane` 定向复现与复验。 | 136 场景、73 矩阵行 `pass`。TCP／OS pipe 在 native 已消费、退役前保持 `XXX`；到 ack 时前缀 `abX` 已复制且 Operation 仍 pending。真实文件通知断连分别与 TCP／OS pipe 同宿主，两条原读 `Closed(0)`、两侧真实析构后才 `isStopped=true`，无需公共 shutdown。默认 SIGPIPE 下，旧代码得到 `EPIPE(0)` 后在 worker 退出时以 141 终止；修复后 close／join／销毁全通过。 |
| `E-P2-058`（共享源码：认证完成桥、真实 TCP/OS pipe 装配回滚与耗尽关闭） | 指定 Linux x86_64 Daily；Daily 源码清单 `5b36c726c9cccae866ddf9b5317323ecfb2f89b3d70f8c30521c26ca3b79f0a8`；常规打包源码 `facaf1f190d2f07014d6f9db69a1a40baee000d5fc7ac046253aab246503fd7a`，制品 `fe0ad13769a727e29f7520ecdb59b0c5a937ae624cb4c6a5face270fe10d6a3c`；72 个共有条目逐项一致。 | Daily 139 场景、78 矩阵行全 `pass`；18 个外部打包目标 `PASS`。真实完成桥拒错令牌、合并两条记录并在空取后重启；断开 stream 完成侧使同宿主真实文件＋TCP／OS pipe 自动收尾。实际附接后输给停机的两种 fd 保持调用方所有权并恢复 flags；满 pipe 的唯一 credit 在 cancel、close、两个 shutdown 同时等待时保留，最后只交付 seed 和 EOF。独立复核发现 post-ack 启动交错、托管 FFI join、停止 wake 缺少归因、负 linger 与完成发送 `EAGAIN` 五项未闭合；本证据组不作为最终签收。 |
| `E-P2-059`（P2-03 Linux POSIX 技术签收） | 指定 Linux x86_64 Daily；Daily 源码清单 `a74c3a48a3faeb1a09498c284fdd5c32fe98d58bbd0f896a9934868f350de443`。打包清单 `cdc14c06211ab3e22e19f10d562cce70ca0ef0d026a58af50f1ea564aba3cd2e`，制品清单 `81ab3c3ffc7337b3cbae2e10013fca9a1274a812cf513c076376e554409d1362`；73 个共有源码条目一致。 | 141 场景 `pass`，18 个打包目标 `PASS`。原矩阵单行误拒正／负 linger 两轮相同的成功事件；按设置分别校验，不改生产或夹具源码，不重跑场景。对原日志副本用脚本 `cb89236aef9d33ab6c48d8c30ae3e30de058330a2562a1321107a2e8edbd3e2e` 重算为 78 行全 `pass`，矩阵摘要 `028a2d68a7cbe150bcbfc4716b700075e63cf304ff4764a6e0131d9a7950efb8`。两名独立评审分别确认终结策略／退出确认和最后的 post-ACK 断连修复。完成 socket 真 EAGAIN、原记录待 ack、join→ack→控制块归还、terminal ENOBUFS＋释放 EIO、停止 wake EBADF 均有定向断言。范围不含公开 net／process、其他平台、libuv 或 native combined。 |
| `E-P2-060`（流视图先于 fd 移交） | 冻结 `core` I/O 源码在 Linux x86_64 指定 Daily 执行 `cjpm test --filter '*streamViewRefusalLeavesBindingInCallerOwnership*'`。通过轮清单摘要 `de03cf197919b587804724ff2896798a22cf59c56ad9c345abeb2a57560bb5c4`，58 个记录输入与当前源码一致（未含进程原型）。同 SDK 的孤立负对照只在 `engine.cj` 将视图构造移回 binding 提交之后，清单摘要 `a43afef396f32ee104ab079d28959e1e96f5b580fcc6d1c9ddc7d6394f4cabe8`。 | 当前路径定向通过：注入构造错误保持同一异常，未 attach／close、无已绑定槽；同一 binding 重试成功，attach、close、detach 各一次。负对照在所有权断言处失败，退出 1。源码确认 `LinuxStreamEngine.adopt` 仅经 `attach` 进入原生 fd 准备，因此视图失败先于 fd 操作。仅覆盖 `PROC-ATTACH` 的视图构造窗口，不代替真实 fd 的接管后回滚或管线竞态。 |
| `E-P2-061`（真实 fd 回滚、复用及管线停机竞态） | 指定 Linux x86_64 Daily；定向源码清单 `9993d1d83885e98d8a4c2587763027a43edabcb306bd4433382036363f9cea36`，隔离探针清单 `baee672ae397988256124f12d518a83f6cf9de853678587ab1bfd9fd07b4ddca`。附加派送诊断改动摘要 `312976810d7595d8f964a0d74b7f5a6bea41246195469139536d18197f5cd754`，只把 `deliver` 的裸模式改为明确整数比较，不改接管、提交或停机语义。 | 流层 `stream-mixed-bind-rollback`、`stream-close-join` 通过：真实 TCP／OS pipe 暂接管输给停机后恢复 flags 并重接管读到 `r`，正常终结的复用 fd 不被重复关闭。未改派送的进程探针因 `advance` 中 `ol_proc_plan_free` 返回 `EBUSY` 后超时；仅诊断轮中部分接管保留原异常，三个原 fd 在失败返回时已关闭，尚未回收子进程时同号 `dup2`，一次回收和停机后三个替代 fd 均读出 `B`。停机先发生却仍交付手工和捕获句柄；另一轮只扣住 `openPipeline` 的局部 `published`，早于手工句柄登记和捕获交付，不能证明最终提交先胜。独立 native 真 `posix_spawn` 后、登记前扣住首 PID，先停接纳再放行；第二段仍启动，两个子进程均回收，首 PID 的真实 `waitpid` 恰一次。`PROC-ATTACH` 仍 `partial`，`PROC-ATTACH-STOP` 为 `fail`；不是完整 Daily 或发布证据。 |
| `E-P2-062`（旧六条进程场景复测，仅修复整数事件派送） | Linux x86_64 指定 Daily；冻结上一轮资格包与同一 native archive，只覆盖 `src/platforms/linux/src/process.cj`（摘要 `0eb034f41433d667df6dfc406e7dfaa8b356b7b0d2501d5d49c7f90237d7c642`）。 | `process-literal`、`process-backpressure`、`process-late-eof`、`process-admission`、`process-attach-rollback`、`process-capture-fault` 六项由超时变为通过。未覆盖最终提交和停机仲裁、并发租约或捕获中停机；不替代 `PROC-*` 验收。 |
| `E-P2-063`（Linux 进程生产消费定向冒烟） | 指定 Linux x86_64 Daily、显式静态 archive；进程切片清单 `80bbe48a4676b8a5f23dae8f2861cdb9c504f2885de1b18bb8fe1226bfb29165`，独立消费 ELF `57a209be94d1c952ed7487fe24fc537dde0a68c9c2780dd851d9c5e05c5f39b4`。不含并行开发的网络后端。 | `examples/process` 真正运行 `/bin/tee` → `/bin/cat`，断言三路实量、前缀溢出、两段退出并停机，输出 `PASS linux-process`；外部 `cjc` 以 `undeclared identifier 'armProcessQualification'` 拒绝测试入口。ELF 定义 `ol_proc_new`、`ol_stream_from_fd`；不是整包 Daily 或最终制品签收。 |
| `E-P2-064`（六方向满载，真实 stdin EPIPE 与三段 stderr） | 指定 Linux x86_64 Daily；定向源清单 `1cd47a83709ef939e4db095dc41fa4125674da96192b77040361b8d1cd871ac0`。两种场景在独立进程运行，使用原生 permit 与 FIFO，不用睡眠判断胜负。 | 两会话同时挂起六个方向，占 6 credit／49152 字节。仍有 PID 名额时第三会话 `Busy(0)`、零新 `pipe2`／spawn；正常放行和满载中另行 abort 第一会话 stderr 两种情况下，第二会话的三路均完成。另一次真实 stdin 先被接受 4096，随后请求 `EPIPE(0)`，两个输出仍为 3／4、exit 37；三段共用 stderr，中段写满管道得 `EAGAIN` 后再恢复，最终精确 131074 字节、stdout `ok`、退出码 31／42／0。未验收捕获预算和停机交错。 |
| `E-P2-065`（`PROC-ARGS` 实际 argv、环境和逐入口零启动） | 指定 Linux x86_64 Daily，`process-argument-boundaries` 切片清单 `bad391c1797100f1251e54f10bc80b31d50a156efcfdf7d6ed61c11621f9b17c`。 | 13 个拒绝各自实测 `pipe2=0, spawn=0`；其中 NUL 分别放在路径、argv0、三个后续位置、环境名与值。独立子程序用长度帧回送空串、UTF-8 与文字参数；缺省空环境和显式空变量可区分。改源参数与快照后替换阶段均未改变实际执行，真实 exit 127 与 stage 0 `ENOENT` 分开。仅该源码的参数边界证据。 |
| `E-P2-066`（进程捕获计数边界） | 指定 Linux x86_64 Daily，`cjpm test src/process` 4/4；源码清单 `ecf7d9b5b5022840cc26d0f0563e2b61104bc3a3aea6e30e4d448910c4ca921a`。 | 断言恰到 `Int64.Max` 仍是精确值，再多一字节才标「至少」；饱和后继续排空，保留 `aabb` 及同一失败对象和该请求的部分量。零写报告进度 0，之前接受的 2 字节保留为累计量。这是捕获算法的边界证据，不替代实际管线／停机门控。 |
| `E-P2-067`（停机与最终提交，双方胜序） | 指定 Linux x86_64 Daily，`process-commit-stop` 定向通过；托管切片清单 `e20e3e7d860daee4464242da73c7b1ab1e77abbfff7ece9d11dfa0c86ddffb00`，原生及独立子程序源清单 `d92ae6905ecd617a32a9489da9f2d6d996e9ad45137b315c28e1adb3133effd1`。 | 手工／捕获各两轮，在真正提交前后、公开调用返回前停机。停止先胜时拒绝 `Closed(0)` 且 fd、活跃字节、会话和结果登记已清零，外部门闩仍扣住原子进程；提交先胜则返回完整句柄。另一次先注入接管原错，停机未替换其对象。五轮放行后，子程序均实际读到 EOF、各回收一次。尚非含 native 首 PID 登记窗口的同源整包验收。 |
| `E-P2-068`（真实 close 回执、原生启动费和原 PID） | 托管 `process-commit-stop` 将回执绑定到 `ol_stream_released_fd` 后，五轮仍通过；源码清单 `c7ab04d3cc9a0a0c038b74213059d6f22134ae24a8ce0d2b33db60bc4ccd457d`。独立 C17 `process-native` 冻结清单 `10bf4c6203af4cdbe33d9b2ad5e4bec334b87b51769041351e60f6c4fb0bb138`。 | 首次真实 spawn 成功、PID 尚未交回时停接纳：下一段未启动，`-ECANCELED`，仅一个实际 reap。启动字节在启动结果确定后已可复用，早于该 PID 的 reap；未取出旧记录也只能再占一个已归还的 PID 名额。满载时仍区分单次超限／暂不可接纳／形状非法，原生 ECHILD 不改写已观察的 exit 23。未外推到公开等待者或完整停机义务。 |
| `E-P2-069`（进程停机的真实 SIGPIPE、外部隔离与 fd 继承） | 指定 Daily，`process-fault-sigpipe` 清单 `c06530f4dee0e5b4794b0a4b46431296ec7dbd0f1611181e24209a0f0fb6da7d`。独立生产归档 `process-inheritance` 清单 `bd34635dd6229a8b4a47f2d57163477176a40fcde412389f8e877878fee58043`。 | 同一私有宿主的另一在途读触发通知断连。子程序先写 `pre`，父读端释放后写入，由内核产生 `Signalled(13)`；钉住该 PID 的 `waitpid` 时，两位停机者均未返回。放行后该 PID 仅回收一次，二人收到同一 `Faulted`；外部真实 TCP 收到 `z`、另一引擎仍回送 `ok`。继承探针两轮均只留下三个独立阻塞标准管道，子侧不可见非 CLOEXEC 杂项 fd，父侧不丢该 fd、三端非阻塞。 |
| `E-P2-070`（捕获租约、停机原错与矩阵缺项） | 指定 Daily；定向托管清单 `dd21a9f01a559fc2fce7b87148add92ffa00f6643bfc78114db2d51c074f5ea6`。`process-{capture-budget,close-ownership,inherited-shutdown,stream-fault,fault-sigpipe,commit-stop,six-lanes}` 均通过。 | 两笔 8198 字节恰占满 16396，第二笔调用方上限 1048576 不额外扣费；下限 8191 拒绝，8192 时已发布未退出仍 `Busy`，实际退出后复用。原生 join 后在 ack 前读取通知错误，故障停机保留同一 `Faulted(32)`、三个原 PID 各回收一次；正常停机后旧结果仍可读。该切片矩阵 3 `pass`／89 `unexecuted`；另以 `E-P2-068` 日志分别删除真实 native 首段事件或托管早错事件，`PROC-ATTACH-STOP` 均由 `pass` 变为 `fail`。未完整重跑 Daily，未签收进程包。 |
| `E-P2-071`（单会话三管实压与回滚后 fd 复用） | 指定 Daily；定向源清单 `2a5af89a281de61a43425ee08b59c506cbb109c98e66aae8a62b93a8c5d6fa37`。12 个进程场景退出 0；四个依赖齐全的矩阵行通过，其余 88 项未运行。 | `process-single-session` 在捕获启动前让两根独立 4096 字节输出管都实测 `EAGAIN`；子进程实测 stdin 满，收到 8193 个 `I` 和 EOF，父侧两路各核对 4097 字节。`process-commit-stop` 三个回滚窗口立即占回所有原 fd 数字，停机及实际回收后仍能从替换对象读取 EOF 标记。`PROC-CAPTURE-FAULT` 检查逐请求真实 native 字节及释放顺序；不以打印汇总代替。 |
| `E-P2-072`（退出记录独立接纳与进程制品） | Linux x86_64 指定 Daily，`process-native`、`process_policy` 和显式静态 `process`；清单 `9462f2b9aaef58d528bc03b96b8c6d694a4fa60b60adf87792cb97a80c873ed8`。 | 两个原 PID 名额已空，但 10 条退出／启动记录未取，下一请求 `EAGAIN` 且零 `pipe2`／spawn；仅取一条即可接纳，逐代取回退出码 `0,0/0,0/1` 和五次实际回收。纯消费未链接 Linux；选配 `tee→cat` 成功且不带 net；无归档、去掉 `ol_process.o`、引用测试专用 CJO 表面三种负例均以预期诊断失败。不是全制品验收。 |
| `E-P2-073`（捕获故障、释放与请求者上下文） | 指定 Linux Daily，`9d2fa06781c0811df74a5a12abe5ca2b4cac813f4a397683eed7c2f1b30e24d0`；`src/process` 9 例、`src/io` 22 例、18 个消费场景通过。包内及 C 探针输入与上一冻结清单 `e480baf30ca5878bf3297c1b02828218e0a7ec2eda68ee9e16477e3cc7880ba9` 逐文件相同。 | 非 I/O 拒绝保留原 `Exception`／`Error` 和已确认前缀，不伪造 `WriteZero`；停止不改写此前真实 EOF，带原生原因的释放故障不消失，同一异常对象只记一次。终结 provider 得到关闭发起者的作用域和实际停止视图。定向矩阵 9 `pass`、83 `unexecuted`、0 `fail`，非整包签收。 |
| `E-P2-074`（预启动捕获的等待拒绝） | 指定 Linux Daily，源码清单 `83cadb2949cfa009b4507125fd9b7497e060d47a1699bd546d34774daec278b2`，`src/process` 9 例及 `process-commit-stop`、`process-capture-fault`、`process-capture-budget`、`process-single-session` 全部通过。 | `PreparedProcessCapture.awaitStreams` 在激活前拒绝，不消耗结算权。随后实际子进程在两个输出端各返回输入字节 `K`，退出 0，确认回收。只还原旧结算顺序时，同一消费断言退出 1：`Capture was already settled`。`PROC-ATTACH-STOP` 要求新增公开事件。 |
| `E-P2-075`（显式停机与进程通知断连同窗） | 指定 Linux Daily，源码清单 `ec09ec8cf0426a064979e2afaef9e1cbd1559ec6ebeb61ee6d4594d99fa3eaad`。`process-fault-sigpipe`、`process-stream-fault`、`process-inherited-shutdown`、`process-admission`、`process-commit-stop` 通过；另验生产 `linux-process` 和两项资格入口不可见。 | 调度器刚读到「无故障」，真实通知对端关闭；原生已记 `EPIPE`，故障还未被领取。显式停机先关闭派送后才放行调度器；首次和重复停机都得到同一对象、`Faulted(0)`、errno 32。只移除停机最后一次采样时，同一断言退出 1：故障通道被误报为正常停机。`PROC-SHUTDOWN` 要求该事件和独立的 stream／SIGPIPE 事件。 |
| `E-P2-076`（隔离的 SIGCHLD 政策） | C17、指定 Linux，资格归档复用 `E-P2-075` 的同源 process 成员；探针切片清单 `594be891cb78d8919b162d5a640d720c53f39a6f3c29221c76ea7e037ca158ff`。 | `process-native` 在两个独立进程分别安装 `SIG_IGN` 与 `SA_NOCLDWAIT`，分别观测 submit `-EPERM`、零 `pipe2`、零 `posix_spawn`；实际退出 23 后 `ECHILD` 是另一行。分别删除任一政策事件都使 `PROC-REAP` 从 `pass` 变为 `fail`。 |
| `E-P2-077`（三个公开等待入口） | 指定 Linux Daily，源码清单 `846a7c9124eca5cdbc6789db981d0d9087042afcd77721de9012afbb5c75333b`，进程包 9 例、`process-observers` 与 `nm-m6-notify` 定向通过。 | 对 `waitExit`、`waitReaped` 和 `waitResult` 各自等到三个观察者登记才取消一位、使另一位到期；第三位仍得到真实结果。独立保持回收门，确认捕获结果可先发布。`PROC-STOP`、`PROC-REAP`、`PROC-REAP-FAULT`、`PROC-CAPTURE` 定向通过。 |
| `E-P2-078`（独立捕获收尾与单一释放原因） | 指定 Linux Daily，源码清单 `10989e633ad593ddae179abffcfc12929a74c80082649cd8887be34d100abce9`。独立执行 io 22 例、process 9 例、14 个托管场景及 5 个原生场景；切片矩阵 9 pass、85 未执行、0 fail。 | 先登记的捕获仍在真实子进程门上时，另一捕获已经发布 `17,pre,EngineStopped`；两位停机者仍阻塞，开门才得第一位 exit 23，共两次回收。两次观察同一物理 abort 得同一 `IOException`；`waitid` 或 `waitpid` 观察到另一个等待者真实消费 PID 后的 `ECHILD`。正常归档另跑开／关标准 fd 的继承探针。不是全量 Daily 或 P2-04 签收。 |
| `E-P2-079`（exit 与两方向 EOF 的五个独立窗口） | 指定 Linux Daily，源码清单 `9ff67507d5465d43afe84189b1ee6e9a76820267678defd755e7fd33b6847379`，`process-exit-windows`、`process-observers`、`process-late-eof`、`process-inherited-shutdown`、`nm-m6-notify` 通过。 | stdout、stderr 分别在内核 `EAGAIN` 后由后代持有：原 PID 先 `Exited(5)`、`waitpid` 仍被扣住、放行才得 EOF。反向各以 `R,Q` 和 `Exited(7)` 证明单侧或双侧 EOF 不等于进程退出。五个窗口逐一删除，分别使 `PROC-EXIT` 从 pass 变 fail。另以 `E-P2-078` 的新用例只换回旧逐会话 join，第二捕获错误地超时退出 1。 |
| `E-P2-080`（最后 plan、构造回滚、阶段仲裁） | Linux C17，原生切片 `beae4874b7cc34cbeb667f509d034275f7b7cf8cd6d337106f6987b8a051dfc0`；三项修复均已独立复核通过。含信号验证的后续切片 `60126836620f5d5748cf3f7a6431b739cc281abe41f37621f69172b9dc5df747`。 | 分别使第二槽 mutex、cond、线程创建失败，均保留原 errno、实际 join 首个 worker、同步对象归零。最后一个未释放的 plan 使 manager 保持等待，释放后才 join／ack／销毁；准备 `ENOMEM` 和 stop 分别先胜，均零 spawn。旧实现两种初始化及 stop-first 退出 1，最后 plan 超时。正常与资格归档均在真实子进程内检查 `SIGPIPE/SIGCHLD` 默认且不屏蔽、`SIGUSR1` 仍屏蔽、宿主信号不变；`pthread_sigmask` 返回 11 而 errno 为 13 时保留 11，旧实现失败。 |
| `E-P2-081`（同引擎失去一 PID，不跳过另一 PID 的回收） | 指定 Linux Daily，冻结清单 `69f4bf488a1112fdd4592c21d4c8d8d91048d32714a1df5a3661db975ca4c122`。`process-wait-fence` 及五个相关观察／停机场景通过；只删除新见证则 `PROC-SHUTDOWN` 失败。 | 健康 PID 已封存 `Exited(23)`，实际 `waitpid` 被扣住。另一 PID 被独立等待者真实消费一次，公开 exit 与 reap 都报同一 `ECHILD`；新启动被拒绝。两位停机者均已进入但都未返回；放行后实际回收健康 PID 一次，停机共同交付原故障。 |
| `E-P2-082`（启动内存物理退款与未启动尾段槽） | 原生冻结清单 `2c7925fa7e5b31b8a74b71d69efe8ad3c67a2ec4881d885f4aeb515cd513e231`；`process-native`／`process-wait` 通过。配合 `E-P2-081` 同实现的资格消费端重跑，`PROC-ADMIT`／`PROC-REAP-FAULT` 通过。两位独立复核者分别确认物理释放／健康 PID 屏障。 | 三个原始分配都在实际 `free` 返回后才计数；只清指针不算释放。首 PID 的回收仍被扣住时，后继已占用未启动尾段归还的槽，竞者 `EAGAIN`；后继与原 PID 各回收一次。五条事件分别去掉均使 `PROC-ADMIT` 失败。 |
| `E-P2-083`（同包、默认不选配进程） | Linux x86_64 指定 Daily，候选输入清单 `bbde6179ae730e5fb2ee8ab72d0b06c2c6494bb5afca465b853060888dfd4cc5`，原生／制品静态复核通过。 | 不启用时外部不能构造 `LinuxProcessEngine`，文件／混合文件流运行通过，普通 ELF 无进程符号；物理移除进程和解析成员，数值 HTTP 仍完成 5 个真实请求。显式启用的进程示例执行两段管线，缺进程成员在 `ol_proc_*` 强引用处链接失败。正常消费不能取得释放收据、通知桥或两项资格控制。 |
| `E-P2-084`（默认空环境与显式环境） | 同一 `process-argument-boundaries`，仅修正验收调用；指定 Daily 重新编译并实跑，两轮均真实退出 127。托管复审已确认断言具辨识力。 | 省略 `environment` 时子进程逐项数得整个环境向量为 0；显式传入两项时为 2，并验证空值和 `值=二`，两轮均核对四个 argv 帧及调用方改写前的快照。 |
| `E-P2-085`（进程候选 Daily 与出货边界） | Linux x86_64 指定 Daily，冻结输入 `ccb8e6b5fe65e04e855eb99e81ebe50a8122c238eaa75875c8b1af4535c5c930`，Daily 源清单 `6cce89e4cadcdd323edf9233374f1323dceafcea752540cf063c7a45bf7b12a8`：168 场景、95 行矩阵全过。与正常静态打包共有的 109 项源输入逐字节相同；打包 36 项通过，77 项制品重验一致。 | `SR-MIXED-BYTES`、`SR-MIXED-CREDIT` 的托管与原生事件在同一个 stderr 行锁下写出，不放宽矩阵规则。两位独立复核确认：进程 ELF 仍有 `ol_engine_gate_arm`、`ol_engine_hold_wake` 和 `LinuxProbe.arm` 等非进程专属测试入口，旧打包检查未覆盖；因此 `PROC-PACK` 仍为部分通过，不能启动 `P2-05`。 |
| `E-P1-050-cancel`（普通操作句柄的显式取消；旧索引 `E-P1-050`） | Linux x86_64 指定 Daily，冻结清单 `f279077eae69457a07936d2062d57091087bc6e595dd48d8ca3e2edf22710bce`。修复前第一次读 `EINTR` 后错误地又执行了第二次 `pread`；修复后 `p1-eintr` 四个窗口通过。 | `ProviderEngine.start` 在登记、计费与派发前将 `Operation.requestCancel()` 连到原 admission；不依赖 token 或通知计时。读写各自在有停止时只尝试一次、游标 0，无停止时两次、游标 2。另通过 `nm-m1-stop-order`、`nm-m2-credit-control`、`nm-m6-notify`、`stream-write-progress`、`stream-write-stop-partial`、`stream-observers`、`p2-async-refusal`。 |
| `E-P3-005`（`oros.net` 数值端点与显式解析策略） | Linux x86_64 指定 Daily；冻结 pure core，未混入实施中的 Wirestack DNS／HTTP 文件。`cjpm test --filter '*numericEndpointsNeverInvokeTheSelectedResolver*'`；源码清单 `4e0d64ea0ccc63a824f8bb25c98c0a06da8f3aa0eddd3224ea8de2358f1868a0`。 | 定向通过：标准 `IPSocketAddress` 保留 IPv4／IPv6 和端口，零 lookup；主机名只经显式策略，缺策略拒绝。未验收真实 TCP／UDP、系统 DNS 或 HTTP。 |
| `E-P3-006`（Wirestack HTTP/1.1 chunked 成帧切片） | Linux x86_64 指定 Daily；`cjpm test --filter '*Http1ChunkedCodecTest*'`，冻结源码清单 `4453ae783297ca836151fb5f6d0633d64ced8fe0143a9fdea0a232f27bb9f19c`；[精确来源映射](../oros/wirestack-intake.md#首批纯协议源文件准入)。 | 11 例通过，包括逐字节分割、尾部剩余、原缓冲复用、非法 framing 后不允许继续、空 trailer 仍需终末 CRLF 的限额。仅认证纯 framing，不认证 HTTP 流、连接复用或 TCP。 |
| `E-P3-007`（纯 DNS wire 与 HTTP/1.1 消息头） | Linux x86_64 指定 Daily；`cjpm test src/http src/net`，冻结源码清单 `1540e86a810077505da710d222b649aa88e4f797f8aa41719c1640ad5bc01183`。 | 48 例通过：net 19（含数值端点），HTTP 29（含已有 chunked 11）。覆盖 DNS 精确查询报文／压缩名字边界，HTTP authority／Host、一致 Content-Length、Transfer-Encoding 冲突、剩余字节交付；不含真实网络、HTTP 流式 body 或连接归还。 |
| `E-P3-008`（独立 HTTP 核心，无网络或 TLS 后端） | 指定 Linux x86_64 Daily；独立 `examples/http_core`、无 native 归档；切片源码清单 `15ec48815911e7c162b8534bddae1054af02589521ae478c50ee0a5171552e30`。 | `PASS http-core`：跨两次输入解析响应头，用逐字节目的区接续已预读和源流中的 chunk，交付 `abc`、记 3 字节、尾部 `NEXT` 留给下一消息。最终 ELF 的符号与 `DT_NEEDED` 检查未发现选配 Linux 或 TLS 后端。同清单的 HTTP 单测因测试变量使用保留字 `foreign` 未编译；不计单测通过或实际连接归还。 |
| `E-P3-009`（HTTP/1.1 body 读取） | 指定 Linux x86_64 Daily，`cjpm test src/http` 49/49；源码清单 `6aff0f3477e8d7122d40ddcc0dde9a846ed83031df7e47c11d12c056372ee338`。 | 定长、chunked、连接关闭定界各自区分协议完成与提前 EOF；断言余下消息、取消前缀、trailer、body 限额，以及解码后有效负载进度和原 I/O 错误。修复 `E-P3-008` 的测试编译问题；未验收连接所有者或复用。 |
| `E-P3-010`（Linux TCP／UDP 原生反应器） | Linux x86_64、C17 `-Wall -Wextra -Werror`，`network-kernel` 独立探针 227/227；三个源文件清单 `2ac066aed688de00b30ac394204112b9b50badddd3a810258f3105f60608b6a9`。 | 真实 IPv4／IPv6 `::1` 收发；关闭监听唤醒在途 accept 并返回 Closed、无 fd；UDP 截断 8/64、空包 0/0、零容量 0/5，取消不消费后续报文；队列取出不归还名额，ack 才可重用。只证明 native 路径，托管入口和连接所有权仍需独立运行。 |
| `E-P3-011`（纯 HTTP 的 combined 二进制消费） | 指定 Linux x86_64 Daily，运行 `scripts/validate_packaging.sh` 的 combined 分支，采用 `E-P3-009` 的 core；切片清单 `4511b7aa9f55225756283238c4ce5f32e284cbfae85854d91a65ccb80ace1029`，combined 制品与 HTTP 消费程序清单 `867f1c2ca28be3a6b34fa7a37b7d316ea53cbae2df2b56d5cb164963ab317cfe`。 | `bytes`、`pure-io`、`http-core` 均用仅含 `.cjo`／`liboros.so` 的安装目录构建；`readelf` 确认 HTTP 消费实际依赖该库，执行解码并保留下一消息的 `NEXT`。未导出 testing 接口、未选配 native／TLS；不是托管网络或 Linux provider 的 combined 资格。 |
| `E-P3-012`（双向明文 HTTP 与正常退出） | Linux x86_64 指定 Daily，生产静态归档、`examples/http_loopback` 与 Python 标准库独立对端，清单 `020c38110f1b66d3fa91592b4bf0d800b0d87f183315daeae3642507816e9dbe`。 | 修前客户端已从 socket 完整读到 207／9 字节且打印 PASS，进程却未退出。修后两种方向均退出 0：远端核对请求 target 和 Host；Oros 服务端在同一 TCP 上返回固定和 chunked 两条响应，独立客户端核对具体 bytes、`X-Echo`，未关闭连接前服务端按第 2 个请求停止。该运行尚未覆盖 Oros 客户端的同源换 target、全部停止窗口或网络包资格。 |
| `E-P3-013`（HTTP 请求目标与弃读后重拨） | 指定 Linux Daily，生产静态消费，冻结清单 `1cdf9ad8a4005aaab84f88201ca6a6e9cf4f6d89af42c0d9fd1536a679048d19`。 | 同源运行两项均退出 0：五次请求、两次拨号和接受；复用连接的 POST 命中自己的 `/echo`，弃读后的 `/fixed` 换连接，截断体报告实际前缀 5。Python 独立客户端／服务端另验 207 与 9 字节、同连接固定／chunked 两条响应。限明文数值 loopback，不代表系统解析或整个 `P3-01`。 |
| `E-P3-014`（网络所有权与不可等待的限额） | 指定 Linux Daily，C 探针清单 `d0a27be50c5806402b3caad404841877defc11a8d49f2eaec787eb2bebc14d52`；仅替换为 `E-P3-013` 已验证的 HTTP 连接层后，整合清单 `6675183c869f25278a7353ce066c4cc4926c8d68aafd5d3d47d5e1ded1d501b0`。 | 生产归档 C 探针 294 项、0 失败。保有暂存 accept 时不提早释放 listener；两个引擎间不能提交或 ack 他方请求，合法方仍收到原端口的三个字节；零空槽时超总量仍 `E2BIG`。资格托管 `net-loopback` 和两条 `NET-*` 行通过。旧连接层将第二个请求误送旧路径，修订层通过五次真实交换与双向独立 HTTP。 |
| `E-P3-015`（独立 HTTP 解码字节与边界） | 指定 Linux Daily，正常静态消费，清单 `2556c4cb06338bbfd59e3c8b772536971ce09962dc4da21ed2cd7ebaf635d2b4`；`tests/consumer/interop/http_interop.py` 实测。 | 外部客户端 stdout 精确等于分两块发送、含 `00` 和 `ff` 的九字节实体，诊断独立到 stderr；对端验证同一连接上的 fixed 与 chunked。独立响应 0／65536 字节完整交付并退出 0；65537 字节退出 1、stdout 为空。自测五次请求仍只拨号和接受两次。 |
| `E-P3-016`（真实端口交还／缺网络成员） | 生产归档的 `network-kernel` 切片 `3ef5e571bf024912c95982217c6f9a0b235803d262d8dc3e7ed462f1cda86c34`；独立数值 HTTP 负链接切片 `b4a37dee0ab0f13d49d00b2bc91ca9beec425bcf1e36b68c3c041f94843c35af`。 | 暂存 accept 仍持有 listener 时，独立 socket 重绑同一地址得到 `EADDRINUSE`；回滚后、释放端点句柄前，**同一个** socket 重绑成功。C 探针 297/297；只删重绑成功事件则 `NET-TCP` 失败、`NET-UDP` 仍通过。同一数值 HTTP 消费方仅删 `ol_network.o` 后精确缺 `ol_net_new`，file、process、stream 成员仍在。 |
| `E-P3-017`（网络管理线程的退役栅栏） | Linux Daily，生产与资格原生切片 `6eb2803f53ea6e6b03e48945e3f7b42a1dcd7b1d127dae79a0937b239fad7cdf`；含托管 `net-loopback`、正常静态 HTTP 与独立对端的组合清单 `bb53b199b5bc8a8a5e653c38a1d5db6a920244894d9a0f14a0f1b35cd516ed4f`。 | 停机后两队列为空但原完成仍未 ack 时，资格线程实际求值并保持在退出栅栏；归还后才能 join。正常探针 297/297，资格探针 298/298；删除栅栏事件，`NET-TCP` 转为失败。组合运行 `NET-TCP`、`NET-UDP` 均 pass，HTTP 自测 5 次请求／2 次拨号，独立二进制对端双向通过。该证据不签收托管 stop/交付窗口或系统解析器。 |
| `E-P3-018`（单槽系统解析与未选配链接反例） | 同 `E-P2-078` 源码；`resolver-kernel`／`NET-SYSTEM-RESOLVER` 定向通过。只删后继到达 `getaddrinfo` 的事件，矩阵该行即失败。 | `workerCount=1, requestCapacity=1`，验证认领前取消、系统调用返回后取消和同槽再用。正常静态数值 HTTP 制品仍含 `ol_proc_new`，既有未选配门正确失败；因此本轮没有 HTTP／resolver 制品整体验收。 |
| `E-P3-019`（解析通知断开不改写原结果） | 指定 Linux Daily，冻结清单 `27e2b1221f592516d8dcfb0674ac47160ea371217ca1e8efbe235f501509318d`。正常静态 resolver 示例、资格 `resolver-notify-fault`、`nm-m6-notify` 通过；C17 探针 207 项、0 失败。 | 通知发送真实 `EPIPE`，只取一次，原地址 `127.0.0.1:754` 仍交付；新查找 `Closed(0)`，原记录 ack 之前不能 quiescent，重复停机保留同一 `Faulted(32)`。单槽被占时 `Busy(0)`，256 字节主机名 `LimitExceeded(0)`；放行后原查找和同槽后继均返回精确端口。只删托管断开事件，`NET-SYSTEM-RESOLVER` 由 pass 变 fail。 |
| `E-P3-020`（时钟注销抛错） | 指定 Linux Daily，冻结清单 `5672b30919439fcc1f127539d3299046753bd4f7d49e82f8e7da55bc897bd396`；正常静态 resolver 消费与 `resolver-notify-fault` 通过。 | 真实成功时注销异常保持对象身份；真实查询失败时仍交付原生查询故障而非注销异常。两次作用域退出都完成，同一单槽可解析后继地址 `127.0.0.1:83`。 |
| `E-P3-021`（登记中到期、回调滞后） | 指定 Linux Daily，冻结清单 `4272897c803dce915076c2cbb9165233f381d4d957cd1525b04c3e1bf2198592`；`resolver-notify-fault` 和 C17 207 项通过，解析器独立复核通过。 | 登记绝对截止时间后推进注入时钟，扣住已进入的 wake。原请求 `TimedOut(0)`，`getaddrinfo` 零次；同一槽后继 `127.0.0.1:86` 恰好查询一次。去掉该事件而保留场景 `PASS`，`NET-SYSTEM-RESOLVER` 变为 `fail`。 |
| `E-P3-022`（URL 相对解析、规范化与纯库交付） | 指定 Linux Daily。独立静态及 combined 源清单 `279b879108dd2cef3e9e2275ff17fda45615a19c918575ac7d6f53b64700e8a9`、制品清单 `44dfc776bd82193d878d805f1c1b04fa235f7ed77cc9009a535bf149c6c642f7`。 | 两种外部消费均实际运行 `PASS url`；RFC 3986 解析表 42 例、规范化 12 例；无 authority 的双斜线路径回渲染再解析保持无 authority。combined 实际依赖 `liboros.so`，两种均无 native／TLS。 |
| `E-P3-023`（公开网络端点的时钟、关闭与移交） | Linux x86_64 指定 Daily，`tests/consumer/src/net_public_windows.cj` 摘要 `9cff4f29958e2e9a8d1bfc2dd5e8b3f6ab594f27c2737b941e0e5fa5fb080f88`；三场景分别实跑。每次删掉一个场景的事实行、保留 `PASS`，对应 `NET-TCP` 或 `NET-UDP` 变 `fail`。 | 由 `scheduleWake` 观测实际登记的绝对时刻与共享域；UDP 到期 `TimedOut(0)` 不改哨兵，后继收到 `kl` 与原来源。并发两次 listener close 返回，旧 accept `Closed(0)`，两个后继占满、第三个 `Busy`。network 停机后新接纳被拒，已移交的 TCP 流仍双向传 `ab/cd` 并收到真实 FIN。不是整包签收。 |
| `E-P3-024`（明文服务器隔离单连接的协议错误） | Linux x86_64 指定 Daily，冻结清单 `205009c8cd8e4e9448b6df0df75cc116facb3daae9abde7dfde941ade9a6e1b6`。正常生产静态链接，`http_loopback` 及 `tests/consumer/interop/http_interop.py` 均退出 0。 | 独立对端对无效长度、不支持的传输编码、截断头、无效分块和截断定长正文各建一个真实连接，均看到该连接结束。监听器继续工作，在第六个连接依次交付 400、完整固定长度正文和完整分块正文。另验五请求／两次拨号自测及真实截断响应的前缀。 |
| `E-P3-025`（`WS-04` 明文 HTTP 核心，独立复核通过） | 指定 Daily。`connection.cj`／`connection_test.cj` 的 SHA-256 分别为 `f4ed44e099715354090e63aa7d6d4194a831f945eb18e7eab834281eb7ecb4b5`／`d373964f30dfe8c1114c7c9b0d55f5481fe35537b218f6112a84814b33cabbac`；两个独立编译目录得到相同的 `oros.http.cjo`，摘要 `da99b913619cef4dc7e42005cf56882ab8d10ac751c2ef9d32ec21e5ac4f3673`。 | HTTP 87/87。八种无效 origin 保留 `InvalidOrigin` 及原诊断；请求预检失败零 dial；连接已关闭时释放完整响应得到 `Discarded`，不再次终结。三处各自回退，分别仅对应一例失败。无网络／TLS 的外部消费与实际 loopback 均通过；不含 TCP/UDP 生命周期或整包发布资格。 |
| `E-P3-026`（TCP 提交前关闭、UDP 退役期间保留额度） | Linux x86_64 指定 Daily，隔离输入清单 `f2a191e70a502f8114e8ef592db5231d3fe3f6de213105b0d1e041b9d68adefa`。`net-close-staged`、`net-retiring-credit`、`net-settlement` 和四个公开网络场景通过；正常 `.cjo` 无端点 fence 见证入口。 | 双栅栏将原 accept 固定在准备与提交之间：原生端点已关闭，close 仍需等原 grant，之后真实提交被拒 `Closed(0), nativeStatus=125`，两份额度可复用。UDP 的真实发送已返回时扣住 `cancelWake`；竞争一字节为 `Busy(0)`、永久超限为 `LimitExceeded(0)`，放行后接收端依次收到 `a,b`、来源准确。仅覆盖这两个窗口，不代证连接装配停止仲裁或网络停机。 |
| `E-P3-027`（网络停止、清理与最后一次通知） | Linux x86_64 指定 Daily，冻结输入 `9050528770aaec3819647aced7b70a3ff48cef0e840e446672fb4d51ad384409`，运行后重新核验清单。`net-{shutdown-fence,completion-fault,cleanup,close-staged,retiring-credit,loopback,settlement}` 全部通过。 | 未提交的接收占满额度；停机先拒绝接纳，等该接收撤回才返回，目的区仍为 `5858`，另一引擎可绑定原端口。命令通道真实 `EPIPE` 使生产方关闭完成通道的写半端；托管读端观测 EOF、原接收为 `Closed`，停机交付 `Faulted(0), nativeStatus=32`。在真实取消时钟回调内关闭原端点可以返回，但原请求的额度直到回调退出才归还。此组不证明连接装配的全部停止胜序。 |
| `E-P3-028`（正负 errno、最后一次唤醒与 TCP 移交） | 指定 Linux Daily。`net-decided-errno` 冻结输入 `0045f1d5509c67712256118c4081402cc134499c2bdab937d4110e4f3cd552a8`。`net-shutdown-fence`、`net-completion-fault` 各通过五次，清单 `34b88149411391e92fe8cf04997545aa7fd50b95a86dbb6ff642fa0da803ecc9`。含 `net-delivery-witness` 的五场景定向组 `49f7d1e237f3b592e889afa64af1b3ba2ea58fd6942031a970bac485c71cba58` 均通过。 | 已排队的 UDP 数据遇到一次资格注入的 `recvmsg` errno 125：原读 `Other(0)`、保留 125，哨兵和报文均未消费，下一次交付 `xy` 及正确来源。将正 errno 改回提交拒绝解码，原测试即失败；真实提交拒绝仍为 `Closed(0)`。停机后唯一一个原生提示已读，暂存请求撤回只靠托管通知，停机返回时读提示数仍为 1。六个 TCP 停止窗口实测三次关闭原始 fd、三次终止已接管绑定，对端都收到 FIN；提交后的晚停止不破坏双工或同账本复用。不代证 registry、抛错的通知读或全包发布。 |
| `E-P3-029`（通知读、最后一次原生发送及多观察者） | 指定 Daily，八个定向场景，冻结输入 `2d2325ecc2eeeaa5e477e7b8bd9e5d12b8bb10ebb71f581eb0cd4c7bbff1bea9`。同一资格调用在正常 `.cjo` 拒绝、在资格 `.cjo` 编译通过（该版 32 项）。 | 三个真实提示字节之后分别抛 `IOException`／`Exception`／`Error`，两位停机者均收到原对象；原生先故障时读取真实 EOF、保留 errno 32。单独在最后一次原生发送制造真实 `EPIPE`，两位停机者仍交付同一个 `Faulted(0)`，原请求 `Closed(0)`、目的区 `5859`、端口可重绑。只删除 join 后取故障码即使第五场景退出 1。另一端点案例观测到第二个关闭者已进入等待、原接收仍未退役，之后两者才返回。不代证 TCP 封存到托管交付的窗口。 |
| `E-P1-050`（存储增长拒绝与同步视图，定向签收） | Linux x86_64 指定 Daily。`examples/sync` 与实际打包子门的输入清单 `acc87bae131d7609e16369ee5f34cb596537d9c0769f045045912357cf035702`。默认 `PASS sync`；四次 `storage-growth` 均退出 0；互换两个限额的两次反例均退出 1。独立复审在相同消费与容器源码的另一制品复现四组结果。 | 同一操作在 128 MB 堆成功、8 MB 堆得到真实 `OutOfMemoryError`，子进程地址空间上限 1 GiB。`ByteBuffer.append/reserve`、`MemoryStream.ensureCapacity/write` 失败前后核对长度、容量、两端标记及适用的游标，并在**同一实例**恢复读写。五类存储的视图在查询和无动作调用后仍有效；发生真实修改后另取视图，并核对快照独立。没有修改生产代码，也不外推为所有分配点可恢复。 |
| `E-P1-051`（`TEST-SUPPORT` 托管测试包） | Linux x86_64 指定 Daily，冻结清单 `c52318fa55b11227a4fa07a0a2310b17d0eb3e5b6d2f17876cf4c418ba0d2c18`。`examples/testing` 六个独立模式 `late-retirement`、`contention`、`delegation-failure`、`barrier-recovery`、`terminal-states`、`exhausted-stop` 以及 `all` 和默认入口全部 `PASS testing`。非实现审阅者按该清单签收。 | 实际 `ProviderEngine` 驱动：普通停止不恢复观察者；按接纳容量复制前缀，封存不归还额度；脚本解除借用／权威后 `authorityRetired` 才恢复观察者。委托前保留 `Exception`／`Error` 的原对象；占满单 credit 和精确字节后可重用。两种争用、barrier 可重试、不可达阶段和耗尽停止各有断言。不代证原生线程、fd、PID 或 P1-04。 |
| `E-P2-086`（TCP 背压、操作句柄发布与故障注入返回值） | 同 `E-P3-027` 的冻结树，另对 TCP 发布竞争独立重复。`failure-progress`、`initial-position`、`fs-progress`、`p2-seek-range`、`nm-m6-notify`、`stream-write-backpressure-error` 实跑通过。 | `ol_request_inject_failure` 的 `1` 才表示先赢；资格适配不再把成功当失败。真实 TCP 内核先达 `EAGAIN` 不保证调用任务已取到句柄：旧测试 200 次中一次提前读空，加入句柄发布闩后 200/200 通过；仍要求未完成、真实 reset、零进度和原 errno，不用 sleep 判定。 |
| `E-P2-087`（Linux 静态进程后端独立签收） | Linux x86_64、指定 Daily；Daily 源清单 `2297629497e4c900109f96c7d46a6afebeec174007bb32b2634d91d69b31b64a`，生产打包源清单 `9fa5210015235626896432327e525b55c316e0a018b61ff854a73d6c83244a11`，共同 112 项逐字节一致。Daily 174 场景、95 行（含 14 行 `PROC-*`）全过；打包 38 项通过，77 件制品复核一致，制品清单 `586b579858c4010fde979126c5853b3dfe3a5dbd74edde1c0d6c9edc09561b00`。两门均退出 0。 | 正常公开模块对旧探针类型、控制方法、构造参数及新资格工厂给出七条指定编译拒绝；生产 archive、file ELF、process ELF 的测试控制定义／引用均为零。资格层仍可分开控制和观察真实请求；原生探针 50 条断言通过。`E-P2-083`–`085` 的修前反例保留。早一轮相同生产源的 174 场景已过，但 TCP 事件串未匹配 `published=true`、矩阵退出 1，不作签收轮。 |
| `E-P2-088`（独立工具候选，非整包签收） | 指定 Daily。正常包输入 `0c76d50629e71cb94a69774a981bc97e2b9ee02c2ed88910b257fdb59b3104f7`，正式 ELF `46559e2fb57c00afae3fd4337262e329954cd3921cecd52ce02eb894e79b1bbf`。17 个实进程用例；四类输入错误（参数、文件、编码、JSON）均为 2 且零启动。 | 正常 `grep -F`／`cat` 示例输出 `keep this` 加换行且输入未改。只有溢出为 5；信号或非零退出优先为 4；`EPIPE` 与其他两类同时发生为 3。取消后仍有新字节，结果发布时两个 PID 均未被消费，最终实际回收状态 23／0，应用退出 4。该轮仍只对失败 stdin 量检查区间、未独立核对全部 fd 释放，不签这两项。配对 Daily 的 183 场景、95 行通过，但固定日志与场景同引 `core-tests.log` 导致收据阶段退出 1，不能作为通过的 Daily 凭证。 |
| `E-P0-012`（纯库 `cjpm combined` 二进制消费） | 指定 Linux x86_64 Daily `scripts/validate_packaging.sh`，源码清单 `8720f8653735dd629059bb9054e251cbbe9119758d1c5d91881fbaf626af551e`，制品清单 `03556734d6f09c69a0cf862445159564021d12ec29d263f44608c94d5eb3a270`。 | 18 个目标 `PASS`。combined 消费只有动态 `liboros.so`／`.cjo` 依赖，bytes 和内存 I/O 各自运行通过，`readelf` 确认实际动态加载；纯库制品不含 native provider／`oros.testing` 符号，不发布 testing 接口。正常静态 native 仍由独立消费验证；不外推未启用的 HTTP、TLS 或选配 provider combined。 |
| `E-P0-013`（规范交付包） | `scripts/validate_packaging.sh` 的独立规范归档步骤；成员清单摘要 `38e8c086b0ea64633775c072cd6c01f973dc1b4e7155f5eb574f8ad0d6be7b22`，`oros-specification.tar` 摘要 `a3ca490200f32f7c9ae291e064326e78ca07b15ffc7dfc60ae3d7be50dbf34f7`。 | 14 篇规范、6 篇补充页、2 份许可／声明，各自保持原路径；22 个普通文件逐字节等同输入。归档不含本机用户名、组名、时间戳或扩展元数据。完整打包时从该轮冻结源码重新生成，不继承此摘要。 |
| `E-P3-004`（P3-02 CSV／TOML／config 契约评审修复与外部消费复验） | 同轮 `bash scripts/validate_packaging.sh <new-evidence-dir>`：`sources.sha256` 摘要 `96d3058cab355248acd72ceb03727a9a82036663e1cccafb563f8fe7760b5bd9`，`artifacts.sha256` 摘要 `bc3a81e4def83c39b6c82f85449d0b72c39c3da35ebd9ea071eba888ca3f1a51`；同源码 Daily manifest 摘要 `f1a135010d9af82a4daf0905fa58a8f4f36bf6521f3ac87f67d5b6b5c4c0a704`；`examples/tools`。 | 14 个打包消费目标全 `PASS`，Daily 102 场景全 `pass`；矩阵 45 `pass`、3 `partial`，无 `fail`／`unexecuted`。外部断言覆盖 CSV 重复表头物理行／引号字段限额，TOML 深度与文本限额、前导零及显式／隐式 dotted-table 身份区分，以及 config 同一组来源的显式顺序和遮蔽来源；CSV 表头位置查找现直接使用解析得到的位置，不再隐藏不可能缺失的索引。`config.deriving`、文件／异步 log sink、TOML 数组表／内联表仍未实现。 |
| `E-P2-024`（`SR-COPY`：流 lane 旧记录／同 key 异指针／同 native 指针重放隔离） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` manifest SHA-256 `df8fe8f088a5b4ee32e0ca8adc0018ac4d42dda28045a51f0a524cf451103e43`；`bash scripts/validate_packaging.sh <new-evidence-dir>`：源码 manifest SHA-256 `c2a33069175fbdbd9ab63c80e78f4a13cf4b9726ccf9a4caf4258d91806bf973`、制品 manifest SHA-256 `ede2b70dd45eddd0f421b228a017ded177a8d7047acfdfb3da56c754fef7ad95`。 | `stream-copy-records` `PASS`；Daily 场景全 `pass`，矩阵 45 `pass`、2 `partial`（M20 与 `SR-COPY`）、0 `fail`／`unexecuted`；退出码 3 仅因 partial。14 个打包目标 `PASS`。两个旧 key 记录与同 key 异指针记录均 ack/free、零伪 buffer getter，真实读继续完成；同一 native 指针被测试队列重放时，栅栏固定在再次匹配前，第三读已提交且在重放前后保持 pending／`XXX`／零 buffer getter，重放仅 ack/free 一次，之后第三读得到自身前缀。TCP 子视图写同时核对精确量与哨兵。`SR-COPY` 仍因缺复制循环计数和逐代完整事件链保持 partial。 |
| `E-P2-023`（`SR-READ-RETIRE`：Linux TCP／OS pipe 已消费前缀取消） | `bash scripts/validate.sh <new-evidence-dir>`：`sources.sha256` 摘要 `056fbee14d96eb2d3c1a3abbd78bf68e5c0202738e1a86dab16dded81bacfcf3`；`bash scripts/validate_packaging.sh <new-evidence-dir>`：源码清单摘要 `a6f11a537569a7b3a2bc9409b088493dd57d0add276986731854a6020e82d819`、制品清单摘要 `e1f05d1370c36f004f219615564261ca7a74c875620107790a2216eaf5170c84`；场景 `stream-read-stop`。 | 定向场景与完整 Daily 场景均 `PASS`，14 个生产消费打包目标 `PASS`；Daily 矩阵 45 `pass`、M20 `partial`、0 `fail`／`unexecuted`（退出 3 仅因 M20）。TCP 与 OS pipe 均断言空读 `Cancelled(0)` 且目的区未变；正读栅栏确认 native 消费 2 字节，操作在 syscall 后与 ack 后均未完成、目的区仍为 `XXX`；停止后得到 `Cancelled(2)`／`abX`，续读 `c`。TCP 同绑定反向写入 `z`；pipe 独立写端发 `d`，两端 fd 保持打开。 |
| `E-P2-018`（SR-WRITE TCP 证据；M6 断言去重） | `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 摘要 `246558fc2b0f1758491de24dd4018282ffd54f678835bad36fc8b300aa3f24e6`；定向场景 `stream-write-stop-partial`。 | Daily 86 场景全 `pass`；矩阵 42 `pass`、M20 `partial`、0 `fail`（脚本退出 3 仅因 M20）。`SR-WRITE` 门控完整写、真实 TCP 双哨兵子视图、post-send 栅栏后的 stop-winning `Cancelled(32768)` 与对端同前缀／EOF，并保留 `pipe-lane` 短写。移除非阻塞 no-data 快照，保留有序前缀后 EOF 断言；定向输出 `accepted=32768 transferred=32768 cancelled=true subview=xyz tail=none`。M6 移除 `deferred>=2` 门控后仍记录 `deferred=2`，`nm-m6-notify` `pass`。 |
| `E-P2-017`（SR 断言／门控对齐与 M6 通知计数栅栏） | `bash scripts/validate_packaging.sh <new-evidence-dir>`：`sources.sha256` 摘要 `39e1e3c84da60e34b5eebe6a4967ea876fe2ea96ae368512b535e565f2e73799`，制品摘要 `14759c6f2f42f7360efbbd8c279e52f65ba3c4ed03e05c409ae1216a86d8a7e7`；同轮 `bash scripts/validate.sh`：`sources.sha256` 摘要 `1216447abf7727b6c8b5a2e0348411942a6cf51f21d18d2fee4c2bbadbf4c6bf`。 | 打包 14 项 `PASS`；Daily 85 场景全 `pass`，矩阵 42 `pass`、M20 `partial`、0 `fail`。`SR-WRITE` 门控 `stream-write-progress` 完整写与 `pipe-lane` 真实短写；TCP sentinel／取消短写仍未覆盖。`SR-EOF` 用 Latch 与 `isCompleted=false` 代替 sleep。`SR-CLOSE` 用 fd 复用验证关闭后描述符不被二次释放，不扩生产 API。`SR-BIND` 拒绝数由实际拒绝分支累加；`SR-OWNER` 验证 `bindStream`／`bindFile` 跨入口拒绝。`SR-HALF` 门控 AF_UNIX、TCP 与 pipe 的半关闭证据，`SR-HALF-STOP` 仍未覆盖。`SR-EXIT` 通过停止屏障断言 30 项检查及 `quiescent=1 joined=1 destroyable=1`。`nm-m6-notify` 改为先等两个 `WakeDeferred` 事件再等待读完成；定向场景与最终 Daily 均通过。 |
| `E-P2-016`（矩阵纳入流义务；F6 fixture 竞态；§3.5 措辞） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `0b593094f117dc7208a98462504b5db0ea4534f0fddffd4b9e950fbbdce88dea`，制品摘要 `d29f082dd4fa2052501e44b8b6dd9dbda672f230ec53eb0e923794f990a6e9a2`；同轮 `bash scripts/validate.sh` 85 场景。 | 十四项打包 `PASS`；Daily 85 场景全 `pass`；矩阵 **41 `pass`**、M20 `partial`、0 `fail`（新增 `SR-BIND`／`SR-EOF`／`SR-WRITE`／`SR-HALF`／`SR-CLOSE`／`SR-EXIT` 六行）。**矩阵：** 流义务作为独立 profile 进入 `scripts/matrix.py`，不塞进 M1–M36（那是文件最小验证编号）。每行绑定场景名、必需日志行与说明；场景缺失记 `unexecuted`，运行但事件缺失记 `fail`，因此回退会让矩阵变红——实测删掉 `exit-lane` 行后 `SR-EXIT` 变为 `unexecuted`，矩阵不再全绿。**F6（fixture 竞态）：** `ol_test_break_wake` 原先同时关闭唤醒通道的读端与写端，而 poll 线程在锁外读 `wake_pipe[0]`，存在「close 与 poll 并发」的窗口。现只关闭写端——足以让每次唤醒确定性失败，读端保留到 `release`，此时已无并发 poll。**§3.5 措辞：** 原表格写「`causes` 只用于 `Error(kind)`」，与 §5.1「顶层 `Cancelled` 带 causes」冲突。现改为「按发生顺序保留本层观察到的原因」，并补一句：std `Error(kind)` 与流普通 I/O 失败的首因-后到模型是两种合规来源、不互相替代，文件 lane 保持既有表示。 |
| `E-P2-015`（检视 F8／F1／F2／F4／F7／F5 修复，**六个真实缺陷**） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `dcb8903d230acacc95d25dfb41b0ba57192d8769327029626f508035eb3069f0`，制品摘要 `d29f082dd4fa2052501e44b8b6dd9dbda672f230ec53eb0e923794f990a6e9a2`；同轮 `bash scripts/validate.sh` 85 场景。 | 十四项打包 `PASS`；Daily 85 场景全 `pass`；矩阵 35 `pass`、M20 `partial`、0 `fail`。**F8（P1，基线已有，ASan 复现）：** `ol_stream_submit` 解锁后调 `ol_sengine_wake`，此时 `release` 可已释放引擎；ASan 报 `READ of size 4 in ol_sengine_enter ... in ol_stream_submit`。**引用计数不足以修复**——调用者可在取引用前被调度走。改为 `release` 只退役资源并置 `closed`、新增 `ol_stream_engine_destroy` 才真正释放，`destroy` 在仍有在途调用时返回 `-EBUSY`。**F1（P2）：** `stop` 曾在 `done_count==0` 上无限等待——调用方不取记录就永不返回（最小程序复现挂起）。改为屏障只等**未决**请求与未 ack 记录；已决定仍排队的记录在停止时记为 `abandoned`，`release` 不再等待它们。**F2（P2）：** `forIOFailure` 允许空洞与超量；现工厂拒绝空洞与前缀超量，`publish` 侧也校验「成功不得带原因、子原因不超顶层」。**F4（P2）：** `ol_stream_quiescent()` 是谓词却锁存单调 stage，空闲观察后再次提交仍报 `QUIESCENT`；改为纯谓词，stage 只由 `stop` 推进。**F5（P2，基线已有）：** 无数据请求时空转；3 个空闲引擎 1 s 耗 2.987 s CPU。改为在唤醒 fd 上按轮次超时阻塞，实测 0.001 s。**F7（P3）：** 委托后 `ol_stream_submit` 失败分支缺 `ol_stream_request_free`，泄漏请求与端点引用；已补。**顺带修：** 唤醒失败原先只在 `send` 失败时锁存，`wake_pipe[1]` 已关闭时提前返回且不锁存——两者都表示通道不可用，现统一锁存。**文件 lane 回退：** 按 §6「文件观察结果不变」恢复 `Completion(..., wakeError:)`，M24 恢复断言 `Cancelled(2)`／`nativeStatus == 5`／`causes` 为空，保留真实 `ab` 前缀与单次结算。**流 lane 补同代原因：** `ol_stream.c` 新增请求级首因与两条有序后到原因，在 `ol_sreq_finish` **封存**（不做事后补写）；`ol_sreq_settle` 在停止胜出且尝试返回真实错误时保留该错误为后到原因；成功先锁存则清空原因。`stream.cj` 在复制与 ack 前校验并转交（原因计数、子进度不超顶层、成功不带原因）。**移除误放场景：** 原 `late-causes` 跑的是文件路径，已删除；同代原因改由 `notify-lane` 在流 lane 上断言（首因与后到原因取值不同、后到原因为 0 进度）。 |
| `E-P2-014`（`SR-LATE-CAUSE` 交付侧，**该条作废并部分并入 `E-P2-015`**） | 首轮记录声称补了流 lane 的交付，实际只补了文件 lane，而文件 lane 按 §6 必须保持观察结果不变。交付机制（`ioFailure()` 物化原因、工厂与 `publish` 校验）保留；文件 lane 已回退，流 lane 的每代原因由 `E-P2-015` 实现。 |
| `E-P2-013`（SR-EXIT：native 退出握手分阶段可观测） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `301984299d5e8197bdd9b010fdadacd6a564644af4ea5f0534f5665ef0e3305e`，制品摘要 `311b1ad8d6244ec7f2ea184c3c55473d8a4593f27db22d41a4ca1c9654c7b24b`；同轮 `bash scripts/validate.sh` 85 场景。 | 十四项打包 `PASS`；Daily **85** 场景全 `pass`（新增 `exit-lane`，25 项断言）；矩阵 35 `pass`、M20 `partial`、0 `fail`。**实现**（[`src/platforms/linux/native/ol_stream.c`](../../src/platforms/linux/native/ol_stream.c)）：原先 `ol_stream_engine_free` 一步 join 并 `free`，中间状态观察不到，「可销毁」永远无法被任何调用者读到。现拆为四段：`QUIESCENT`（无待处理、无未取、无未 ack）、`JOINED`（poll 线程已 join）、`DESTROYABLE`（登记清空、credit 归还、线程已退出）、释放；新增 `ol_stream_exit_stage`／`ol_stream_quiescent`／`ol_stream_engine_stop`／`ol_stream_engine_ready_to_release`／`ol_stream_engine_release`，`ol_stream_engine_free` 保留为整套握手。`take` 计入 `unacked`、`ack` 递减，因此屏障要求**已消费**而非仅已出队。`release` 在未取得 `DESTROYABLE` 时返回 `EBUSY`，不会跳过证据直接释放。**修正的一处顺序错误：** 最初先等屏障再置 `stopping`，会死锁——在途请求只能由随后的 stop 退役，屏障永远不满足；已改为先停接纳再等屏障。**探针** [`tests/consumer/native/exit_probe.c`](../../tests/consumer/native/exit_probe.c)：逐阶段读取 stage，覆盖「已取未 ack 不算静默」「queued 不算静默」「静默时线程仍在运行」「JOINED 不等于 DESTROYABLE」「未确认前 release 被拒且 stage 不回退」「确认后才可释放」。**变异验证：** 让 stop 直接置 `DESTROYABLE` → 4 项断言失败。 |
| `E-P2-012`（整体复审：两个真实缺陷已修） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `91813955d3b69d720ba9e4e08cdbe875e7ed5bd5ae7b20e2382ab577ff35c925`，制品摘要 `bbea8779cb0c83a146fe71be166726bdc2d95e08b445774aba3cd4d86ae3af62`；同轮 `bash scripts/validate.sh` 84 场景。 | 十四项打包 `PASS`；Daily 84 场景全 `pass`；矩阵 35 `pass`、M20 `partial`、0 `fail`。**缺陷 1（`ol_stream.c`，ASan 确认的 heap-use-after-free）：** `ol_sengine_round` 先调 `read_once`/`write_once`，其中 `ol_sreq_finish` 把请求投进完成队列，**之后**才 `ol_sengine_unlink` 从待处理队列摘除。托管线程可在这两步之间 `take`+`ack`+`free`，poll 线程随后写已释放的 `r->q_next`。ASan 复现：3000 轮 take/ack/free 压力下 `heap-use-after-free ... in ol_stream_submit`（释放栈为 `ol_sreq_destroy`）。**修复：** 改由 `ol_sengine_post` 在**同一临界区**内先摘除再入完成队列；删除事后 `ol_sengine_unlink`。修复后同一压力测试 `stress done`、ASan 零报告。**缺陷 2（`src/platforms/linux/src/stream.cj`，委托后提交失败不结算）：** `host.delegate` 成功后若 `ol_stream_submit` 返回非零，代码仍调 `host.decideBeforeDelegation`；而宿主在 `a.delegated` 为真时抛 `IllegalStateException`，请求既不结算也不归还，槽位与额度永久泄漏。**修复：** 新增 `ol_stream_request_decide`（权威侧一次决定），委托路径改走「权威决定 → `publish` 封存 → `authorityRetired` 归还」；非委托路径不变。探针新增三条断言：权威可决定未提交请求、状态可读、二次决定被拒。**复审方法：** 先读 `code-review` 规则，再对四条 C 探针跑 TSan（零报告）与 ASan 压力；TSan 未发现缺陷，ASan 压力测试发现了缺陷 1。缺陷 2 由源码走查 `delegate`→`submit` 顺序发现。 |
| `E-P2-011`（RST 读分类契约） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `a4e76b7b380ec4d6283914353a639e2012dca12365e871ccab9ffc2b2f753479`，制品摘要 `f60f2428e18bd390f4a618e733a076dc424d4472add016afb182b63e2c3717b8`；同轮 `bash scripts/validate.sh` 84 场景（`tcp-lane` 20 项断言）。 | 十四项打包 `PASS`；Daily 84 场景全 `pass`；矩阵 35 `pass`、M20 `partial`、0 `fail`。**契约写入** [`docs/oros/native-io.md` §3.9](../oros/native-io.md)：EOF、重置与错误三类分开，不得合并；有序关闭后 `read=0` 才是业务 EOF；`RST` 是 I/O 失败并保留 `ECONNRESET` 与 `transferred=0`；**已排队前缀先交付再报错**，不得为统一成错误而丢弃前缀、也不得为统一成 EOF 而吞掉重置。**Linux 实测依据：** RST 前有 `ab` → `read1=2`、`read2=-1 ECONNRESET`；RST 前无数据 → `read1=-1 ECONNRESET`、`read2=0`。**此前判断有误：** 上一轮 `tcp_probe` 得到 `status=0 count=0` 被记为「未固定」，实际是那条连接**先经历过 FIN 半关闭**，重置被屏蔽，测错了对象。改用两条全新的 RST 连接后，实测本实现本就返回 `104`，实现无缺陷；缺陷在判据。**探针修正：** 删除同时接受 `ECONNRESET` 与 `0` 的模糊断言，改为两条独立断言（无数据 → `104/0`；有数据 → 先 `0/2` 再 `104/0`）。 |
| `E-P2-010`（通知硬故障下的流收尾：`notify-lane`，**修出真实缺陷**） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `8a8aa76d3cd0f6364922c30b54d0428b0fa62ec7a6b5c54c22feb522f220a049`，制品摘要 `f60f2428e18bd390f4a618e733a076dc424d4472add016afb182b63e2c3717b8`；同轮 `bash scripts/validate.sh` 84 场景。 | 十四项打包 `PASS`；Daily **84** 场景全 `pass`（新增 `notify-lane`，20 项断言）；矩阵 35 `pass`、M20 `partial`、0 `fail`。**修出的缺陷：** 流 lane 的唤醒通道原来是 `pipe2`，`ol_sengine_wake` 用裸 `write` 且**运行在调用方线程**；poll 线程里的 `SIGPIPE` 掩码对它无效。实测：向读端已关闭的管道写 1 字节 → 进程以 `SIGPIPE` 终止（`rc=141`）。**修复**（[`src/platforms/linux/native/ol_stream.c`](../../src/platforms/linux/native/ol_stream.c)）：唤醒通道改为 `socketpair(AF_UNIX, SOCK_STREAM)`，写入改用 `send(MSG_NOSIGNAL)`；非 `EAGAIN`／`EINTR` 的失败锁存为 `notify_broken`（持锁写入）而不是致命；poll 线程容忍读端已关闭（`fd=-1` 仍参与 poll，按轮次超时继续 drain）；`ol_stream_engine_free` 不再对已关闭的读端重复 `close(-1)`。**探针** [`tests/consumer/native/notify_probe.c`](../../tests/consumer/native/notify_probe.c)：关闭唤醒通道读端后，连续三次提交仍各自完成并到达对端，缺省状态从 `notify-broken=0` 变为 `1`，引擎仍能 join 并释放。**变异验证：** 把 `send(MSG_NOSIGNAL)` 换回裸 `write` → 探针被 `SIGPIPE` 终止，`rc=141`。**范围：** 只覆盖流 lane 自身唤醒通道；文件 lane 的 loopback 通知桥另有 `ne12-init`／`disconnect` 等既有证据，本次未改。 |
| `E-P2-009`（OS pipe 端到端：`pipe-lane`） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `04bfb4a2be8ff8602ee5d66b00f70bbc6bae62b368ef84189d9e462c773a7228`，制品摘要 `50a43c6539f7c31f5d1709693da08ab5ccb178bfd8553e21cd5cd0376e36ac95`；同轮 `bash scripts/validate.sh` 83 场景。 | 十四项打包 `PASS`；Daily **83** 场景全 `pass`（新增 `pipe-lane`，22 项断言）；矩阵 35 `pass`、M20 `partial`、0 `fail`。**新增** [`tests/consumer/native/pipe_probe.c`](../../tests/consumer/native/pipe_probe.c)：`pipe2(O_NONBLOCK|O_CLOEXEC)` 两端各按只写／只读剖面装配，覆盖：`PIPE_BUF` 之上的真实部分写（`0 < 4096 < 8192`，对端收到同一前缀且内容正确）、半关闭释放本端写端并让对端见 EOF、已释放写端上的新请求被拒（`EBADF`）、读端在最后一个写端关闭后才得到 `status=0 count=0`、两端幂等关闭。**实测澄清（非缺陷）：** Linux 非阻塞管道只有在空闲空间**达到 `PIPE_BUF`** 时才对外超额写返回部分量；空闲 1024／2048 时 8192 的写返回 `EAGAIN` 且不下笔。最初探针只腾出 `PIPE_BUF/4`，因此看不到部分写，是夹具假设错误。**夹具自身的两个缺陷也已修正：** 跳过填充数据时按 `sizeof(drain)` 读取会连带吞掉已接受前缀（现按剩余量限长）；把负的 `read` 返回值转 `size_t` 会变成极大值（现先判正）。**变异验证：** 让 pipe 半关闭不释放写端 → `PIPE PROBE FAIL`。 |
| `E-P2-008`（真实 TCP 端到端：`tcp-lane`） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `174f67121d3a58237139d37df4e8a013d1b67e22ae513aba02e75df252f5e77a`，制品摘要 `272fd5aca8033025cb9bb98287421cdce31a97a7bdf2ab2cb35fb65cd4d9792e`；同轮 `bash scripts/validate.sh` 82 场景。 | 十四项打包 `PASS`；Daily **82** 场景全 `pass`（新增 `tcp-lane`，17 项断言）；矩阵 35 `pass`、M20 `partial`、0 `fail`。**新增** [`tests/consumer/native/tcp_probe.c`](../../tests/consumer/native/tcp_probe.c)：在 127.0.0.1 上真实 `socket`／`bind`／`listen`／`connect`／`accept`，两端都经 `ol_stream_from_fd` 装配，覆盖此前只用 `socketpair(AF_UNIX)` 测不到的路径：双向字节传输、`shutdown(SHUT_WR)` 跨真实连接传播为对端 EOF、对端半关闭后本端仍可写、`SO_LINGER=0` 制造 RST。夹具辅助函数（`ol_test_tcp_listen`／`accept`／`connect`）只在 `-DOL_TEST_PROBES` 下编译，生产归档仍只有 `ol_stream.o` 的生产入口。**变异验证：** 把 socket 写的 `send(MSG_NOSIGNAL)` 换成 `write` → 探针被 `SIGPIPE` 终止，`rc=141`，无 `TCP PROBE PASS`。**一处未固定的判据：** RST 之后的读返回 `status=0 count=0`（EOF），探针同时接受 `ECONNRESET`，因此该断言**没有**区分“重置被当作正常 EOF”。这一点记录为缺口，不写作已验证。 |
| `E-P2-007`（R2：`LinuxCombined` 组合入口，文件与流共享一个宿主） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `df9dcaf08105f14b7a18309bc7826614462d547bde6151f4cc5b8187b5de3808`，制品摘要 `678e1d17c4b8fc42037226e28bca399e2dc055436f92787eb505aff0f5bf42aa`；同轮 `bash scripts/validate.sh` 81 场景。 | 十四项打包 `PASS`；Daily **81** 场景全 `pass`（新增 `stream-mixed-credit`／`stream-mixed-bind`／`stream-mixed-exit`）；矩阵 35 `pass`、M20 `partial`、0 `fail`。**实现** [`src/platforms/linux/src/combined.cj`](../../src/platforms/linux/src/combined.cj) `LinuxCombined`：内部创建唯一 `ProviderEngine`，文件 driver（`LinuxEngine` 新增 `host:` 构造）与流 driver（`LinuxStreamEngine(host)` 新增构造）分别 `bindFile`／`bindStream`，各自保留 worker 池与 poll 线程；两侧就绪后才发布，第二个失败则逆序回滚并等首个线程退出。驱动新增 `shutdown(owner!)`：组合入口独占宿主，`host.shutdown()` 只调用一次，随后两侧各自等自己的 native join 确认。**场景：** credit——流占住唯一 ordinary credit 时文件侧 `Busy(0)`，释放后同一调用成功；bind——`maxBindings=1` 时第二个绑定 `Busy`，且被拒的端点仍归调用方（对端写入仍可达）；exit——两侧各有在途请求时并发调用两次 `shutdown()`，两者都在两侧 join 确认后返回，在途读以 `Closed` 退役。**变异验证：** 让流 driver 自建私有宿主 → 三个混合场景全部失败（`fail:1`／`fail:1`／`fail:124`）。**未做：** 真实 TCP 连接、OS pipe 端到端、通知硬故障下的混合收尾、`SR-EXIT` 的 native join 事件序列观测。`P2-03` 仍未签收。 |
| `E-P2-006`（R1：`publish` 只封存、`authorityRetired` 归还并公开完成，文件与流共用） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `2826632d6fb11387d329d6313ecb10269807e2e4372e58e1fb03884c9345b92b`，制品摘要 `be6111a92c56b57d026d616bab579f5c8587abe1180e957bdc82ceef40344644`；同轮 `bash scripts/validate.sh` 78 场景。 | 十四项打包 `PASS`；Daily **78** 场景全 `pass`（新增 `m11-seal`／`m36-reissue`）；矩阵 35 `pass`、M20 `partial`、0 `fail`。**宿主改动**（[`src/core/src/io/engine.cj`](../../src/core/src/io/engine.cj)）：委托请求的 `publish` 只把结果放进 `Admission.sealed` 并关闭停止路由，不再置 `published`；`authorityRetired` 在同一锁内先归还槽、credit、字节额度（`returnBudget`），再取走 `sealed`，锁外交付公开完成并退役作用域。非委托路径不变（`publish` 直接归还并交付）。**新回归：** `m11-seal` 用 `LinuxProbe.AfterPublish` 停在封存窗口，断言此刻 `isCompleted=false`、封存后登记的第四观察者也不得先返回，放行后四个观察者结果一致；`m36-reissue` 在同一个任务、同一个作用域内，`await` 返回的下一行立即续发，断言 `ordinaryCompletions=1` 下不被 `Busy` 拒绝。**变异验证：** 把委托分支改回「`publish` 即置 `published`」→ `m11-seal` 等 38 个场景 `fail:124`，共 61 行、38 个超时。**结论：** R1 的 `ack < 封存 < 归还 < 公开完成` 现在由宿主强制，`SR-AUTHORITY`／`SR-COMPLETE-ADMIT` 的文件与流路径共用同一实现。R2（混合装配）未做。 |
| `E-P2-005`（`P2-03` 托管流适配器与端到端） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `b0016ef453174f7fa3893d48d024b9edb1709f6606043429023f6e1871beb6a0`，制品摘要 `32ac9b5aa3bb29650c89c9a56d273a9eaa013bff3dd119cde12459ae7321160b`；同轮 `bash scripts/validate.sh` 75 场景。 | 十四项打包 `PASS`；Daily **75** 场景全 `pass`（新增 `stream-read-eof`／`stream-write-progress`／`stream-half-close`／`stream-close-join`）；矩阵 35 `pass`、M20 `partial`、0 `fail`。**实现** [`src/platforms/linux/src/stream.cj`](../../src/platforms/linux/src/stream.cj)：`LinuxStreamEngine`（adopt 已连接 fd、单 dispatcher、按 key 匹配记录并用指针身份二次校验）、`LinuxStreamBinding`／`LinuxStreamAdapter`、`StreamAuthority`（停止即许可仲裁）。**修出两个真实缺陷：**（1）`ol_stream_release` 检查 `refs > 0` 就返回 `EBUSY`，但**句柄引用从未递减**，导致端点永远无法释放——现由 release 递减句柄引用、最后一个 ack 释放对象；（2）适配器 `publish` 只调用 `host.publish` 而**漏掉 `host.authorityRetired`**，委托请求的 slot 与额度永不归还，`shutdown` 永久等待——现按是否已委托补上归还。第二个缺陷的定位过程：三个数据场景全部超时且日志为空，先加 stderr 诊断确认 `settle` 已发生，再对照 `Pending.publish` 的配对调用找到缺失项。变异验证：删掉 `authorityRetired` → 三个数据场景 `fail:124`，`stream-close-join` 仍 `pass`（关闭不委托）。<br>**R1 修订后本证据的边界：** [provider-resource-kinds §11](../oros/provider-resource-kinds.md) 记录的 R1 要求 `ack < 封存 < 权威归还 < 公开完成`；本适配器是 `publish` 之后才 `authorityRetired`，即“先公开后归还”，**不符合**该修订。因此 `E-P2-005` 只认证 EOF、精确量、半关闭范围与幂等关闭，**不**认证 `SR-AUTHORITY`／`SR-COMPLETE-ADMIT` 的 R1 时序；这两项按文件既有描述仍为“新契约未实施”。要闭合它们必须改宿主 `publish`／`authorityRetired` 的提交顺序（文件与流共用），属于下一次独立改动。**未做：** 真实 TCP 连接（当前 `socketpair(AF_UNIX)`）、OS pipe 端到端、通知桥在流场景下的合并与断连、`SR-BUDGET`／`SR-ALLOC` 的定向交错。`P2-03` 未签收。 |
| `E-P0-010`（制品可复现与去本机路径，**修出真实缺陷**） | `bash scripts/validate_packaging.sh <new-evidence-dir>` 连跑两次于不同目录；制品摘要 `87919d57d5233bb6b164d6b1fb224b9cf230dbc40b8b98cea3ec14ca8cf44220`；`sources.sha256` `83b1c4a8cb13f6b137082d204e2601cd229cb5ddfbb518e53e5431c3ee92eb73`。 | 十四项打包 `PASS`；Daily 71 场景全 `pass`；矩阵 35 `pass`、M20 `partial`。**发现的缺陷：** 每次运行的制品摘要都不同，且二进制内嵌 23 处本机绝对路径，其中含证据目录绝对路径。根因有两处：`cjc` 把每个声明的源文件绝对路径写入 `.rodata`；`cc` 把源根写进 `DW_AT_name`、把**调用目录**写进 `DW_AT_comp_dir`。**修复：** 快照内每个 `cjpm.toml` 注入 `--trimpath=<snapshot root>`（仓库文件保持干净，因为该值必须是本机绝对路径）；`build_native.sh` 与 `scripts/validate.sh` 的 `cc` 增加 `-fdebug-prefix-map`（源根**和** `$PWD` 各一条，只映射一条仍会泄漏运行目录）；`ar rcsD` 去掉成员时间戳。新增断言：制品中不得出现 `$work/source`。**验证：** 两次独立运行于不同目录，27 项制品逐字节相同；`strings` 中的本机路径计数全部为 0。**此前所有 `artifacts.sha256` 摘要都不可复现**，只能作为该次运行的记录，不能跨运行比较。 |
| `E-P2-004`（`P2-03` native 流读写路径：`ol_stream.c`） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `83b1c4a8cb13f6b137082d204e2601cd229cb5ddfbb518e53e5431c3ee92eb73`，制品摘要 `87919d57d5233bb6b164d6b1fb224b9cf230dbc40b8b98cea3ec14ca8cf44220`；同轮 `bash scripts/validate.sh` 71 场景。 | 十四项打包 `PASS`（归档成员断言改为精确集合 `ol_native.o ol_stream.o`，制品摘要改为从消费列表派生）；Daily **71** 场景全 `pass`（新增 `stream-lane`）；矩阵 35 `pass`、M20 `partial`、0 `fail`；`stream-lane` 31 项探针断言全 `ok`。**实现** [`src/platforms/linux/native/ol_stream.c`](../../src/platforms/linux/native/ol_stream.c) + [`ol_stream.h`](../../src/platforms/linux/native/ol_stream.h)：单 poll 线程、有界队列与完成队列；`tryClaim` 与 `offerStop` 在请求自有互斥上原子竞争，一次许可只授权一次系统调用，`poll` 就绪与停止快照都不是许可；`EAGAIN`／无进度 `EINTR` 撤销许可且不决定结果，正数前缀／真实 EOF／终态错误才决定并保留实量；socket 写用 `send(MSG_NOSIGNAL)`，poll 线程阻塞 `SIGPIPE`，对端断开是 `EPIPE` 返回值而非进程信号；`shutdownWrite` 对 socket 是 `shutdown(SHUT_WR)`，对 pipe 是释放本端写端，读方向保持存活；`close` 只释放一次并记录真实释放的 fd。**探针** [`tests/consumer/native/stream_probe.c`](../../tests/consumer/native/stream_probe.c) 用 `socketpair` 直接驱动 ABI，覆盖：空 socket 不决定读、2 字节前缀、真实 EOF 为成功 0、写实量 3、停止先胜 `Cancelled(0)`、半关闭后对端见 EOF 且本端读方向存活、关闭释放正确 fd、引擎可回收。**变异验证两条均被捕获：** 把 `EAGAIN` 当 EOF → 4 项 FAIL（空 socket 立即以 0 结算）；把半关闭实现成整端关闭 → 半关闭之后的读全部 FAIL（`read after half-close allocated`）。第二次变异最初让探针收到 `SIGPIPE` 直接死亡（rc=141），修正探针 `signal(SIGPIPE, SIG_IGN)` 后变为可诊断的 FAIL。**未做：** `src/platforms/linux/src/stream.cj` 托管适配器、`SR-CONTEXT` 之后的宿主运行义务、TCP 真实连接（当前用 `socketpair` 的 `AF_UNIX` 流）、OS pipe 端到端；`P2-03` 不因此签收。 |
| `E-P2-003`（`P2-03` 宿主侧：流装配与剖面投影，`SR-BIND`／`SR-OWNER`／`SR-SURFACE`） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `26863b91e45ef4a212b17de7de0d9e482d8f5cc8179f1735d4753d737795d7bb`，制品摘要 `cf13696f012548d5b0de78b26890712d81b26501c09b11480151d98f0566a53f`；同轮 `bash scripts/validate.sh` 70 场景。 | 十四项打包 `PASS`；Daily **70** 场景全 `pass`（新增 `stream-bind`）；矩阵 35 `pass`、M20 `partial`、0 `fail`。**契约增量**（`src/core/src/io/contracts.cj`）：`OperationRequest` 追加 `ShutdownWrite`；新增 `AsyncReader`／`AsyncWriter`／`DirectReader`／`DirectWriter`／`AsyncStreamWriter`／`DirectStreamWriter`；`CapabilitySet` 新增 `StreamReadOperations`（1\|256）、`StreamWriteOperations`（4\|512\|256）、`StreamDuplexOperations`（1\|4\|512\|256）；`Completion.forIOFailure` 用三个内联后到原因槽，不分配数组。**宿主增量**（`src/core/src/io/engine.cj`）：`ResourceKind`（`File`／`StreamRead`／`StreamWrite`／`StreamDuplex`）由装配入口决定，不从位集反推；`FileState.slots` 改为按方向分槽（文件 1 个，双工 2 个），`ordinaryRefusal`／`start`／`returnBudget`／`publish`／`terminal`／`shutdown` 全部按槽路由；`reservedBytes` 在双工下按 `floor(total/2)` 与余数拆分；`bindStream` 要求**精确匹配**三种剖面之一，缺项、多余位（如 `Seek`）、未知高位、非法额度都在 `attach` 之前抛 `IllegalArgumentException`；`AsyncStream.reader`／`writer` 按剖面投影为 `Option`，单向端另一侧为 `None`。**文件路径回归：** 69 个既有场景零改动全过，`fs-share` 的 `Busy(0)`、`shared-slot` 单槽、`initial-position` 游标都保持。变异验证两条均被捕获：把精确掩码改为超集匹配 → `stream-bind fail:1`（`expected IllegalArgumentException: file mask`）；两个方向恒为 `Some` → `stream-bind fail:1`（`SR-SURFACE: a read end exposes a writer`）。**未做：** native 流后端（`ol_stream.c`）、`src/platforms/linux/src/stream.cj` 适配器、以及 `SR-CONTEXT` 之后的全部运行义务；`P2-03` 不因此签收。 |
| `E-P3-003`（`oros.url` RFC 3986 解析与渲染） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `992b1c02629c453e25c02ba288abb7170e101a5083904e7245d9b2bd267f2aca`，制品摘要 `a65712f5bfd4dcf4e979f104c04c72f08e0bae8943f16e452f1bd1f469031161`；同轮 `bash scripts/validate.sh` 69 场景。 | 十四项打包 `PASS`（新增 `url`）；Daily 69 场景全 `pass`；矩阵 35 `pass`、M20 `partial`。实现见 [`src/core/src/url/url.cj`](../../src/core/src/url/url.cj)：`Url`、`parse`、`render`、`UrlError`。消费方 [`examples/url`](../../examples/url/src/main.cj) 断言 11 行组件表（含相对引用、仅查询、仅片段、空串、IPv6 字面量、`mailto`、空端口）、「空查询/片段」与「无查询/片段」可区分、4 类拒绝（端口 >65535、非十进制端口、未闭合 IPv6、IPv6 后多余字符）、数字开头不是 scheme、百分号解码必须显式调用。变异验证两条：去掉端口上界 → `rc=1`；把空查询丢弃成 `None` → `rc=1`。**范围：** 只做解析与渲染，不含相对解析（resolve）、规范化、百分号编解码的自动应用；`oros.http`／`oros.net` 未开始。 |
| `E-P1-023`（`oros.fs` 文件端到端：`FS-OPEN` 成功半边／`FS-PROGRESS`／`FS-SHARE`／`FS-CLOSE`） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `516c7ee5519ff09e2903e55570c3eef689f831b995bf3582211c578e2c2bbd22`，制品摘要 `814d1fe5ae482c08ddabbd545ff9a2fa85ec948bfe9a11aed6e82eb10d084af9`；同轮 `bash scripts/validate.sh` 场景日志。 | 十三项打包 `PASS`；Daily **69** 场景全 `pass`（新增 `fs-open`／`fs-share`／`fs-progress`／`fs-close`）；矩阵 35 `pass`、M20 `partial`。新增 [`src/platforms/linux/src/fs_backend.cj`](../../src/platforms/linux/src/fs_backend.cj) `LinuxFileBackend`：适配器声明 `supportedModes = [ReadWrite]` 并只接受该模式；`oros.fs` 本身仍不 import `oros_linux`，装配点由调用方提供。场景见 [`tests/consumer/src/fs_matrix.cj`](../../tests/consumer/src/fs_matrix.cj)。**`FS-SHARE` 修正了一个错误假设：** 我最初让 `ReadSeq` 与 `ReadAt` 并发，期望二者共享槽并行；实际二者同属 `Direction.Read`，同方向第二个请求按设计返回 `Busy(0)`（`p2`/`p2` 日志 `status -4`）。改为分别断言：跨 facade 共享游标（`cursor=4`）、定位读不移动游标、同方向第二请求 `Busy(0)`。变异验证两条：把后端 `supportedModes` 虚报为含 `ReadOnly` → `fs-open fail:1`（「the Linux backend overstated its modes」）；`closeResult` 丢弃停止类 → 既有 `close-results`／`close-upgrade` 同时 `fail:1`。**记录一处限制：** 库只校验后端声明，不校验声明是否真实，因此 `fs-open` 补了针对 `LinuxFileBackend` 的声明断言。 |
| `E-P1-022`（`oros.fs` 纯库面：`FS-ABSENT`／`FS-OPEN` 拒绝半边／`FS-PURE`） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `42b210999cd53461e50e037d58b506aacd3e06f08706576acb6fedfbfcfaf3d8`，制品摘要 `2809c8afb36e53682972c0637162654531de46ecd0746a687fa4c5a62123e071`；同轮 `bash scripts/validate.sh` 65 场景。 | 十三项打包 `PASS`（新增 `fs`，无 provider 符号、无 native 共享库）；Daily 65 场景全 `pass`；矩阵 35 `pass`、M20 `partial`。实现见 [`src/core/src/fs/fs.cj`](../../src/core/src/fs/fs.cj)：`OpenMode`、`FileResource`、`FileBackend`、`openWith`。**设计修正两处**（原设计不可实现）：`openWith` 的后端参数改为 `Option<FileBackend>`，使「后端缺失」成为可断言的公开结果；`FileBackend` 增加 `supportedModes`，模式检查由库在 `open` **之前**执行，而不是靠后端自觉——否则无法证明拒绝发生在打开之前。消费方 [`examples/fs`](../../examples/fs/src/main.cj) 断言：`None` 报 `kind=Other` 且消息含 backend、5 种未声明模式全部拒绝且 `open` 计数为 0、已声明模式到达后端。变异验证两条均被捕获：把未支持模式静默降级为 `ReadWrite` → `rc=1`；把缺失后端消息改成 `No such file or directory` → `rc=1`。**未做：** `FS-OPEN` 成功半边、`FS-PROGRESS`、`FS-SHARE`、`FS-CLOSE` 依赖 `P1-10` 的叶子文件资格，仍为缺口。 |
| `E-P1-021`（`oros.fs` 设计规范） | 文档：[docs/oros/fs.md](../oros/fs.md)。**设计产物，无实现、无证据**；不改变 `release-ledger.md` 的可用范围。 | 确定 `oros.fs` 只做一件事：把 `oros.io` 的能力接口接到真实文件系统资源上。目录创建／枚举、`FileInfo`、`canonicalize`、临时资源、符号链接直接用 `std.fs`（SDK 已公开 `File`／`Directory`／`Path`／`FileInfo`／`createTemp`／`OpenMode`），不重建、不重包装（D-001／D-002）。公开面只有 `FileBackend`、`OpenMode`、`FileResource`、`openWith`；`FileResource` 不设 `close()`，关闭只经 `FileViews`，避免两个释放入口。**已核对的后端差距：** 唯一已获资格后端只用 `open(O_RDWR\|O_CLOEXEC)` 打开已存在文件，故只接受 `OpenMode.ReadWrite`，其余五种模式在打开前拒绝而不是降级（降级会让 `CreateNew` 覆盖既有文件）。六项验收义务 `FS-OPEN`／`FS-PROGRESS`／`FS-SHARE`／`FS-CLOSE`／`FS-PURE`／`FS-ABSENT` 全部未做；watch／mmap／锁明确排除。 |
| `E-P1-020`（首个停止类胜出的可区分回归） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `db036ede68af42c4b7203fb7792f33896ce1b07b8805516937dfe1523fd13fa4`，制品摘要 `2ec084d62e6e40b204c793f6d426f1bed3646e636ad31145800f0bf7b0d65e7f`；同轮 `bash scripts/validate.sh` 的 `stop-kind-order.log`。 | 十二项打包 `PASS`；Daily 65 场景全 `pass`；矩阵 35 `pass`、M20 `partial`。新增 `stop-kind-order` 见 [`tests/consumer/src/main.cj`](../../tests/consumer/src/main.cj) `stopKindOrder`，两轮：（1）token 与 deadline 同时存活，先取消再到期，锁存 `Cancelled`；（2）请求尚未委托时 token 已取消、deadline 已过期，锁存 `Cancelled`。**为何原有断言不足：** `upstream` 每轮只启用 token 或 deadline 之一，故「有 deadline 就选 TimedOut」的实现能通过。变异验证：把 `requestStop` 的守卫分支改为「后到的 TimedOut 覆盖首个类」，`stop-kind-order` 降为 `fail:1`；恢复后 `pass`。 |
| `E-P1-019`（探针符号退出生产归档） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `9afc78927876c7978bbe5d3788074509d36678b1cf57cea71996d5d9f6b51569`，制品摘要 `68c354cf5b4faa347cb04d35ca119ac3c97eb79f55f0e7a75e0d1125ddfd9f00`；同轮 `bash scripts/validate.sh` 场景日志。 | 十二项打包 `PASS`；Daily 64 场景；矩阵 35 `pass`、M20 `partial`。`ol_engine_handshake_bytes` 移入 `#ifdef OL_TEST_PROBES`，`build_native.sh` 不定义该宏并新增 `nm` 断言；实测生产归档 `archive.symbols` 中该符号 0 处，注入归档 1 处，且 `ne12-init` 仍 `pass`（`consumed=8`、`retirement-ms=1`）。**范围：** 只迁出这一符号。`ol_engine_gate_*`、`hold_wake`、`break_notify`、`pending_done` 等仍被 `LinuxProbe` 的 FFI 直接引用，移出归档会使普通 `oros_linux` 消费方链接失败；要拆分它们，必须先给 Cangjie 侧建立 test-only 源文件选择。 |
| `E-P1-018`（I1–I7 历史映射） | 只读映射，复用 `E-P1-017` 同轮的 64 场景日志；未新增源码，源码摘要不变，`sources.sha256` 仍为 `e267407359cdf4ecd917e797c480a045a9d68cfd259e7711fa7b87f7fd205397`。 | 原映射记录了以下历史事件：I1 9 次 `submit` 对 9 次 `ack`（7 条数据请求各有 `publish` 追踪，2 条 close 经控制分支发布，该分支不打印追踪）；I2 `ack key=1` 先于 `publish key=1`；I3 `ack key=2` 先于 `read-copy key=2`；I4 每方向恰好一次中转复制；I5 `ack key=1 status=5 count=2` 保留真实 2 字节；I6 业务额度占满时控制仍被接纳并独立结算；I7 `joined=0 not-destroyable` → `still-not-destroyed` → `joined=1 destroyable`。  **历史映射。** I1–I3 的旧 `ack`／`publish`／复制行不能证明现行退役与公开次序；[发布账本](../oros/release-ledger.md#i1i7-逐项证据入口)另列现行判据。 |
| `E-P1-017`（NE12 初始化中途停止） | `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 摘要 `e267407359cdf4ecd917e797c480a045a9d68cfd259e7711fa7b87f7fd205397`；同轮 `bash scripts/validate_packaging.sh` 制品摘要 `05e069866ebadd90383d36fd8330925d127d29ea385a1467af3bbe61759a5e22`。 | 十二项打包 `PASS`；Daily 64 场景；矩阵 35 `pass`、M20 `partial`。原生侧新增 `ol_engine_handshake_bytes()`，探针等到该值 `consumed=8` 才停止，证明停止发生在**已接收连接、已读取部分 token** 的窗口，而不是 listener 尚未 accept 的更快路径。停止后：`retirement-ms=1`（修复前 5001，等于 `OL_AUTH_TIMEOUT_MS`）、`joined=1`、候选连接 EOF、listener 退役、native 状态回收。**修复：** `ol_read_exact` 只 poll 认证 socket，而 `ol_engine_request_stop` 只写 stop_pipe；于是「stop 释放握手」的注释不成立，退役要等满认证超时。现认证读取同时观察 stop_pipe，立即返回 `-ECANCELED`。变异验证：把 poll 改回只等认证 socket，`retirement-ms` 回到 5000，M6 降为 `fail`。`ol_engine_request_stop` 与 `ol_native.h` 中“stop 释放握手”的描述已按实际行为改写（只覆盖 accept poll 与认证读取，不覆盖唤醒写）。 |
| `E-P1-016`（NE06 单桥：暂不可写 → 对端断连） | `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 摘要 `98ca4dd2db1dbfa70af7dc6057176215e94d4c02f9520e34f354ca026cae2291`；同轮 `bash scripts/validate_packaging.sh` 制品摘要 `172d01f38ef206b54a4b94282a3cd5091c1604f63071a08708e26bf299ed8bb6`。 | 十二项打包 `PASS`；Daily 63 场景；矩阵 35 `pass`、M20 `partial`。同一台 engine（2 个 worker、4096 字节预算）在同一通知桥上按顺序走两段：先 `deferWakeForProbe(2)` 让 wake 连续两轮不可写，期间提交两个**独立**请求，两个 completion 同时排队（`WakeDeferred=2`），恢复后各结算一次；随后关闭托管侧 loopback socket，native `ol_wake_write` 得到内核真实 `EPIPE`（`wake channel broken rc=-32`）。事件 `[nm] M6 phase=wake-unavailable deferred=2 completions=2 settled-once` → `[nm] M6 phase=peer-disconnect admission-stopped bindings-retired joined=1`；并断言 `shutdown` 后两个 binding `isClosed` 且 `Joined=1`。变异验证：插入 `require(false, "MUTANT")` 后 `disconnect` 由 `pass` 变 `fail:1`，M6 随之降级。**范围：** 第二段是内核返回的真实 `EPIPE`，触发仍经测试 API；生产断连走同一 native 分支。 |
| `E-P0-008`（移除 test-only 注入面，**未闭合**） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `559045ffc7882b62f0eb4bf510f9447d6ba5247f3370b345048214382ed67bea`，制品摘要 `70bd16409ea0ccffed61b947c93c2b13ff82a910842cc657745504b7fe3b61c3`；同源码 `bash scripts/validate.sh` 摘要 `af37324232a7e2ee12f342c9145f14223d3f9f7d9489621eeff23e42c0000fdc`。 | 十二项 `PASS`；Daily 63 场景；矩阵 35 `pass`、M20 `partial`。`EngineProbes` 与 `beforeInvoke:`／`beforeCompletionAllocation:`／`beforeDispatch:`／`probes:` 全部移除；`nm-m23-alloc-fail`、`p1-authority` 仍 `pass`（改由 `CompletionStorage` 拒绝）。负编译 `probe-surface` 对四个已移除入口各断言一次。**未闭合：** `CompletionStorage.prepare()` 就在分配点，外部实现抛错仍可拒绝存储，与旧 `beforeCompletionAllocation` 等效；M20 的“已接纳未派发”窗口失去固定手段。因此该证据只证明“命名钩子已移除”，不证明“注入面不可达”。 |
| `E-P0-011`（P0-02 正式公共注入面关闭） | `bash scripts/validate.sh <new-evidence-dir>`；Cangjie Daily `1.3.0-alpha.20261126001016`；`sources.sha256` 清单摘要 `740ebb8d2fc8fcb7562b72b5f7ee514766e50d6ccedce563cd5678a111bd33f0`。 | Daily 100 场景全 `pass`；矩阵 49 项全 `pass`，无 `partial`／`fail`／`unexecuted`，退出 `0`。外部负编译不能命名 `CompletionStorage` 或传入 `storage:`；core `@When[test]` 测试覆盖储备拒绝先于 attach、混合 File／Stream shutdown 不新增储备，以及既有 Operation 不受后续拒绝影响。 |
| `E-P1-028`（P1-04 立即内存 I/O） | `bash scripts/validate.sh <new-evidence-dir>`；Linux x86_64、Cangjie Daily `1.3.0-alpha.20261126001016`；`sources.sha256` 摘要 `ebbadc4f0abe5b5ac9adb4ffddf6724e40167a4d9be6f5cd76237bdc7deb5662`。 | 定向 `async-memory`、`sync-memory-zero-capacity`、`sync-buffered-reader`、`sync-reader-combinators` 通过；Daily 101 场景、49 矩阵行 `pass`，退出 `0`。`async-memory.log` 覆盖模式对照、数据和游标不被入口停止改变、相邻有效前缀、正常转移；不证明通用缓冲 hit、在途子停止或 `leaveOpen`。 |
| `E-P3-002`（配置与日志） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `559045ffc7882b62f0eb4bf510f9447d6ba5247f3370b345048214382ed67bea`，制品摘要 `70bd16409ea0ccffed61b947c93c2b13ff82a910842cc657745504b7fe3b61c3`；同源码 `bash scripts/validate.sh` 摘要 `af37324232a7e2ee12f342c9145f14223d3f9f7d9489621eeff23e42c0000fdc`。 | 十二项 `PASS`；Daily 63 场景；矩阵 35 `pass`、M20 `partial`。新增 `oros.csv`（RFC 4180 严格解析：引号内分隔符／换行／双引号；闭合引号后非法字符按偏移报错；字段恒为文本，`007` 不丢前导零；渲染对需要引用的字段加引号并保留行结构）、`oros.toml`（表、点号键、基础／字面字符串、整数、布尔、数组、注释；数组表、内联表、多行字符串等未支持构造按行列表拒绝，不猜测语义）、`oros.config`（显式来源顺序、先到先得、每个键的胜出与全部遮蔽来源、点号路径展开、缺键报键名）、`oros.log`（可注入时钟与 sink、级别在构造记录前过滤、`scope` 返回新实例、值按需引用）。**早期 `E-P3-002` 作废：** 那一轮 `main()` 未调用四个 P3 断言函数，记录不能代表实际验证。接上断言后立刻暴露缺陷，评审又给出 12 项并已全部修复：TOML 的 `=`／`]` 未被消费（基本解析当时完全不可用）、数组裸 token 吞掉 `,`／`]`、点号前空白、截断表头泄漏 `None`；日志级别比较方向相反（`minimum: Info` 会丢弃 Warn/Error）、消息与字段名未转义导致一条记录跨多行；CSV 记录按自身键序渲染导致静默错列、重复表头静默丢列、未引用字段与转义路径绕过文本限额、末行绕过行数限额、字段数错误报告序号而非物理行；配置展平后按点号重新取值会丢失字面点号键的值。`packages.md` 已补登记 `oros.json`／`oros.toml` 对 `oros.text.parse` 的直接依赖。 |
| `E-P2-002`（数据与 CLI） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `8f3b5d096aade52f829da8ece0cef32b0791279017c49899ee1a94b6b8c6c24a`，制品摘要 `826834d3ee6912a6d8c75a8fb57f008de9670d4dabb5680b5b9efd227e07aacb`；同源码 `bash scripts/validate.sh` 摘要 `9a8436fa34b7ca3dbd9f0c03d3f8f4acaa65046c7505c2fac0854dd0a476cc62`。 | 十二项 `PASS`；Daily 61 场景、36 矩阵行 `pass`。新增 `oros.encoding`（hex／base64／percent／form；base64 拒绝错误长度、非尾随填充与非规范尾位）、`oros.serialization`（插入有序 `Record`、严格访问器、`Limits`）与 `oros.json`（重复键、前导零、孤立代理、深度／条目／文本限额、尾随字符全部拒绝；渲染保持键序并支持缩进）与 `oros.cli`（显式参数数组、`--name=value`、`-nVALUE`、`--` 终止符、必选项与必需位置参数、类型化访问器和由显式 `Command` 声明生成的用法文本）。示例断言覆盖 RFC 4648 向量与渲染往返。评审发现 5 项并已修复：渲染按 UTF-8 整段复制、文本限额计入解码后字节、数字溢出转换为带文档位置的 `JsonError`、非法转义指向真正的字符位置、未知多字节短选项引用完整 token 而非解码单字节。（该轮摘要同时覆盖 `E-P2-001` 的 radix 校验修正。） |
| `E-P2-001`（工具基础） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；该轮 `sources.sha256` 摘要 `2d0a1bb12041a672280dd5ddc2210a6b566ab655eeb2a603564a604a7a81f1e6`，制品摘要 `ab9313c86619750b7d874fa7bd9dc4d850dc593ebae05892c0102546f5a14967`；同源码 `bash scripts/validate.sh` 摘要 `affe0f1a2623cba235863f82b2c345fc9edf74836fc1885dd3ade2ecdd05b057`。 | 十二项 `PASS`（新增 `PASS tools`）；Daily 61 场景、36 矩阵行 `pass`。新增纯包 `oros.binary`（显式字节序定宽读写、规范 LEB128 varint、位域、有界游标与写入器）、`oros.text.fmt`（按码点的宽度、溢出报错、定基数字、定点、显式模板）、`oros.text.parse`（值加精确偏移、结构化问题类别、行列定位）、`oros.iter`（惰性组合，`take` 不抽取超出需求）、`oros.algorithm`（稳定排序不改写输入、连续分组、分块）、`oros.env`（`Environment` 是值，`Args` 不切分 shell 字符串）。示例断言在实现过程中暴露并修复 6 个真实缺陷：`Byte.toString()` 被误当作字符（两次）、varint 的 zig-zag 在 `Int64.Min` 溢出（编码与解码各一处）、`Int64(u)` 在最小值上抛溢出、十进制解析在乘加前未判溢出。独立评审又给出 11 项并已修复：varint 第十组只允许最低位、边界检查改用剩余跨度避免先加溢出、模板按整段复制非 ASCII 文本、负号置于零填充之前、定点格式化的长除法在 10^18 内不再溢出、数值解析禁止重复符号、所有入口统一校验起始偏移、定点 scale 收紧为 10^k（非整除 scale 明确拒绝而非取整）、十进制缩放前先判溢出、允许 `Int64.Min` 幅值、`Environment` 构造时复制输入。示例新增对应断言，均在修复前失败。**范围提示：** 该轮源码早于 `integer` 的 2..36 radix 校验；带该修正的最终树由 `E-P2-002` 覆盖。 |
| `E-P1-014`（固定容量内存管道） | `bash scripts/validate_packaging.sh <new-evidence-dir>`；`sources.sha256` 摘要 `fb03de04f350a98c23e0deb39047eddf77ceb951fff473a8fc3a004bb924a426`，制品摘要 `16b9b3dea0a3470ce971eff5a0aa66bdd5c02f81d9a9ffb1f19b3d526dfb039a`；另有同源码 `bash scripts/validate.sh` 全量轮次，摘要 `2ef22b8b6cc2d3691fa0aec31989ec305b72da99a9c8f250805a312c4f25407d`。 | 十一项 `PASS`（新增 `PASS pipe`）。`src/core/src/io/pipe.cj`／`pipe_state.cj` 提供 `pipeAsync`／`pipeDirect`、Async／Direct 端点与单一 `PipeState`。两轮独立评审共 22 项缺陷全部修复：①协调任务在锁内推进到稳定、锁外释放停止源并用代际计数防丢唤醒；②请求的宿主／令牌／deadline 停止源收进 `StopSession`，安装与摘除共用一把锁，且在占槽前打开（宿主取消、已到期 deadline 与“数据已就绪”竞争时停止仍胜）；③停止闭包请求身份化；④Open→Closing→Closed 三态，`isClosed` 仅 Closed，abort 可从 Closing 升级；⑤终结等待者等原请求退役后一次发布，`CloseWaiter` 区分 close 与 abort 的报告；⑥首次终结拥有政策与停止原因，后续调用只加等待者，不再被默认选项重置；⑦close 的 `Cancelled(0)`／`TimedOut(0)` 保留在 `causes` 中；⑧deadline 时钟域在状态变更前校验，到期走注入时钟的 `scheduleWake`；⑨`Finished` 后空写 `Closed`、`flush` 无操作，`consume(0)` 先于对端终态，Direct 端点补 `options`；⑩`peek` 零拷贝暴露环内连续段、`writeByte` 不分配数组；⑪终结操作登记宿主作用域，协调任务无待决工作时自行退出。第四至七轮评审又发现 10 项并已修复：Closed 后重入终结会漏归还作用域登记（现每次非所有者调用都释放本次 `StopSession`）；后续 close 的 token／deadline 会改写首次政策（现只有打开终结的那次调用绑定停止源，加入者与已 Closed 者只登记退役）；首次 abort 自造 `Cancelled`（现只有升级活 close 才锁存）；`StopSession.open` 与 Operation 分配在 `Error` 路径漏清理（现两条退出路径都归还）。另修：角色判定与停止源绑定分离（只有赢得终结所有权的那次调用把停止源接到共享终结，落败者只接自己的 hub）、`Terminal.aborting` 区分升级与重复 abort、draining 作用域拒绝 abort 时在状态变更前失败、`shutdownWrite` 的登记后分配失败释放、等待者不再被二次发布成成功。用例含跨尾 peek、consume 槽位、shutdown 槽位与预取消、宿主取消先于读调用（`Gate` 栅栏）、同一 Operation 重复观察、已发布 peek 的完整内容、Closed 后重复 close/abort、预取消 close 的 `Cancelled(0)` 与 causes。Daily 57 场景、36 矩阵行仍 `pass`。 |
| `E-P1-029`（M23／M29／M25 独立验收依据，工作树快照） | Linux x86_64，Cangjie Daily `1.3.0-alpha.20261126001016`。`bash scripts/validate.sh <new-evidence-dir>` 的 `sources.sha256` 摘要为 `bba5dd7dd992d9c680663d97e640b0770ab44707360f2c76982c981b4548463a`；93 项输入与留存快照逐项匹配。`bash scripts/validate_packaging.sh <new-evidence-dir>` 的清单摘要为 `43acd81e0c659d384162db78651b12e2979230f8ec66889f5ca82dcf42eb1a45`，与 Daily 共有的 59 项输入摘要相同。 | 复用两轮原始证据，本次未重跑。Daily 101 场景、49 矩阵行通过；普通打包中的 `linux-file` 独立消费通过，`qualification-surface` 负编译确认观测台账不进入生产公开面。逐项判定见下表，仅适用于该清单标识的 Linux 叶子文件源码。 |
| `E-P1-032`（P1-07 逐请求销毁独立签收） | Linux x86_64，Cangjie Daily `1.3.0-alpha.20261126001016`；从 `E-P1-029` 的快照仅叠加四个夹具／判据文件。`bash scripts/validate.sh <new-evidence-dir>` 的 `sources.sha256` 摘要为 `ff31d2cff38b4de32509a23b676818929fd3de87b251eb719125a4f10cdd760c`。 | Daily 101 场景、49 行通过，退出 0。`p1-authority.log`：各请求在析构释放后计数为 1，再观察同一原错误；复用及 shutdown 后仍为 1。独立评审分别在隔离副本跳过 Async（key 1）或 Direct（key 2）的释放：旧场景均通过，新场景均在对应运行断言处退出 1；缺失、重复或错序的销毁日志也被 M23 拒绝。探针仅进入验证构建。 |
| `E-P1-030`（立即内存 I/O 复审） | 复用 `E-P1-029` 的同轮 Daily。 | `async-memory` 在两模型验证 `reserve` 溢出为 `LimitExceeded(0)`、队列不改、重叠 `readAt` 的 memmove、跨尾准确前缀、空操作保留视图和转移后复用。core `memoryQueueRefusesSameSlotUntilRetired` 验证槽被占时的 `Busy(0)` 与空请求／纯查询例外。独立复审通过本次修复；不外推为所有介质的实际在途传输与完成交错。 |
| `E-P1-031`（M23 交接前 native 请求销毁） | Linux x86_64，指定 Daily；`bash scripts/validate.sh <new-evidence-dir>` 的 `sources.sha256` 摘要 `824769db86af9a2fc8eeb8b93f09100cec2a86f3cf92d001d2f05f075f36a6a0`。 | Daily 101 场景、49 矩阵行通过，退出 0。`p1-authority.log` 对同代 key=1、2 逐项验证实际销毁先于 Async／Direct 原错误观察。独立复审通过。临时构建删除 `failPreparation` 的 `ol_request_free` 后，场景仍 `PASS`、但矩阵仅 M23 `fail`（退出 1）；原源码未改。 |
| `E-P1-033`（P1-04 首轮组合验证，未签收） | Linux x86_64、Cangjie Daily `1.3.0-alpha.20261126001016`，`bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 清单摘要 `d20020334e52d48497eb696582b412544b4437f745cdd2ebf2c72a329fd679dd`。 | 121 场景通过、2 失败、矩阵 67 行通过；脚本退出 1。`async-memory`、`async-composition`、`async-text` 通过；`async-buffers` 的 Direct 夹具不在作用域，`async-tools` 的部分失败夹具误把已存在的目的区后缀当作哨兵。四路 claim 测试通过；独立代码检视仍要求修正包装器与工具行为，不把本轮作为工作包通过。 |
| `E-P1-034`（P1-04 修复后隔离 Daily） | Linux x86_64，Cangjie Daily `1.3.0-alpha.20261126001016`；在上一轮可构建快照上仅叠加 P1-04 文件，运行 `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 清单摘要 `51feb72a9ca9041ce550da7db3ebbfa3160e73e4afa220e8e0c1a59b36ce7158`。 | 123 场景与 67 矩阵行全通过，退出 0。`async-memory`、`async-composition`、`async-buffers`、`async-tools`、`async-text` 全通过。独立复审确认父权威停止、终结链及缓冲／文本／工具已报告的源码缺陷已修；不是完整工作包签收。共享工作树另有并行 stream 变更，实跑在 `engine.cj` 的 `StreamWriteState` 可见性及 `Int32`／`Int64` 分支类型处未能构建，不继承隔离结论。 |
| `E-P1-035`（P1-04 首轮共享工作树集成） | Linux x86_64、指定 Daily；`bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 清单摘要 `89c368c8dd9f76e871cf9e6e8628c81c5eea4756037bd8a218c8e01c70dd29cf`。 | 125 场景、67 矩阵行全通过，退出 0。`async-tools` 对 Async／Direct 均断言入口过期报告 `CopyException(TimedOut,0)`、pending 为空且两端调用数均为 0。共享引擎编译阻塞已解除。该快照未含后加的 Direct close 入口升级夹具。 |
| `E-P1-036`（新增 Direct close 入口与流退役门槛） | 共享工作树 `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 摘要 `9036692a860d1603234761b5ea54406d37e58a67757aceb3cd88f250a0c9cdbf`。 | P1-04 五个 `async-*` 场景通过，含独立复审确认可辨别正常 EOF 与 `BrokenPipe(0)` 的 Direct close 入口升级。新增 `stream-dropped-pipe` 的未退役期复合断言失败，`SR-AUTHORITY` 为 `fail`；126 场景与 67 矩阵行通过，脚本退出 1。相对 `E-P1-035` 仅改验证脚本及消费夹具，没有生产源码变化；失败不归因于 Direct 夹具，也不据此认定流失败的具体原因。 |
| `E-P1-037`（P1-04 当前实现的完整旧门槛） | `E-P1-035` 快照只叠加最新 `tests/consumer/src/async_composition.cj`；同 Daily `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 摘要 `4ad9cfaa9fd02e285bed5e13c43fb09666557c92ff1281a874f5342e7be667de`。 | 125 场景与 67 矩阵行通过，退出 0；生产源码与 `E-P1-036` 相同，同时包含两模型 `copy` 入口超时与 Direct close 入口升级。此轮不包含后来新增的 `P2-03` `SR-AUTHORITY` 门槛，不覆盖 `E-P1-036` 的流失败。 |
| `E-P1-038`（零进度父取消与迟到下层错误） | `E-P1-037` 只叠加 `tests/consumer/src/async_text.cj` 的定向案例；指定 Daily `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 摘要 `985a5c010f07bfe875e5d626a4e197d136526c98e6af29d82c8d6a2dca15aea4`。 | 125 场景、67 矩阵行通过，退出 0。Direct 文本 writer 的下层先触发父令牌取消、后抛 `Other(0)`；外层报告 `Cancelled(0)`，新调用可成功且只交付 `y`。生产源码及门槛范围同 `E-P1-037`。 |
| `E-P1-039`（copy 表示上限与终结边界） | `E-P1-038` 基底叠加 copy 读前限额校验提取及新增/加强的 `composition_test.cj`、`async-buffers` 断言；指定 Daily；`sources.sha256` 摘要 `a48e73db2e1e4cb19072282db427d7c984cfb8b16e972f0241b07c3b3f29eba9`。 | 125 场景、67 矩阵行全通过，退出 0。独立复审确认三项新单测可区分 copy `Int64.Max` 拒绝、携带 `TimedOut` 的拥有者加入并升级、同一子 Operation 失败去重。Direct 缓冲用例验证已提交的下层 seek 不被晚取消覆盖、待报 `E` 不被入口取消消费。 |
| `E-P1-040`（共享门槛恢复） | Linux x86_64，指定 Daily；共享工作树 `bash scripts/validate.sh <new-evidence-dir>`；`sources.sha256` 摘要 `8b089a7e15351b7c6d379d1572a036a2dd1594e80968779f83d2f5a84c011e38`。 | 131 场景、70 矩阵行全通过，退出 0。五个 `async-*` 场景全通过；纠正绑定额度断言后的 `stream-dropped-pipe` 与 `stream-dropped-tcp` 均通过，`SR-AUTHORITY` 通过。不代替 `P2-03` 的独立验收。 |
| `E-P1-041`（纯 I/O 外部链接） | 使用 `E-P1-040` 的 core 快照和 `examples/pure_io`、`examples/pipe`，在指定 Daily 独立 `cjpm build --verbose` 后运行；源码清单摘要 `85bbf04a7efbfb8f2808f28f98f5e4288ecca3ffc02eb48419efcdc9564a6a33`。 | `PASS pure-io`、`PASS pipe`；构建日志、ELF 动态依赖及符号未见 Linux provider，保留 `artifacts.sha256`。只覆盖纯 I/O 和内存管道的静态包消费，不是 combined 或新平台资格。 |
| `E-P1-042`（Direct 背压与半关闭） | `E-P1-040` 同 core；仅增加 `examples/pipe` 的 `directBackpressure`，在指定 Daily 独立静态消费运行；源码清单摘要 `923067666c8253e9087494a83866292b130d3c73bb0d5bce7ae2a48abf2306f3`。 | `PASS pipe`；槽满时 flush 和 shutdown 均报 `Busy(0)`，读出 `ab` 后待决写仅接受 `ef`，半关闭不释放本端，余量准确为 `cdef`、读尽才 EOF。最终链接未发现 native provider。夹具另在已提交 core `affdfee5fa` 验证后独立提交 `73ade111b0`。 |
| `E-P1-043`（共享 Daily 纳入 managed-pipe） | `scripts/validate.sh` 从同一快照独立构建并调度 `examples/pipe`，写入 `managed-pipe.log`；共享工作树源码清单摘要 `3a204f4fec3cf6040f09d63e80401f6a3919a40ffe5d10993cd38ace5a306e4b`。 | 五个 `async-*` 及 `managed-pipe` 均通过；133 场景及 70 矩阵行通过。变化后的 `P2-03` TCP／OS pipe permit 断言均报 `The result was copied early`，`SR-STOP`／`SR-RETRY` 两行失败，退出 1。相对 `E-P1-040` 的生产变化仅在 Linux stream 路径，未据此判断它或夹具何者出错。 |
| `E-P1-044`（独立 managed-pipe 纳入完整 Daily） | `E-P1-040` 基底只叠加 `managed-pipe` 调度与 `E-P1-042` 夹具；指定 Daily；源码清单摘要 `524612aee850ab2037c3ded76332ed2af90b0b52e1d6b7ac668ab0b4ba389a2c`。 | 132 场景、70 矩阵行全通过，退出 0。新增 `managed-pipe.log` 覆盖固定容量、两种模型的背压、EOF、半关闭、同槽及已发布视图；不替代含新 Linux stream 源码的 `E-P1-043`。 |
| `E-P1-045`（管道参数优先于作用域） | `E-P1-044` 只叠加 `pipe_state.cj` 入口顺序修正及独立消费夹具；指定 Daily；源码清单摘要 `719347687c7b81a48d746b5ad413616a54481983c98d3c5ca7f53f40f07457fc`。 | 132 场景、70 矩阵行全通过，退出 0。`argumentCheckBeforeScope` 在旧 core 上误报作用域错误，修复后无作用域的 Async read／Direct close 均同步报 `IllegalArgumentException`，close 不改变端点状态。独立变更 `5d1002328b` 亦在仅叠加该补丁的已提交基线运行 `PASS pipe`。 |
| `E-P1-046`（立即内存 I/O 前置独立提交） | 基线 `5d1002328b` 只叠加 `8fdb051e04` 的精确补丁；Linux x86_64，指定 Daily；`sources.sha256` 摘要 `55fa0671ffaa5a3a7fa00b4579ae620bdca9f1b821936af57c99dcda498d961d`。 | 104 场景、48 矩阵行通过，退出 0；`async-memory` 与 `memoryQueueRefusesSameSlotUntilRetired` 均通过。同 core 的 `pure-io`、`pipe` 外部消费实跑并确认无 native provider 符号或动态依赖。此快照不含未提交的组合层和 `P2-03` 工作树变更。 |
| `E-P1-047`（组合层独立提交） | 基线 `8fdb051e04` 只叠加 `026b778807` 的精确补丁；Linux x86_64，指定 Daily；`sources.sha256` 摘要 `d901314e203f5d04ea2bc951d4296b92eb139193eb3192c7d0a0b152e252febf`。同 core 的纯包消费清单摘要 `42e9ed090da2fb43a3c1e9dde905f691afbf5b94694fa08a14f81b45a48da8f9`。 | 109 场景、48 矩阵行通过，退出 0。五个 `async-*`、`managed-pipe` 及 claim／终结聚合／copy 上限的定向单测通过。独立 `pure-composition` 消费验证缓冲 copy、Async／Direct UTF-8 行与 EOF，构建日志及 ELF 未见 Linux provider。未纳入并行 `P2-03` 改动。 |
| `E-P2-089`（工具链出口签收） | 指定 Daily；与 `E-P3-030` 共用冻结输入清单 SHA-256 `6ea8978bac55aeb8fc49596796cb9ca36306f7f9fd123f8d42de881c76bfb479`。Daily／生产共有 119 个输入内容相同；184 个场景、95 行全通过；正常打包 79 项制品清单摘要 `17dd224b48b24409bab3a125d90e117fe96abcb1519f34bc002d395a4d6d59d9`。 | `process-tool-interop.log`：18 个真实 OS 退出码；拒绝时零启动；消费原始 `write` 返回值累计 8192 随后 `EPIPE`，同时保留非零退出和双路溢出；两次实际 `waitpid` 均后于发布。应用退出前查文件和三管道的身份，故意保留文件 fd 的对照被拒。托管应用与外部夹具分别独立签收。 |
| `E-P3-030`（数值 TCP、报文、解析与明文 HTTP 网络栈签收） | 同上两道门退出 0，Daily／打包回执摘要分别为 `88cdfad5665c939ace822431032c2fbd159c93af175f023ac5f39af60312c5ff`、`23fb220d5ece37ca6abdc4d10a8fc178810d642b44dc7a9310a5640914c7339c`；187／71 份日志。 | `net-delivery-witness` 的 connect／accept 均覆盖原生封存后、托管 detach 前后的取消／超时；原始 `ECONNREFUSED` 不被改写。`net-final-hint`、`net-registry-staging-refusal` 区分原始通知故障与负提交的登记回滚；省掉关键步骤的反例分别失败。单独删除 16 个真实见证事件，门控各拒绝相应 NET 行。独立复审核准 WS-01–04／06；不含 TLS。 |
| `E-P3-031`（外部配置与网络应用） | 冻结输入清单 `55655c55cad37f426897b3527a2c88a0f3113ea2349fe7f7d3bb665e5982f2e3`；指定 Linux x86_64 Daily，正常 `config-http` ELF `fa926e4b77961b39bc42ddd0189a06aa9e8bd866bc6ce457e7dd19954260a463`。`config-http-interop.log` 摘要 `9c756dd3a73b95d4fc7b3f1ec7c35f3e45720d1506d980b10c8359be2c88abfb`，与定向运行相同。 | 11 个真实应用退出；同两份 TOML 反序及按键回退，请求行、Host、拨号与两侧接纳分别取证。固定长度／完整分块各测 65536 和 65537；大块仅声明不构成超限，实收第 65537 字节才退出 4。截断保留 8231 字节、末读 `UnexpectedEof(0)`；关闭和对端终结先于收取 OS 状态。两份独立复审签收，最终链接无 TLS／resolver／process。 |
| `E-P2-090`（`TERM-STATUS` 原始回收失败） | 正常 `process-tool` ELF `46559e2fb57c00afae3fd4337262e329954cd3921cecd52ce02eb894e79b1bbf`；独立见证清单 `77d35ad4023e78c0437a3633eedccdf214e2208f5a45a2505e9723b42004fef2` 包含二进制、原生拦截器及其源码、输入、两路输出与实际退出码。 | 在两段子进程退出已封存后，测试拦截器先回收其中一个 PID，使 provider 的原始 `waitpid` 实际得到内核 `ECHILD`；另一 PID 正常回收。应用保留两段退出码 0 及对端 `keep\n`，报告原生状态 10，退出 3，不报告收尾成功。与 `E-P2-089` 的 18 个生产场景分开计证。 |
| `E-P0-014`（双构建拒绝旧候选） | `E-P3-031` 同一冻结输入，两次正常打包各自成功，`scripts/verify_delivery.py` 比较 81 项制品时拒绝发布。 | 只有 `oros.io.cjo` 和 `liboros.so` 不同。CJC 将绝对 `-p` 路径用于文件私有类型名；CJPM 并行完成顺序改变了 25 个归档的最终链接顺序。定向实验分别固定同一包目录的相对拼写、对 combined 使用 `cjpm build -j1`，两个独立目录的 26 个 `.cjo` 与共享库全部逐字节一致；不修改产物或 SDK。这不是三门发布签收。 |
| `E-P0-015`（最终声明范围三门签收） | 冻结输入清单 `e36cf7bc697eb16cb2b6c801c889c2ba3d25e9e0eba01c3ef317eb61ac74edd9`；受信 `release-anchor.json` SHA-256 `3a018691d64ac3435429582993d585000dea49e12d5db9ed0d4e2ff8c439bf03`；两包 `artifacts.sha256` 均为 `0b3a70f9d839b16e60f1ed57ba7628605d9b0245e19a827fe3cd6b2761d2a1d7`。 | 指定 Daily 的 184 个场景、95 行矩阵均通过；两个不同目录的正常打包分别退出 0。独立复核全部 81 项制品、四个纯库 combined 消费者、静态选配与缺归档拒绝。规范包的 22 个成员逐一与冻结输入一致。移交包只含这 81 项及其校验清单，SHA-256 `96e0f4639bb81a0d5979dc31fe94d41ed2d64e87857b5e86c131bf61e1f732f7`；不含原始运行日志。 |

`E-P1-002` 新增四项叶子文件回归：Async 接纳拒绝不分发、未获准上下文不能等待尚未完成的操作、非法定位不改变游标、非空零写与读 EOF 分开处理。见 [`p2.cj`](../../tests/consumer/src/p2.cj) 和 [Native I/O §12](../oros/native-io.md#12-最小验证方案)；场景名前缀 `p2-` 不表示工具开发阶段 P2 已开始验收。

留存结论只适用于对应清单。基线之后的源码和夹具改动需要同版本的定向与完整验证，不能继承旧运行结论。

初始仓库没有提交或远端历史；评审修复以工作树与保留日志核对，不重构不存在的提交链。正常构建与故障注入是两套证据，任何一套都不能替另一套当前版本验收。

早期「48 项通过」是旧运行记录；不得用于覆盖上述缺口。STS 1.1.3 的外部线程收尾崩溃是另一套运行证据；Daily 上的结果不批准 STS。

## 历史资格缺口：义务追踪摘录

本表记录旧快照已审阅的 P1 切片与缺口；不是 P1 义务全集，也不判定整改候选。修复与断言只在对应冻结输入上成立。

| 义务 ID、来源与工作包 | 实现分支 | 测试与断言 | 证据与判定 |
| --- | --- | --- | --- |
| `NIO-EINTR-STOP`：Native I/O §3／M1，`P1-10`；无进度 `EINTR` 只在原权威仍许可时重试 | [`ol_native.c`](../../src/platforms/linux/native/ol_native.c) `ol_io_once` 的 `EINTR` 重取许可 | [`p1.cj`](../../tests/consumer/src/p1.cj) `p1InterruptedIO`：Async 读／写，停止先到时一次尝试、`Cancelled(0)`、游标不动；未停止时两次尝试、成功 2 字节，检查缓冲或文件前缀 | `p1-eintr.log` 四个 `[p1] eintr` 事件；该 Linux 共用重试分支 `pass`，不把定向测试称为 Direct 的独立注入 |
| `NIO-CLOSE-ERR`：异步接口 §8.3／M33，`P1-10`；必须释放，I/O 原因按发生顺序保留 | [`ol_native.c`](../../src/platforms/linux/native/ol_native.c) `ol_execute` 的 `OL_OP_CLOSE`；[`engine.cj`](../../src/core/src/io/engine.cj) 旧 `closeResult`（现行 `prepareTerminal`／`finishTerminal`）与 [`contracts.cj`](../../src/core/src/io/contracts.cj) `Completion.forClose`／`get` | [`p1.cj`](../../tests/consumer/src/p1.cj) `p1CloseErrors`：健康、预取消、已过期三路，实际释放后注入 EIO，检查一次释放、顶层原因、零进度、有序 `causes` 与旧结果 | `p1-close-eio.log` 三个 `release-eio=preserved attempts=1`；注入路径 `pass`，不外推其他资源或全部关闭分支 |
| `NIO-PREP-CLEANUP`：Provider PR25／M23，`P1-07`；交接前准备失败须保留原异常并清理 | [`linux.cj`](../../src/platforms/linux/src/linux.cj) `failPreparation` 先 `ol_request_free` 再发布；[`ol_native.c`](../../src/platforms/linux/native/ol_native.c) `ol_request_destroy` 释放缓冲、请求及文件引用后记录销毁 | `p1-authority` 注入原 `OutOfMemoryError`；Async／Direct 分别断言其请求只销毁一次，保留原错误对象，零 native submit／complete／ack／syscall，同槽和缓冲可复用 | `E-P1-032` 独立签收。分别漏掉一次释放时，新断言使场景本身失败。构造体内注入不是 SDK 对象实例分配失败。 |
| `NIO-M23-RESERVE`：Native I/O §12.4 M23／Provider PR25，`P1-07`；交接前分配失败须用预留完成存储结算 | `LinuxEngine.submit` 收到 native `ENOMEM` 后，经宿主 `publish` 写入接纳前预留的 `Operation` | `nm-m23-alloc-fail`：两种外观各有「分配失败 → 启用储备拒绝 → 一次发布 → 新空读储备被拒」；Async 重复观察与 Direct 保留错误身份，失败请求零入队／ack／syscall，同槽和额度可复用 | `E-P1-029` `nm-m23-alloc-fail.log`、`core-tests.log`；`M23Acceptance` `pass`，不外推到 SDK 全堆耗尽。早期矩阵见 `E-P1-003`。 |
| `NIO-M29-SLOT`：Native I/O §12.4 M29／Provider PR31，`P1-08`；Busy 由共享普通槽引起 | `LinuxEngine.openExisting` 经 `ProviderEngine.bindFile` 装配；Async／Direct 共用文件状态，`ordinaryRefusal` 先判同槽，再判额度 | `sharedSlot`：A 未完成时 B 读出 `B`；同 A 的 Direct 得 `Busy(0)` 且无二次分发；重复关闭 A 只释放一次、别名读为 `Closed(0)`，B 仍可读；`bindRollback` 用描述符区分已绑定关闭与未绑定回滚各一次 | `E-P1-029` `shared-slot.log`；`M29Acceptance` `pass`。同槽分支实录 `key=1 free-credits=1 free-bytes=2048`，排除额度拒绝。 |
| `NIO-M25-HOLD`：Native I/O §12.4 M25／Provider PR27，`P1-09`；扣留可信记录期间不得假报退役或可销毁 | `ProviderEngine.faultDispatch` 停接纳，`LinuxEngine` 保留 `Pending` 借用，可信记录经 `authorityRetired` 才归还额度并交付 | `escaped-invoke` 在 `BeforeClaim` 延迟后放行，核对 `Closed(0)` 可重复观察、只 ack／发布／退役一次，宿主台账 `1/2048 → 0/0`；`escaped-invoke-withheld` 截住已产生的原记录，B 仍关闭，A 不复制、不发布、不 ack，借用、原生请求和宿主额度保持，shutdown 等待且未启动 native stop／join | `E-P1-029` 两份原始日志；`M25Acceptance` 限定范围 `pass`。夹具报告就绪至少 1 秒后采样仍待决，5 秒进程 watchdog 退出 `124`；不等于永久失联证明。 |
| `NIO-M6-STOP`：Native I/O §10 NE06／M6，`P1-06`；通知硬故障后拒绝数据提交并由宿主同步停接纳，原请求仍按实结算 | `ol_request_submit` 在 native 锁内判停止／fatal 并拒为 Closed；`ProviderEngine.stopAdmission` 独立于 `shutdown` 关闭普通接纳；dispatcher 先停接纳再异步收尾 | `nm-m6-notify` 的 `AfterPublish` → `AfterTake` 栅栏固定硬故障；`hm-m6-admission` 检验空请求、元数据、新绑定与已接纳结果 | `E-P1-003` 与 `E-P1-004` 为反例；`E-P1-005`、`E-P1-006` 实跑。未实测重复通知；managed 与 native 的停接纳次序只在该故障路径断言 |

## 剩余工作与阻塞

下表是历史工作包检查点，保留当时的下一动作。当前候选状态与恢复入口见[独立交付审查](../oros/delivery-audit.md)。

| 工作包 | 历史状态 | 当时的下一动作或解除条件 |
| --- | --- | --- |
| `P0-01` | 独立设计、代码检视、验收通过 | `E-P0-001`；公开示例见 [examples/README.md](../../examples/README.md)。保留原注入入口，内建探针隔离留给 `P0-02`。 |
| `P0-02` 正式包布局与可见性 | **声明的纯模块与 Linux 静态制品已签收** | `E-P0-011`、`E-P1-029`、`E-P2-038` 验证宿主；`E-P2-087` 分别验证 Linux 根模块的正常外部消费、资格编译单元、生产归档和最终 ELF。 |
| `P1-06` | 注入故障窗口与单桥轨迹已验收 | `E-P1-006`（注入）、`E-P1-016`（同一桥：两个独立 completion 在暂不可写期间排队并各结算一次，随后真实 `EPIPE`，binding 退役且 `Joined=1`）。NE06 的三段顺序（暂不可写 → 重复 wake → 对端断连）已按规范原文覆盖；NE12 见 `E-P1-017`。 |
| `P1-07`（M23） | **独立验收通过（`E-P1-029`／`E-P1-032`）** | 限 Linux 叶子文件：原生分配失败走预留结果；另证交接前准备失败的逐请求销毁与原错误交付。 |
| `P1-08`（M29） | 独立验收通过（`E-P1-029`） | 限 Linux 叶子文件同槽竞争、别名关闭与提交前装配回滚。 |
| `P1-09`（M25） | 已按观察窗口独立签收（`E-P1-029`） | 延迟后放行与真实记录扣留分开验证；不声明永久失联或其他资源资格。 |
| `P1-01a` | 独立验收通过 | `E-P0-002` 与 `E-P1-005`；[义务矩阵](../acceptance/TRACEABILITY.md#p1-01a-字节视图义务)；`oros.bytes.ByteView` 只保留一份归属。 |
| `P1-01`–`P1-02` | 已交付 | `E-P0-007`：`oros.time` 见 `E-P1-008`，`ByteBuffer`／比较／搜索见 `E-P0-004`，`Path` 见 `E-P0-005`；`oros.concurrent` 与 `oros.text` 见 `E-P0-006`。 |
| `P1-03` 同步 I/O 与测试设施 | 已交付 | `E-P1-024`–`027`：同步包装、工具、零容量及 O(1) exact-fit 转移。`E-P1-050`、`E-P1-051` 补齐增长拒绝后同实例复用、同步视图有效期与托管晚完成／独立退役。 |
| `P1-04` 内存管道切片 | 历史独立验收通过（`E-P1-014`） | 仅含固定容量内存管道 `pipeAsync`／`pipeDirect` 的当时源码；不含缓冲、文本、跨层停止和拥有者关闭链。`hostCancelledClose` 的变异验证使旧回调路径失败。 |
| `P1-05` Provider 扩展面（叶子文件切片） | 独立验收通过（`E-P1-015`，三轮评审后签收） | `CallContext`／`StopContext`／`StopState`／`TerminationMode` 按 §3.3–3.4 落地；`SlotKey` 绑定资源身份；`suspendable` 在调用任务上采样；`bindFile` 覆盖在途 `attach` 的单绑定守卫；`StopNotifier` 统一停止提交与串行交付，Close→Abort 二次交付且在仲裁锁内复核结算状态。该验收不含通用包装器所有权与 `leaveOpen` 链路；时钟采用 D-009 选定的标准 `Clock`，不保留旧 `ClockPort` 类型。 |
| `P1-04` 异步组合 | **已独立签收（`E-P1-049`）** | [验收记录](#p1-04-验收记录)：Linux x86_64 指定 Daily 的托管 I/O 与静态消费。管道工厂只接收容量，两端共享系统时钟。 |
| `P2-01` 工具基础（`TOOLS-VALUE`） | **已验收，独立评审通过**（`E-P2-001`／`E-P2-035`） | 纯包外部消费覆盖 binary、fmt／parse、iter／algorithm、env；复审修复解析首个不匹配／EOF 诊断与稳定排序。`oros.collection` 在该历史轮次未建设；后续可选增量见顶部及 `P2-01-collection`。 |
| `P2-02` 数据与 CLI（`TOOLS-DATA`） | 历史独立签收（`E-P2-002`／`E-P2-035`） | 限内存 encoding／JSON、值树、显式 CLI 及其用法文本。当前源码的流式入口、显式字段映射、子命令和补全另见 [API 手册](../oros/api.md)，不继承该资格。 |
| `P0-03` SDK／制品资格 | **选定范围已独立签收** | `E-P0-015`。[支持表](../../SUPPORT.md#5-制品资格记录p0-03)限定 SDK、Linux x86_64、已验证的常规静态选配与纯库 combined；不授予其他 SDK、平台或 native combined 资格。 |
| `P3-01` 网络栈 | **已独立签收** | `E-P3-030`。数值 TCP、独立 UDP 报文、显式系统解析及明文 HTTP/1.1；TLS 保持选配且不在本次范围。 |
| `P3-02` 配置与日志（纯库切片） | **纯库范围已验收，独立评审通过**（`E-P3-002`／`E-P3-004`） | 历史外部消费覆盖 CSV 解析／渲染、TOML 解析、显式配置来源和纯日志；复审修复物理行诊断、TOML 限额及 dotted-table 身份等契约。当前源码的有界 TOML 渲染另见 [API 手册](../oros/api.md)。文件／异步日志 sink、TOML 数组表／内联表及 `config.deriving` 不在这次历史签收范围。 |
| `P1-10` Linux 叶子资格 | 已按收窄范围签收 | `E-P1-017`（NE12）、`E-P1-018`（历史 I1–I7 映射，I1–I3 按现行判据复核）、`E-P1-020`（首个停止类胜出）、`E-P1-023`（`fs`）、`E-P2-037`（文件 M20 两个 shutdown 窗口）。文件行为签收不等于所有宿主测试控制都已退出正常制品，后者由 `P0-02` 跟踪。 |
| `P1-11` fs 集成 | 已完成（`E-P1-021`–`E-P1-023`） | 设计与实现见 [docs/oros/fs.md](../oros/fs.md)；六项义务全部有证据。 |
| `P2-03` 原生 stream 资格 | **Linux x86_64 POSIX 技术签收（`E-P2-059`）** | 限指定 Daily／正常静态 provider；可作为进程后端和 Linux TCP 上层的技术前置，不等于公开 `net` 或许可证发布。 |
| `P2-04` 进程管线 | **已独立签收** | `E-P2-087`，指定 Linux x86_64 Daily、GNU libc 提供 `addclosefrom_np`、显式静态选配。14 项行为义务和独立 `PROC-PACK` 均已验收。不含其他 libc、平台或 native combined。 |
| `P2-05` 工具链出口 | **已独立签收** | `E-P2-089`，真实文件、受限 JSON、字面参数和两段进程，限定静态 file／stream／process 装配；不依赖 `oros.term`。 |
| `P3-03` 应用链出口 | **已独立签收** | `E-P3-031`，两段显式 TOML、数值 IP、明文 HTTP/1.1 和正常静态制品；`APP-*` 与 `TERM-*` 分开取证。 |
| `P4-01` 按需扩展 | 未启用 | 没有为本批交付选择 TLS、数据库、压缩等 P4 provider，不计为通过。 |


## P2-01-collection 独立设计评审

`C2-LHM-REV1`：两名独立代理审阅首轮冻结稿，分别从设计与状态机（`DesignLogicReviewer`）及可追溯与 C0 证据（`TraceabilityAndEvidenceReviewer`）出具 `CHANGES_REQUESTED`，核对以下 8 组实质问题并已在本版全部修订：

| 评审闭环项 | 原问题定位 | 本版修订与边界锁定 |
| --- | --- | --- |
| 重入状态机与优先级 | 既有 `Iterator.next()` 未查 `accessState < 0`；属性 getter 拦截口径冲突；缺 `try/finally` 及空表 `clear()` 重入优先规则 | 明确常数属性 `size`/`maxSize`/`isEmpty` 不拦截；修改窗口拒全部方法与有效 `it.next()`，查找窗口容只读拒写；重入检查先于早退、越界与上限并在 `try/finally` 对 `Exception` 与 `Error` 恢复 |
| `ModToken` 强引用释放与终态边界 | 失效/已尽迭代器可能滞留整张容器；空表未 `next()` 与末项未 `None` 边界及重复 `CME` 未定死 | 改用 `ModToken(var owner: ?LinkedHashMap)` 失效时置 `None` 断链；`next()` 按 `done -> owner is None (CME) -> accessState < 0 -> cursor >= count` 执行，不预置 `done`，`COLL-LHM-ITER` 补全全部边界与共享令牌耗尽用例 |
| 延迟发布、空表快径与单次删除 | `preparedOrder` 提交时机存在二义性；`maxSize=0`/空表是否调键回调未定；`remove` 易误写成二次哈希 | 选定延迟发布 `preparedOrder`（设计初稿称 `HashMap.add`，实现期按 `C2` 独立审查改用 `HashMap.addIfAbsent` 成功返回 `None` 后才赋值 `this.order`）；空表（`count == 0`）重入校验后跳过键回调；`remove` 单次调用 `HashMap.remove`，`D-060` 补入 `Some(_)` 防卫与统一删除措辞 |
| `clear()` 容量与分配契约 | 未核实标准 `HashMap.clear()` 是否保留容量、分配及紧内存 OOM 原子边界 | 补测 `c0_hm_clear2_20261221.log`、`c0_hm_clear_atomic_20261221.log` 与 `c0_hm_clear_vs_new0_20261221.log` 证实非空 `HashMap.clear()` 分配 `360,096 B` 而 `HashMap<Int64, Int64>(0)` 仅 `320 B`；改采先构造 `HashMap(0)` 再原子替换索引、清零并保留 `order` 容量，实现精确 `O(n)` 与构造级 OOM 原子保持，并在 `COLL-LHM-OOM` 增加 `clear()` OOM 实测 |
| C0 证据口径与日志归档 | `c0_overshoot` 输出缺日志、`gcDelta` 标注、`Option<TrackedObj>` 写成 `Option<Object>`、墓碑 OOM 外推覆写删除 | 已补存 `c0_overshoot_20261221.log`（`cjHeapSize=512MB` 下 `gcDelta=0`，`81,968 B`／`241,728 B`）及 `HashMap.clear()` 实测日志；修正 `TrackedObj` 并收窄墓碑与 `clear()` 结论为实测范围 |
| 容量、值与键引用释放盲点 | `TRACEABILITY.md` 混用 `capacity`、`Int64.Max` 无法由公开循环覆盖、`maxSize=0` 拒写、删除零散列计数与键对象释放未列 | 区分逻辑 `size <= maxSize` 与内部 `order.size <= maxSize`；补 `nextOrderCapacity` 包内边界单测、`maxSize=0` 拒写、`remove(None)` 返回 `Some(None)`、`valueAt` 正常与边界、后缀零 `hashCode`/`==` 计数及键值/新传入等键/扩容旧数组/旧迭代器释放断言 |
| §6 场景矩阵对齐与非目标分离 | `S008` 混入已延后 `LinkedHashSet` 布尔语义、`T006` 混编 C1、`COLL-LHM-CLEAR/REENTRY/PACK` 缺对应行 | `docs/oros/collection.md` §6 新增 `P011`/`P012`、`S012–S014`、`T007–T008`，使 `T004–T007` 专属于 `D-060` `LinkedHashMap`，`S008`/`T008` 明确隔离给候选 `LinkedHashSet` |
| 跨文档精确性 | 异常未写全名 `std.collection.ConcurrentModificationException`、`collection.md` 头部与 §6 前后措辞不一致、`PROGRESS.md` 历史表未限定时点 | 全部 6 份文档同步更新并统一签名、异常全名、原型名标注与历史表时点说明 |

`C2-LHM-REV2` 与 `C2-LHM-REV3` 独立复审：逻辑设计侧（`DesignLogicReviewer`）与可追溯／证据侧（`TraceabilityAndEvidenceReviewer`）就 `REV2` 全部闭环项、非空 `clear()` 预构 `HashMap(0)` 原子替换（依据 `c0_hm_clear_atomic_20261221.log` 实测 `HashMap<Int64, Int64>(0)` 分配 `320 B` 及 `c0_hm_clear_vs_new0_20261221.log` 紧内存原子保持，并纳入 `COLL-LHM-OOM`）以及 `R3-N1`／`R3-N2` 归档收口，均给出 **`APPROVED_FOR_DESIGN_FREEZE`**（开放发现归零）。绑定受审冻结对象 blob：`DECISIONS.md` `b29b4e2694b9176ac5c21fc2c81708ab965a6034`、`IMPLEMENTATION_PLAN.md` `438addbbbf586383cdd4875a09a56c4b1ccaf99e`、`TRACEABILITY.md` `aa2467f03089a97952ba2c3f3827cecf8c97d218`、`docs/oros/api.md` `9f6305ca0e55be00675d90032abb7f1f87854a07`、`docs/oros/collection.md` `fe845c238ee6f714be83a13937aecd970b0f6ff7`。本轮双侧独立放行仍不构成维护者批准或制品/支持资格，实施须待维护者正式批准后方可开始。

### P2-01-collection 独立代码与验收复审

- **代码审查（`CodeReviewer`）**：Round 1 出具 `CHANGES_REQUESTED`，定位 1 项 `[P1]`（`insertNew` 使用 `HashMap.add` 会覆盖既有键导致非确定键路径下 `index`/`order` 分裂）与 3 项 `[P2]`（随机模型步数 4,000 与高限键域未饱和、重入测试 3 处判别缺口、旧 `static-negative.log` 残留）。修复为 `HashMap.addIfAbsent`、迭代断链清零 `token = None`、5,000 步高域随机模型、补全重入回调读写/早退覆盖及 `flakyKeyDuplicateAddIfAbsentPreservesIndexAndOrder` 回归后，Round 2 核验 §2.5 全指标达标（288 SLOC / 15 直接方法 / 最大函数 30 SLOC / 最大嵌套 2）并出具 `APPROVED`。
- **验收复审（`AcceptanceVerifier`）**：Round 1–2 核对全部单测、三路 OOM 堆栈、负编译、`WeakRef` 回收与 Daily `collection-values` 隔离运行，并在 Round 2 检出 `combined` 构建未排除 `src/core/src/testing/*`（`liboros.so` 导出 147 个 `oros.testing` 符号）及文档残留 `HashMap.add` 表述。按 `scripts/validate_packaging.sh` 规则排除 `src/core/src/testing/*` 重建 `liboros.so`（8,050 符号中零 `oros.testing`/`ol_*`/测试属性符号）并同步文档后，Round 3 核对 11 项输入与 31 项回执摘要全部一致，`COLL-LHM-CAPACITY` 至 `COLL-LHM-PACK` 12 项全部 `pass`，出具 `APPROVED`。

## P2-04 独立设计评审

`P204-REV1`：Linux x86_64、指定 Daily、显式静态 provider。初稿计划 blob `1517b924b675eb7a2fb44b61409ab0ee894f0856`；复核候选 blob `789008b9e3fc55cacb4aa8cf572b50aafcbe0b6c`、义务表 blob `fdd8a12055bbeff90ae3a9570ae01c9bf75e9fd9`，设计输入清单 SHA-256 `c1f95933891297bf3a3b54333cb174188f359c64cba1da0279c831be47543151`。依据 [NE11／13／14](../oros/native-io.md#10-规范轨迹)、[Native I/O §9](../oros/native-io.md#9-背压与退出) 与现有公开 `LinuxStreamEngine.adopt`。`P2-01` 与 `E-P2-059` 满足开工前置；流资格不授予进程资格。

候选修订已写明：手工会话停机先关闭父侧 stdin；捕获供给完成后关闭 stdin；终态读故障关闭失败端、保留原错误和前缀，另一输出继续排空。原稿对应缺口不再列为开放项。

两位独立审阅者分别核对启动、接管与回收，以及输入、捕获与选配。结论：设计不签收。现有原型的接口和调用路径仅用于交叉核对，不计进程实现或制品验收。

| 发现 | 触发与影响 | 修订与复审判据 |
| --- | --- | --- |
| `P204-R1-01` · P1 · `PROC-ATTACH`：单端接管的所有权转移不能靠 `adopt` 是否返回判断 | [`bindStream`](../../src/core/src/io/engine.cj#L266) 先 `assemble` 登记 binding 并提交，再构造 `StreamViews`，后者分配 Async／Direct 视图。若此处抛 `Error`，调用方无视图，但已登记 binding 仍接管 fd；若调用方按「失败仍自有」关闭，后续 provider close 可误关被复用的 fd。`E-P2-059` 的提交前回滚不覆盖此窗口。 | 让可失败的视图构造发生在所有权转移前，或使用能明确交代所有权的接管协议；定义管线提交与停接纳谁先胜。注入视图构造的真实失败，核对原错误、无部分视图、未移交 fd 的 flags 不变及恰好关闭一次；另钉住停机与最后一次提交的两种先后。 |
| `P204-R1-02` · P1 · `PROC-CAPTURE`／`PROC-REAP`：捕获可以阻止引擎进入流收尾 | 候选停机「仍等捕获的真实收尾」，但捕获等两路读终态。直接子进程已回收，后代仍持 stdout 写端时不提供 EOF；等待捕获自然排空与 Native I/O §9「本地释放不等对端 EOF」冲突。现有 stream `shutdown` 只收拢 stream worker，不能代替进程回收所有者。 | 指定拥有流宿主和进程回收者的对外停机入口，区分正常捕获、引擎停机及底层流故障。让捕获流退役，保留准确前缀和原错误或停止结果，不伪造 EOF。固定后代持写端不释放，断言无需其 EOF 也完成本地关闭；另固定一个受管 PID 未回收，断言两次 `shutdown` 均不能成功。 |
| `P204-R1-03` · P1 · `PROC-CAPTURE`：三路并发没有额度进展保证 | `ProviderEngine.ordinaryRefusal` 允许 `ordinaryCompletions=1`，且完成 credit 和 native 字节可被其他 binding 占用。stdout 读若先持有唯一 credit 而子进程在等 stdin，stdin 写会 Busy；「并发供给」本身不能破环。 | 明确三路所需额度如何隔离或预留，或配置不足何时拒绝；容量拒绝与运行中的 I/O 失败分别判定。固定最小配置与共享宿主额度被占用，证明可区分的启动前拒绝或仍可完成，不能只测宽裕配置。 |
| `P204-R1-04` · P2 · `PROC-ADMIT`／`PROC-ATTACH`：零 spawn 的拒绝范围不明 | `PROC-ADMIT` 写「容量拒绝时零 spawn」，而设计只整批预留子进程额度和启动／退出记录。`adopt` 逐端调用 `bindStream`，`maxBindings` 满额可在 spawn 后返回 `Busy(0)`，即使子进程额度充足。 | 明确零 spawn 只指哪些额度，或把绑定额度纳入整体预留；分别固定预留拒绝与已接管一端后的绑定容量拒绝，记录 PID 数、fd 移交与回收，而不只检查 Busy。 |
| `P204-R1-05` · P2 · `PROC-CAPTURE`／`PROC-EXIT`：捕获拓扑及失败结果没有闭合 | 两路捕获未说明中间段 stderr、各段退出值及 stdin 供给失败如何归属。若只排空末段输出，前段可写满 stderr 后阻塞。草案承诺一端失败仍保留另一端结果，但原型捕获异常直接走 `handle.result.fail(error)`，不会交付其他路前缀及退出值。 | 明确 capture 支持单命令还是多段、每路终态和各 PID 的退出结果；若多段，固定中间段写满 stderr 并失败、末段正常退出。注入正前缀后的读故障或部分写后 `EPIPE`，核对原错误、失败端退役、另一端完整前缀与真实 `Exited`／`Signalled`；不能只断言捕获抛错。 |
| `P204-R1-06` · P2 · `PROC-STOP`／`PROC-REAP`：断言不足以区分停止、exit 和回收 | `PROC-STOP` 同一轨迹只有两位观察者，却要求一位取消、一位到期后还有观察者取真实 exit。`PROC-REAP` 只断言停机等待，不能辨别 `waitid` 已观察但仍未 `waitpid`、流实际释放与 credit 复用；「每槽回收者」与「唯一回收者」也须明确为每个 PID 唯一，不阻塞其他 PID。 | 用三位观察者或两组双观察者；捕获用同一 `waitResult` 的不同 token，断言停止者不改原结果，无需第二入口。分别记录 exit 发布、回收、流释放与引擎退出；钉住一 PID 的 `waitid`／`waitpid`，验证另一 PID 不被阻塞。定义宿主启用自动回收时的拒绝条件与意外 `ECHILD` 的失败交付；区分 PID 名额和仍待交付、确认的退出记录。 |
| `P204-R1-07` · P2 · `PROC-CAPTURE`：内存预算没有明确覆盖哪些存储 | 候选只检查保存 stdout／stderr 的前缀上限，原型另外检查 `input.size + limits.totalBytes` 是否超引擎上限，并复制 stdin；scratch 与仍在运行的捕获也有独立寿命。调用方不能从草案判断前缀刚好达上限且 stdin 非空是否允许。 | 分开定义前缀上限、stdin 快照、scratch 及引擎总额度，明确何时预留／归还。测试前缀预算正好用尽、stdin 非空、独立超一字节与并发容量用尽；失败必须可与已启动捕获的 I/O 错误区分。 |

本轮为静态评审，未运行进程场景，`PROC-*` 仍为 `not-run`。`PROC-ARGS` 的绝对路径、显式参数／环境与无 shell 方向可保留；`PROC-PACK` 保留未选配、静态选配及漏 archive 三条独立消费，不要求为纯包额外添加执行入口。实现时分别验证 archive 的生产成员、最终链接与无探针，不授予 combined、libuv 或非 Linux 资格。下一步按上述 ID 修订候选与判别断言，再做复审。

`PROC-ARGS` 文书补强：候选的 NUL 拒绝写在环境条目后，容易读成只约束环境。当前 [`ProcessCommand` 构造](../../src/core/src/process/process.cj#L13)已逐项校验 `argv[0]`、后续参数及环境键和值。修稿应明列这些入口，并分别加「拒绝且零 spawn」断言；这是契约和断言精度问题，不是已证实的参数截断。

## P2-04 独立设计复审

`P204-REV2` 复核 [`P204-REV1`](#p2-04-独立设计评审) 的七项发现与参数校验附记。设计 blob `aabc388249e0d148f93e6db018029de9dd6fb911`，义务表 blob `cfab0673ef6c4945ee938b5026e861d6ecbaee76`，决策表 blob `4f073e8f744876f7dcfd796e95c26e9baf6fe188`，输入清单 SHA-256 `5f4f4fb6621ffc8d84f31d5c7107fe2937b655dcadc7ea2c259c8d924bb4a70e`。两位未参与修订的审阅者分核生命周期／所有权与捕获／配置。

| 前轮发现 | 本轮修订与验收轨迹 |
| --- | --- |
| `P204-R1-01` | `adopt` 的可失败动作放在单端提交前；停接纳与管线提交同门；`PROC-ATTACH`／`PROC-ATTACH-STOP` 核对 flags、fd 复用及两个胜序。 |
| `P204-R1-02` | 进程引擎独占宿主并负责停机；`PROC-SHUTDOWN` 分别钉住后代持写端、同宿主另一会话通知故障、实际 `SIGPIPE` 与外部宿主隔离。 |
| `P204-R1-03` | 每会话三方向的独立宿主容量；`PROC-ADMIT-IO` 判别三类额度少一、精确容量背压和两个同时会话。 |
| `P204-R1-04` | `PROC-ADMIT` 的零 spawn 限整体接纳；`PROC-ATTACH` 区分已启动后的系统／接管失败和回滚。 |
| `P204-R1-05` | 保留多段管线，stderr 合并、各段 exit 和三路终态分别保留；`PROC-CAPTURE`／`PROC-CAPTURE-FAULT` 覆盖中间段及带部分量的混合失败。 |
| `P204-R1-06` | `PROC-STOP`／`PROC-REAP`／`PROC-REAP-FAULT` 区分观察取消、交付 exit、回收与记录 ack，验证逐 PID 责任和 `ECHILD`。 |
| `P204-R1-07` | `PROC-CAPTURE-BUDGET` 分开判定输出前缀、stdin 快照和活跃捕获总额度，归还随真实退役。 |

捕获侧复审确认三路额度、结果和内存三项在设计层闭合。窄幅补强把 `chunkBytes` 与各方向 payload 绑定，明确活跃捕获一次足额预留且不与 `N` 强制绑定，区分两手工会话的流压力与两捕获的内存压力；`PROC-ARGS` 对五类 NUL 入口逐例断言，`PROC-PACK` 明确检查选配图不含 `oros.net`。生命周期条款未随此补强变动。

合并候选输入清单 SHA-256 `04670d776bab8d938c55667d00894a88a4fd39c15d81e5733885754280a47a36`。生命周期复审再发现两个缺口，已修订并交原审阅者核对：

| 本轮新发现 | 补强与判别断言 |
| --- | --- |
| `P204-R2-01` | 停机或提交输给停机时，不能遗留预启动／运行中的捕获任务、未发布结果槽、字节预留和会话引用。`PROC-ATTACH-STOP` 在失败返回前验证回滚；`PROC-SHUTDOWN` 分别扣住任务退出与最后控制引用，证明即使局部流和 PID 已收拢也不能先成功。公开结果仍可重读。 |
| `P204-R2-02` | 通知故障不会把 `waitid`／`Signalled` 当成实际回收。故障停机仍须等所有健康 PID 的 `waitpid`；只有该 PID 自己的已记录所有权故障才能失败收束。`PROC-REAP-FAULT`／`PROC-SHUTDOWN` 扣住健康 PID，核对 `isReaped` 转换、实际回收恰一次及两位停机者收到同一原故障。 |

**签收：设计复审通过。** 生命周期审阅者复核终稿后确认 `P204-R2-01`、`P204-R2-02` 闭合，无新阻塞；连同捕获侧结论，`P204-R1-01` 至 `P204-R1-07` 均在设计层关闭。签收对象：设计 blob `88181d302f522171b9e9e14493fc03e0653b0385`、义务表 blob `b6b1a76e951dba7da80840521fbe1c53ee8be978`，输入清单 SHA-256 `0f59bd6e43ef6c5aca5727dee41aa6a7847d147125f6492efc44fbaeb14a615d`；签收后只同步设计标题与链接。

`P2-04` 的最终实现签收见 `E-P2-087`；`P2-05` 已解锁。这不代替应用退出码、取消观察者和真实子进程回收的独立验收。

**应用设计复审。** `TOOLS-TERM` 已签设计：`3 > 4 > 5` 唯一决定 I/O 故障、阶段非零和超限共存时的退出码；不丢已取得的真实向量。`APP-EXIT` 已签设计：两个独立监听端、逐键来源、65536 解码边界、截断的逐次／累计进度及清理后退出分别观测。两项均不代替前置实现验收。

## 恢复步骤

1. 从[独立交付审查](../oros/delivery-audit.md)确认整改候选的当前裁决和未决义务；上表只用于回查历史。`P1-04` 的旧签收绑定 `3c81a711c3`／`E-P1-049`，不得作为新源码的前置证据。
2. 先证实目标断言在旧路径上能识别缺口，再跑定向场景和同一源码的完整 Daily 验证。若只是变更验收判读，可对留存日志的副本运行 `scripts/matrix.py`，保留旧矩阵；重算不会产生新的运行证据。
3. 交接时更新工作包状态、义务 ID、证据组、未完成理由及下一处文件／符号。证据或结论变更时保留旧组及其范围，不覆盖历史记录。
