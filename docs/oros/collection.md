# Collection 基础设施专项：需求评审与设计

> [D-067](../../DECISIONS.md#d-067以泛型容器原入口为性能对照主体) 增补：以下 C0–C5
> 设计与原签收仍对应当时的实现。现版泛型容器按完整类型实参选择单一存储；
> `Int64` 路径与自然序队列见 [API 手册](api.md#集合容器与算法增量d-061)。
> [D-074](../../DECISIONS.md#d-074通用泛型容器性能与可观察行为) 的通用保序表删除时只移动后缀行号，
> 不重算后缀键的哈希或比较。通用向量按上限主动扩容，小型有序队列按出队序遍历，升级须配套重编。
> 通用索引压力探针使用 `LinkedHashMap<Int64, UInt64>`；整数键值对的紧凑表另验扩容与恢复。

**C0 与 C2 `LinkedHashMap`（[D-060](../../DECISIONS.md#d-060c2-插入保序映射-linkedhashmap)）已通过独立代码与验收复审签收（`12/12 pass`，[验收账本](../../evidence/p2/p2-01-collection/acceptance.tsv)，限 Linux x86_64 GNU、Daily `1.3.0-alpha.20261221001010`、纯库静态及重定位 `combined` 消费，独立服务器正式性能对比仍为 `not-run`）。** 公开签名与语义见 [API 手册](api.md#插入保序映射d-060)。**2026-12-24 依 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 与 [D-062](../../DECISIONS.md#d-062接受最新-130-cjnative-daily-sdk) 完成 C1–C5 实现、独立验收与独立 NUMA `pyperf` 观测采样（不含 C6）**：Rev 4 冻结设计（[collection-c1-c5-design.md](collection-c1-c5-design.md)）及 10 个独立切片已在 Daily `1.3.0-alpha.15 (cjnative)` 通过三轮独立代码审查、验收审计及独立 NUMA 服务器 `pyperf 2.9.0 --rigorous` 观测采样（2026-12-24 快照 `102/103 pass`）。2026-12-25/26 依 [D-063](../../DECISIONS.md#d-063collection-专项受控-frozen-与具体类型增量追平标准库) 补充受控 `@Frozen`（仅 `BitSet`/`BoundedDeque<T>`）、`oros.algorithm` `String` 重载及 7 个零 `@Frozen` 具体 `Int64*` 容器并完成复测（`0.556×–1.570×`，见 [perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md)），经 `CodeRevD063R2`（`PASS`）与 `AcceptRevD063R2`（`ACCEPTED_WITH_NOTES`，[D-063 快照](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)）复审后，当前 C1–C5 **103/103 `pass`、`0 partial`、`0 stale`**（另 `COLL-D063-*` `10/10 pass`）；API 说明见 [api.md](api.md#集合容器与算法增量d-061)；`C6` 维持暂缓。

本专项归入[工具基础工作包](../engineering/IMPLEMENTATION_PLAN.md)的 [TOOLS-VALUE](../acceptance/TRACEABILITY.md)。[COLLECTION-OPTIONAL](non-network-completeness.md) 初审结论已由 [D-060](../../DECISIONS.md#d-060c2-插入保序映射-linkedhashmap)（`LinkedHashMap`）与 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5)（`C1–C5` 强制立项）覆盖；旧验收没有包含新容器。C0–C6 是本页的工作分组，不改变[路线图](../../ROADMAP.md)或重开已签收的工具链。

## 1. 哪些需求值得独立建设

| 需求 | 现有证据和替代方案 | 评审建议 |
| --- | --- | --- |
| 保留首次插入顺序，覆盖不移位，按位置取键 | [serialization.Map](../../src/core/src/serialization/value.cj#L256) 与 [JsonObject](../../src/core/src/json/lib_json_value.cj#L2577) 均重复维护名称数组和键值表；前者先插数组再写表，在 `1.3.0-alpha.20261126001016` 的 `8MB` 堆实测 `OutOfMemoryError` 分裂为 `6928/6927`。仅用链表会使[配置展开](../../src/core/src/config/config.cj#L206)按位遍历退化为平方级 | C2 主场景，优先冻结设计。保留常数时间 `keyAt`、OOM 提交一致与无后缀重散列删除，接受线性删除；不自动迁移旧包或改变序列化规则 |
| 首次出现去重，截取前 N 个不同值 | [CLI 补全](../../src/core/src/cli/completion.cj#L79) 同时维护 `HashSet` 和 `ArrayList`；[外部断言](../../examples/tools/src/cli_extension.cj#L55) 要求两个 `json` 不挤掉 `json-lines`。C0 实测 `HashSet.add` 加 `ArrayList` 2,000 项占 `685,680 B`，带条目的集合方案占 `886,976 B`（多 `29.4%`） | 只增不删点位优先用 `HashSet.add` 布尔返回简化；仅当确实需要删除和顺序失效语义共享时才公开 `LinkedHashSet` |
| 稳定删除一批元素，谓词失败后可以继续用同一个列表 | 全仓生产源码无 `removeIf` 调用；[CookieJar.purgeExpired](../../src/core/src/http/cookie.cj#L545) 采用无异常的倒序逐项删除。C0 证实新基线仍会在抛错时损毁标准列表，但 `20261221` 已修复自插入，且泛型 `Array<Option<T>>` 令整数槽占用翻倍 | 2026-12-23 原建议暂不立项；已由 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 强制立项，冻结设计见 [C1 §1](collection-c1-c5-design.md#1-p2-01-collection-c1oroscollectionvectort)（`APPROVED_FOR_DESIGN_FREEZE`） |
| 排序、缓存、资源交接 | [配置键快照](../../examples/tools/src/config_graph.cj#L32) 按字典序；[缓存](../../src/core/src/cache/lru_cache.cj#L7) 区分访问序和写入序；[资源池](../../src/core/src/pool/admission.cj#L74) 持有可撤销的等待节点 | 排除。插入序不满足这些契约。保留 [D-050](../../DECISIONS.md#d-050第三批资源复用与指标采集) 的淘汰和交接职责 |

**贯穿场景。** 独立工具按输入顺序编辑字段，再从多组字段名生成有限额的补全候选。写入 `b:1, a:2, b:3` 后输出 `b:3, a:2`；删除 `b` 再写 `b:4` 后输出 `a:2, b:4`。将其键与 `a, c` 合并，限三个不同候选，得到 `a, b, c`。这是拟议的外部消费，不是现有包已经迁移的声明。

### C1 / C2 Set 立项评审结论（2026-12-23 历史证据与 2026-12-24 覆盖）

2026-12-23 证据复核结论如下（事实保留，不删除风险记录）；**2026-12-24 维护者通过 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 显式覆盖准入门槛，强制立项并完成 C1–C5 实现、验收与 NUMA `pyperf` 采样（经 `D-063` 复审与 Round 3 严格同版本补测后 `T002–T003`、`T008–T014` 均为 `pass`：2026-12-24 `-O2` `1.85×–12.26×`，2026-12-26 `D-063` R1/R2 `0.556×–1.570×` + R3 5 对闭合收口）**：

| 候选 | 原立项门槛 | 2026-12-23 事实证据 | 2026-12-24 裁决 |
| --- | --- | --- | --- |
| C1 `Vector` | 需要保留同一列表身份、且谓词抛错后仍要求原内容与迭代资格不变的批量删除消费方，且标准组合不能同时满足语义与成本 | 全仓生产源码无 `removeIf` 调用；[`CookieJar.purgeExpired`](../../src/core/src/http/cookie.cj#L545) 为无异常倒序逐项删除；C0 实测标准 `ArrayList` 抛错批删仍损毁，但现有消费可用 `filter` 替换或纯算法助手；无保留对象身份的消费方 | D-061 已验收（[acceptance.tsv](../../evidence/p2/p2-01-collection-c1/acceptance.tsv)，`12/12 pass`，`T002–T003` `pass`） |
| C2 `LinkedHashSet` | 需要删除/清空与插入顺序失效语义共享的消费方，且不能由 `HashSet.add` 布尔返回加列表满足 | 唯一保序去重消费 [`CLI CompletionList`](../../src/core/src/cli/completion.cj#L79) 只追加/包含，`HashSet.add` 布尔返回足够；C0 2,000 项 `HashSet+ArrayList` 为 `685,680 B`，带条目集合为 `886,976 B`（多 `29.4%`） | D-061 已验收（[acceptance.tsv](../../evidence/p2/p2-01-collection-c2-set/acceptance.tsv)，`12/12 pass`，`T008` `pass`） |

### 工作分组与退出条件

| 分组 | 范围 | 状态与退出条件 |
| --- | --- | --- |
| C0 | 指定 SDK 行为、标准组合对照、公开泛型存储试验 | 已完成（`1.3.0-alpha.20261221001010`）。按候选比较契约和代价 |
| C1 | `Vector`：同一对象上的有界修改、批量失败保证 | 已实现并通过独立验收（[c1/acceptance.tsv](../../evidence/p2/p2-01-collection-c1/acceptance.tsv)，`12/12 pass`，`T002–T003` `pass`） |
| C2 | `LinkedHashMap`、`LinkedHashSet`：插入保序、去重和独立快照 | `LinkedHashMap` 按 D-060 签收（`12/12 pass`）；`LinkedHashSet` 按 D-061 验收（[c2-set/acceptance.tsv](../../evidence/p2/p2-01-collection-c2-set/acceptance.tsv)，`12/12 pass`，`T008` `pass`） |
| C3 | `BitSet`、`PriorityQueue`、固定容量双端队列 | 三项均已验收（[pq](../../evidence/p2/p2-01-collection-c3-priority-queue/acceptance.tsv) `10/10`、`T010` `pass`；`BitSet` `9/9`、`BoundedDeque<T>` `9/9` 已在 [D-063 快照](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)复审通过，`T009`/`T011` `pass`）。保留 [DNS 偏移标志](../../src/core/src/net/dns_wire.cj#L833) 仅需 14 位上界等现状说明 |
| C4 | `MultiMap`、`MultiSet`、`BiMap` 及 `oros.algorithm` 集合算法 | 四项均已验收（`MultiMap` `12/12`、`MultiSet` `12/12`、`BiMap` `13/13`、`T012` `pass`；`oros.algorithm` `7/7` 已在 [D-063 快照](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)复审通过，`T013` `pass`）；[HTTP 头](../../src/core/src/http/model.cj#L279) 不自动迁移 |
| C5 | 外部消费、差分、成本对照和独立验收 | `7/7 pass`（[c5/acceptance.tsv](../../evidence/p2/p2-01-collection-c5/acceptance.tsv)，`T014`）；`COLL-C5-PERF` 已依 `D-063` Round 3 严格同版本补测与收口门槛转为 `pass`（[perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md)，2026-12-24 `-O2` `1.85×–12.26×`，2026-12-26 `D-063` R1/R2 `0.556×–1.570×` + R3 5 对闭合） |
| C6 | 普通哈希表、排序树及各自的集合 | 暂缓（不在 D-061 立项范围）。仅当公开标准能力阻碍已确认契约或对照证明成本不可接受时重审；链表、并发与持久化集合不在本轮 |

## 2. C0：把上游行为与 Oros 需求分开

C0 已按要求切到 Linux x86_64 GNU、cjnative Daily `1.3.0-alpha.20261221001010`（普通模式）执行 T001 与存储／OOM 对照，并与历史基线 `1.3.0-alpha.20261126001016` 及 `1.2.1` 分开记账；历史全库交付资格仍以 [SUPPORT](../../SUPPORT.md) 为准。依 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 与 [D-062](../../DECISIONS.md#d-062接受最新-130-cjnative-daily-sdk)，C1–C5 已于 `1.3.0-alpha.15 (cjnative)` 完成实现、独立验收与独立 NUMA 服务器 `pyperf` 采样（`T002–T003`、`T008–T014` `pass`，含 `COLL-C5-PERF` D-063 R3 收口门槛）；D-060 `LinkedHashMap` 对应的 `S007`、`S009–S014` 与 `T004–T007` 保持 `cd01e83` 签收快照（`12/12 pass`）。

| 观察点 | `1.3.0-alpha.20261221001010` 实测 | 历史分版实测（`20261126`／`1.2.1`） |
| --- | --- | --- |
| 批量删除 | `[1,2,3,4,5]` 选 1 在 3 抛错后剩 `[2,2,3,4,5]`（`size=5`）且旧迭代器读到 `Some(2)` 未抛异常；全 false 后旧迭代器抛 `CME()`（`LinkedList` 保留有效） | `20261126` 与 `1.2.1` 均一致；`ArrayList.add(all: self, at: 1)` 在 `20261126`／`1.2.1` 损毁为 `[1,1,0,0,2,3]`，在 `20261221` 已修正为 `[1,1,2,3,2,3]` |
| 映射与集合 | `HashMap` 含 `Float64.NaN` 时 `hm == hm` 与 `hm != hm` 同为 `true`；相等键覆盖保留首次键对象；`HashSet`、`TreeSet`、`HashMap.keys()` 自删除均在首项后抛 `CME()` 剩 `[2,3]` | `20261126` 与 `1.2.1` 均一致；不能由此推断普通查找不可用 |
| 遍历次序 | `TreeMap`／`TreeSet`（1..19）`iterator` 升序、`forEach` 层序 `[6,12,1..5,7..11,13..19]` | `20261126` 与 `1.2.1` 均一致，不等于插入序 |
| 历史修正 | `ArrayDeque`／`ArrayQueue` 移位后 `reserve`（含回绕）已保持原序和全量元素；`LinkedList.splitOff` 首节点拆分原表归空且后续修改独立 | `20261126` 与 `1.2.1` 的移位 `reserve` 仍丢失元素为全 `0`；`1.2.1` 首节点拆分留坏表头，`20261126` 已修正 |

**C0 存储与 OOM 实测（`1.3.0-alpha.20261221001010`）。**

- **泛型存储与引用释放**：`Array<Option<T>>` 在 `Option<Int64>` 与具体类 `Option<TrackedObj>` 上均可编译并区分空槽 `None` 与有效 `Some(None)`；隔离栈帧 + `WeakRef(..., CleanupPolicy.EAGER)` 验证 `ProbeVec`、`ArrayList`（含 `remove(range)`）和 `HashMap` 均能解除已删／替换／清空槽的强引用，且存活及快照对照组保持有效。
- **空间、容量与清理行为**：在 `cjHeapSize=512MB`、`gcDelta=0` 窗口下测得 10,000 槽 `Array<Int64>` 占 `81,936 B`、`Array<Option<TrackedObj>>`（具体类，含 1 实例）占 `81,968 B`（空指针压缩）、`Array<Option<Int64>>` 占 `163,864 B`（`2×`）、`Array<Option<Option<Int64>>>`（含 1 实例）占 `241,728 B`（`2.95×`）。同进程 `gcDelta=0` 局部观测 2,000 次整数追加 `ProbeVec` 占 `208,480 B` 对比 `ArrayList` `81,336 B`（`2.56×`）。标准 `ArrayList` 在 `cap=4` 时 `reserve(1)` 与 `add` 均扩到 `6`，无法严格守住任意 `maxSize` 容量上界；非空 `HashMap.clear()`（`cap=6927`）保留桶容量但 `gcDelta=0` 重分配 `360,096 B`（空表再清为 `0`），而 `HashMap<Int64, Int64>(0)` 仅固定分配 `320 B`（`cap=0`，`gc=0`，`c0_hm_clear_atomic_20261221.log`）并在 `8MB` 紧内存 OOM 失败时保持既有映射 `missing=0`、可继续读写迭代（`c0_hm_clear_vs_new0_20261221.log`）。
- **受限堆 OOM 一致性**：在 `ulimit -v 1048576`、`cjHeapSize=8MB`（对照 `128MB`）实测：`ProbeVec.reserve`、`ArrayList.reserve`、`HashMap.reserve`、`HashMap.add` 自然扩容（35,065 项，分配 `1,683,120 B` 失败）均保留全部既有键值、无半插入键，且后续覆写、删除和迭代可用；含 5,000 个墓碑后 `add` 扩容 OOM（`size=35,065`）保留既有键值、已删键维持缺失、无半插入键且迭代计数一致（未对该墓碑用例另执行 OOM 后覆写/删除）。C0 原型 `CompactMap`（`size=6927`/`4618`）在 `HashMap.add` 处失败后保持 `size == indexSize` 与逐位一致。未审封闭二进制源码，不形式化担保其他未测负载因子分支。

## 3. 包边界与共同语义

拟放在 [core 模块](../../src/core/cjpm.toml) 的 `oros.collection`。遵守[生产包表](packages.md#1-生产包职责与阶段)：只用公开标准能力，复用 `Iterable`、`Iterator`、`Array`、`Option`。不引入私有布局、原生依赖、后台任务、测试包或新的迭代协议。不直接扩展标准类型。惰性组合留给 `oros.iter`，不新增 `algorithm`、CLI、序列化或 HTTP 对本包的依赖；迁移须单独评审依赖、公开类型和制品。

- **容量。** 候选构造时显式给出 `maxSize: Int64`，单位为元素或不同键数，允许零，不按上限预分配。负数抛 `IllegalArgumentException`。上限约束逻辑数量，不保证字节数、底层桶数或分配成功。达到上限仍允许替换及去重命中；新增超限抛 `IllegalStateException`，不淘汰。
- **所有权。** 容器拥有存储，不接管元素的关闭协议。快照复制结构，元素仍按值类型或引用类型的原语义共享。删除、清空和替换须解除已不用的强引用；不得把删除等同于立即回收。首版不返回活动视图、可变条目或内部数组。
- **迭代。** 单线程使用，共享时由调用者同步。迭代器借用容器，不缓存旧数组。成功新增、替换（即使值相等）、实际删除或非空清空后，旧迭代器下次取值抛 `ConcurrentModificationException`。查找、预留、无变化和提交前失败不使其失效。已返回 `None` 的迭代器保持结束。可在首次借出时共享一个有效标记，写入提交时使其失效，不为每次写入分配对象。
- **失败边界。** 不翻译原 `Exception` 或 `Error`，不回滚用户对元素内部或其他对象的副作用。写入前检查回调重入，再检查参数和下标，最后按该操作判断剩余额度。只对下文明确的失败承诺原结构不变，不以捕获分配错误后返回空结果代替失败。

## 4. C1：有界动态数组

要评审的是**保留同一列表身份时，批量提交是否值得一个新类型**。新建结果即可满足的场景优先用标准 `filter`。下表是候选操作，不是仓颉已发布签名。

| 操作 | 结果与边界 | 目标成本 |
| --- | --- | --- |
| `size`、`capacity`、下标读写 | 有效区间 `[0, size)`；非法下标抛 `IndexOutOfBoundsException`，不接受负下标 | 常数时间 |
| `reserve(additional)`、`add(value)` | 预留的是额外可追加数量，不是总容量；负数抛 `IllegalArgumentException`。已有空位足够时预留不分配；追加成功仅增加一个元素 | 增长含初始化，耗时 O(新容量)；连续追加摊销 O(1) |
| `insertAll(at, source)` | 插入点 `[0, size]`，先验位置再取源。一次保序插入，返回实际插入数；空源返回 0 | n 个原元素、m 个新元素，O(n+m)，暂存 O(m) |
| `remove(at)`、`removeIf(predicate)` | 单删下标与读取同界，返回原元素；批删按原顺序判定，返回删除数，幸存者相对次序不变 | 单删移动后缀；批删 O(n)，标记最多 ⌈n/64⌉ 个 `UInt64` |
| `clear()`、`toArray()` | 清空保留容量；快照只含有效前缀，返回后可独立修改 | O(n) |

**存储选择。** C0 已验证两条路线：`Array<Option<T>>` 能严格满足 `capacity <= maxSize`、嵌套 `Option` 区分与强引用释放，但对值类型及嵌套 `Option` 存在 `2×`/`3×` 槽膨胀；组合标准 `ArrayList` 单项操作（禁用 `ArrayList.removeIf`，改用标记后压实与 `remove(range)`）能以 `1×` 槽位存储并释放强引用，但 `ArrayList` 内置 `1.5×` 扩容会越过自定义 `maxSize` 容量上界（可按需求选择放松容量上界或重分配）。本类型已由 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 完成实现与独立验收（[§1](collection-c1-c5-design.md#1-p2-01-collection-c1oroscollectionvectort)，采用 `Array<Option<T>>` 与 `WeakRef<VectorModToken<T>>`，[c1/acceptance.tsv](../../evidence/p2/p2-01-collection-c1/acceptance.tsv) `12/12 pass`）；不借用 `zeroValue` 或私有 ABI。

**增长。** 保证 `0 ≤ size ≤ capacity ≤ maxSize`。非负增量先与 `maxSize - size` 比较，再求目标长度；几何增长增量取当前容量的一半、至少一，先截到剩余上限再相加，至少满足本次目标。分配和复制在切换存储前完成。记录旧数组、新数组与暂存源同时存在时的峰值，空列表不靠超大分配测试整数边界。

**批量插入。** 对一般 `Iterable` 只取一次迭代器，不信任声明长度。暂存不超过剩余额度的元素，最多再取一项判定超限，不把上限加一存入计数器。空源在满表也成功。源为自身时，写入前暂存的原序列就是浅快照，不再复制一份。取源失败不修改目标，但已消费的输入不回退。取源全部结束后才移动后缀，提交期间不再访问源迭代器。容量足够时从尾向前移动，再写入暂存值；增长时直接在新数组拼接三段。

**批量删除。** [D-077](../../DECISIONS.md#d-077vector-构造迭代受控-frozen-与单遍-removeif-契约)
调整了 C1 的失败保证。`removeIf` 按下标升序对每个访问到的元素调用一次谓词。无命中不使迭代器失效。
回调期间允许读取，修改同一向量（包括预留）抛 `IllegalStateException`。回调自行捕获拒绝后可继续返回判定结果。
谓词抛出 `Exception` 或 `Error` 时，解除重入限制并原样传播。

- `Vector<Int64>` 和 `Vector<String>` 先标记、后压实，判定失败时原内容、容量和迭代资格不变。
- 其他类型单遍原地压实，回调读取可能看到中间状态。失败时保留抛错元素和未检查的尾段，
  已命中的前缀元素可能已移除；实际删除会使活迭代器失效。

## 5. C2：保序映射和集合

**选首次插入顺序，不选访问顺序或键排序。** [`LinkedHashMap<K, V>`](../../DECISIONS.md#d-060c2-插入保序映射-linkedhashmap) 已冻结并签收；`LinkedHashSet<T>` 经 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 完成实现与独立验收（保留 2026-12-23 无删消费现状，不纳入 D-060；[§2](collection-c1-c5-design.md#2-p2-01-collection-c2-setoroscollectionlinkedhashsett)，独立文件复用 `nextOrderCapacity`，[c2-set/acceptance.tsv](../../evidence/p2/p2-01-collection-c2-set/acceptance.tsv) `12/12 pass`）。名称不承诺内部用链表。键复用标准 `Hashable` 和 `Equatable`，相等须为等价关系，相等键散列相同；在表期间保持稳定。键散列与相等比较仍须遵守 D-060 的不抛错要求。按 D-074，键比较和散列不应依赖调用次序或次数。若回调意外抛错，原失败透传，不提交变更，原迭代器仍有效。查找时允许嵌套只读，修改时拒绝重入读写。不同键即使散列相同也必须可独立查找。首版不定义容器内容的相等、排序或散列运算。

**冻结契约（`LinkedHashMap<K, V> <: Iterable<(K, V)> where K <: Hashable & Equatable<K>`）。** 显式构造 `init(maxSize: Int64)`；不实现 `std.collection.Map<K, V>` 以免引入活动视图或批量删键冲突；完整签名和语义见 [API 手册](api.md#插入保序映射d-060)。

| 操作 | 契约 |
| --- | --- |
| `size: Int64`、`maxSize: Int64`、`isEmpty: Bool`、`contains` | 常数时间只读属性（不拦截重入，总读已提交稳定值）与预期常数时间存在性判定；均不重排、不失效迭代器 |
| `get`、`put`、`remove` | 返回 `Option<V>`，分别为现值、被替换的旧值、被移除的旧值。缺失为 `None`，已存的空选项为 `Some(None)`。相等键覆盖时保留最初键对象及位置，只换值；删除重插用新键对象居末 |
| `keyAt`、`valueAt`、`keys`、`toArray`、`iterator` | `keyAt`／`valueAt` 先查重入再按零起点常数时间取键／值，越界抛 `IndexOutOfBoundsException`；`keys()` 与 `toArray()` 返回独立数组；`iterator()` 产出 `(K, V)`，已结束永久保持 `None`，失效抛 `std.collection.ConcurrentModificationException` |
| `clear` 及候选集合 | 每个不同键只计一次；先查重入，空表早退不失效、零分配；非空 `clear()` 先构造 `HashMap(0)` 原子替换索引再清零 `order` 并保留 `order` 容量，失败保持原表完整可用，成功耗时 `O(n)`（不依赖 `HashMap.clear()`）。`LinkedHashSet`（D-061 立项，未纳入 D-060）拟提供 `add`／`remove`／`contains` 与 `toArray` |

**冻结内部表示与重入／失效机制。** 用标准 `HashMap<K, Entry>` 查找，紧凑顺序表 `Array<Option<Entry>>` 保存同一批条目的引用（`Entry` 为类，按 `gcDelta=0` 的 `Array<Option<TrackedObj>>` 实测享受空指针压缩，`10,000` 槽含 1 实例仅 `81,968 B`）。每个活键恰有一个条目，表中无空洞，索引与顺序表一一对应。查找预期 O(1)，新增预期摊销 O(1)，`keyAt`／`valueAt` 均为 O(1)，遍历 O(n)。删除直接调用 `HashMap.remove(key)`（单次查找）后按条目身份左移后缀、更新移位条目的 `index`、置尾槽 `None`，O(n)；消除按名线性扫描以及按位置反向索引时对后缀键重算散列与比较的开销。

使用单一 `accessState: Int64` 防护重入（`0` 空闲，`> 0` 查找嵌套，`-1` 修改中；重入检查必须在改写状态之前完成，且以 `try/finally` 对 `Exception` 与 `Error` 恢复）：修改回调窗口（`put`、`remove` 置 `-1`）拒绝回调中对全部读写、`clear()`、位置读、快照、`iterator()` 与既有有效迭代器 `next()` 的重入；查找窗口（`get`、`contains` 增减）允许嵌套只读并拒绝写入口（`put`、`remove`、`clear()`），被拒均抛 `IllegalStateException` 且优先级高于早退、越界与容量判断。迭代采用惰性共享 `ModToken(var owner: ?LinkedHashMap<K, V>)`：写入提交置 `token.owner = None; activeToken = None` 立即释放失效迭代器对容器的强引用；`next()` 按 `done -> owner is None (CME，重复调仍抛) -> owner.accessState < 0 (IllegalStateException) -> cursor >= count (done=true, token=None, return None) -> 取值并游标加一`（空表初始 `done = false`，不得在产出末项时预置 `done`）。C0 原型同进程 `gcDelta=0` 局部观测 2,000 次写入：`CompactMap` 占 `952,528 B`，比 `HashMap + ArrayList`（`856,016 B`）多 `11.3%`；无删需求下 `CompactSet`（`886,976 B`）比 `HashSet + ArrayList`（`685,680 B`）多 `29.4%`（正式定版仍须独立进程与服务器对照）。

**提交次序。** 重入校验后，若 `count == 0`，`get`/`contains`/`remove` 直接返回 `None`/`false`/`None` 不调键回调，`maxSize == 0` 的 `put` 直接抛 `IllegalStateException`。否则先查是否命中，再对新键查限额。新增采用**延迟发布**：局部变量 `preparedOrder` 备妥扩容数组（必要时）和条目，`HashMap.addIfAbsent` 成功返回 `None` 后再赋回 `this.order = preparedOrder`、写槽并递增 `count`（若意外返回 `Some(_)` 抛 `IllegalStateException` 且不改动 `order` 与现有索引）。删除直接调用 `HashMap.remove(key)` 后再压实、清尾并置 `None`。覆盖只改已有条目。非空 `clear()` 先在局部变量分配新 `HashMap(0)` 成功后再替换 `this.index` 并清零顺序表（不调用 `HashMap.clear()`，以构造上保证 OOM 失败不损毁原索引或形成半清状态）。失败不能留下只在一侧可见的键。C0 已在 `20261221` 实证 `HashMap` 于 `reserve`、自然扩容及含墓碑扩容 OOM 后保持一致；未审封闭源码，正式验收前仍保留对应断言。

## 5.1 C3：专用紧凑与有序容器（D-061 立项，已冻结）

三项各自设计、评审与验收，共用 §3 的容量／所有权／失败边界（显式上限、不按上限预分配、禁隐式淘汰、非线程安全）：

| 候选 | 现状对照 | 实施前必须冻结的设计要点 |
| --- | --- | --- |
| `BitSet` | [DNS 偏移标志](../../src/core/src/net/dns_wire.cj#L833) 仅需 14 位上界，暂不迁移 | 显式最大位数 `maxBits`、`UInt64` 字数组、`set`/`clear`/`test`/`cardinality`/集合运算（并/交/差/异或）、越界异常与长度不匹配策略、清零高位尾比特不变量 |
| `PriorityQueue` | 离线排序取前 k 项仍可满足非在线需求 | 显式 `maxSize` 与比较器契约、二叉堆上浮/下沉、比较器重入守卫与抛错原子恢复、等键次序声明（不默认承诺稳定）、弱引用释放与失效令牌 |
| 固定容量双端队列 | 标准 `ArrayDeque` 无自定义禁扩容上界 | 显式 `maxSize`（严格禁超界扩容）、环形数组头尾游标回绕、`pushFront`/`pushBack`/`popFront`/`popBack`/`peekFront`/`peekBack`、空满边界、失效令牌与弱引用释放 |

## 5.2 C4：关系容器与算法分工（D-061 立项，已冻结）

四项各自独立设计、评审、实现与验收，遵守 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 的包职责边界：动态维护关系入 `oros.collection`，一次分组／计数／集合算法归 `oros.algorithm`，不自动迁移 [HTTP 头](../../src/core/src/http/model.cj#L279)。

| 候选 | 归属包 | 实施前必须冻结的设计要点 |
| --- | --- | --- |
| `MultiMap` | `oros.collection` | 显式总条目/键数上限、同键多值顺序与是否允许重复值、键删除/空组回收语义、快照隔离与重入守卫 |
| `MultiSet` | `oros.collection` | 显式 `maxDistinct` 与 `Int64.Max` 总计数溢出检查（禁止静默回绕）、计数归零自动删键、`add` 返回新计数与 `remove`/`removeAll` 返回实际移除数、迭代语义 |
| `BiMap` | `oros.collection` | 显式 `maxSize`、严格双端唯一与冲突拒绝、双索引写入/OOM 原子提交与回滚、反向查询与弱引用释放 |
| 集合与分组算法 | `oros.algorithm` | `distinct` 接收 `Array`/`Cursor`，`groupBy`/`countBy`/并交差接收 `Array`；明确输入键稳定性、无容器所有权、异常透传与边界规模 |

## 6. 如何判定可以继续

C0 观察（T001 及存储／OOM 对照）已完成；D-060 `LinkedHashMap` 对应的 `T004–T007`（`COLL-LHM-*`）已通过独立代码审查与验收复审（`12/12 pass`）；依 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 与 [D-062](../../DECISIONS.md#d-062接受最新-130-cjnative-daily-sdk)，C1–C5（Rev 4，[collection-c1-c5-design.md](collection-c1-c5-design.md)）已完成实现、独立验收与独立 NUMA 服务器 `pyperf` 采样，并由 [D-063](../../DECISIONS.md#d-063collection-专项受控-frozen-与具体类型增量追平标准库) 补充受控 `@Frozen`（仅 `BitSet`/`BoundedDeque<T>`）、`String` 重载与 7 个 `Int64*` 具体容器（经 `CodeRevD063R2` `PASS` 与 `AcceptRevD063R2` `ACCEPTED_WITH_NOTES` 复审后，当前 C1–C5 `103/103 pass`、`0 partial`、`0 stale`；`COLL-D063-*` `10/10 pass`）。

### 路径与输入域

| 路径 ID | 条件 | 状态变化 |
| --- | --- | --- |
| P001 | C0 分版对照，含旧实现与已修正行为 | 记录目标实测，不预设标准库必须失败 |
| P002 | C1 容量边界：负、零、刚好足够、超限与溢出 | 拒绝时不分配目标存储、不改内容；预留不改变逻辑长度 |
| P003 | C1 批量插空源、自身、一般源及增长 | 成功只提交一次，源顺序不变 |
| P004 | C1 取源抛错、超额或回调重入 | 目标未提交，输入进度独立 |
| P005 | C1 谓词无命中、部分命中、全中或中途抛错 | 仅正常且有命中时提交删除 |
| P006 | 迭代中有写入、无变化、部分/末项边界、已结束；浅快照 | 失效与快照独立判断；失效或结束时释放容器引用 |
| P007 | 首次插入、负/零/`Int64.Max` 容量、满表、等键覆盖、删除不重散列、重插 | 原位更新或尾部新增，位置、键身份、容量与查找一致 |
| P008 | 去重、同散列不同键、空选项、`Some(None)` 存储与移除 | 键的等价关系决定成员资格，不按值判断缺失 |
| P009 | 键/值在删除、清空、替换、等键覆盖丢弃新键或删后扩容不再使用 | 保留活元素与快照，解除全部过期持有及旧迭代器容器持有 |
| P010 | `preparedOrder` 分配失败、索引写入 `HashMap.addIfAbsent` OOM、非空 `clear()` `HashMap(0)` OOM | 延迟/预构发布保原映射、容量、旧迭代器完整且后续操作可用 |
| P011 | 键回调重入与 `Exception`/`Error` 恢复；空表/非空 `clear()` 原子替换与 `order` 容量保留 | 修改拒重入、查找容只读拒写、`finally` 恢复 `accessState`；空清不失效 |
| P012 | 包依赖隔离、`std.collection.Map` 拒绝消费及静态/`combined` 外部构建 | 无反向依赖、`liboros.so` 纯库消费贯彻场景 |
| P013 | C3 `BitSet` 位边界、`maxBits`、集合运算与尾位清零 | 非法位/负上限拒绝，越界不改状态，高位掩码恒零 |
| P014 | C3 `PriorityQueue` 比较器、堆序、容量、重入抛错与释放 | 异常透传后堆序与旧迭代器按设计保持一致 |
| P015 | C3 固定容量双端队列回绕、禁扩容上界、空满与释放 | 严格 `size <= maxSize`，回绕顺序正确，出队清槽 |
| P016 | C4 `MultiMap`／`MultiSet`／`BiMap` 冲突／溢出／回滚与 `oros.algorithm` 一次算法 | 动态不变量原子维护；算法无持久状态 |
| P017 | C5 外部消费、负编译、差分、独立服务器成本对照与独立验收 | 每项独立取证，某项不通过不由其他项抵消 |

### 场景矩阵

| 场景 ID | 前态、输入与路径 | 预期及必要断言 | 类型 |
| --- | --- | --- | --- |
| S001 | P001，第 2 节四组标准操作 | 断言删除失败后是否出现重复、相等与不等是否互补、自删后是否剩余成员；比较两种遍历的序列、预留前后队列内容和拆分后空表的首尾。按版本分别记录差异 | 基线 |
| S002 | P002，负上限、零上限、非空时预留 `Int64.Max`、空位刚好足够 | 断言参数错误与超限不同，超限前后容量、内容不变；零上限仍可插空源（C1 候选） | 边界 |
| S003 | P003、P006，`[a,b]` 在位置 1 插自身，分别有无空位；另试位置 0、2、3 | 断言中插为 `[a,a,b,b]`，头尾插均为 `[a,b,a,b]`；成功后外部未结束的旧迭代器失效，位置 3 在取源前拒绝且旧迭代器仍有效（C1 候选） | 别名 |
| S004 | P004，余量 2，源有第三项、第二次取值抛错或尝试写目标 | 断言超额只取三项、原异常身份或重入拒绝，旧迭代器可继续，下一次合法写入成功（C1 候选） | 失败 |
| S005 | P005、P006，`[1,2,3,4,5]` 先选 1，访问 3 时抛错；另试全否、删奇数和全删 | 断言失败访问前缀为 1、2、3，原异常透传、列表不变；正常三组删除数为 0、3、5，部分删除剩 `[2,4]`。失败和零删除均保留旧迭代器（C1 候选） | 回归 |
| S006 | P006，预留、同值写入、已结束后写入；修改返回数组和共享对象 | 断言预留不失效，同值写入使未结束迭代器失效，结束仍为 `None`；快照槽独立、对象身份保留（C1 候选） | 所有权 |
| S007 | P007、P008，容量 `-1/0/2/Int64.Max`；等键不同 `tag` 覆盖、删除、新键重插；同散列不同键 | 断言 `-1` 参数错、`maxSize=0` 拒写且不调回调；满表等键覆盖保原 `tag` 且新键超限；删首项后缀零 `hashCode`/`==`，重插换新 `tag` 居末；`keyAt`/`valueAt` 正常与越界精确（D-060） | 顺序 |
| S008 | P007、P008，重复候选 `json,json,json-lines`，限 2；另测满表重复添加、删除缺失键 | 断言首次出现顺序、修改布尔值、无变化时原迭代器有效（候选 `LinkedHashSet` 保留，不属 D-060） | 候选集合 |
| S009 | P008，映射值含 `None`（`Option<Int64>`）及缺失键 | 断言 `put("k", None)` 后 `get` 为 `Some(None)`、`valueAt` 为 `None`、`iterator`/`toArray` 产出 `("k", None)`、`remove` 返回 `Some(None)`，与缺失 `None` 分开（D-060） | 泛型 |
| S010 | P009，保留容器，去除键/值/覆盖新键持有的调用方引用；另测删后扩容与活迭代器 | 断言被删键值、替换旧值、覆盖被弃新键、删后扩容旧数组及（容器不可达时）持失效/已尽迭代器的表均可释放；活元素与快照对照存活（D-060） | 生命周期 |
| S011 | P010，分别在 `preparedOrder` 分配、`HashMap.addIfAbsent` 和非空 `clear()` 构造 `HashMap(0)` 遭遇实际失败或 OOM | 断言原失败未包装、延迟发布保 `order` 容量与原映射内容全部不变、失败键缺失、旧迭代器仍有效、OOM 后 `accessState` 复位且继续 `put`/`remove`/迭代无空洞（D-060） | 失败 |
| S012 | P011，修改回调与查找回调中的各类重入及抛出自定义 `Exception`/`Error` | 断言修改窗口拒重入全部读写/`clear`/既有 `it.next()`（只读属性不拦）且重入优于早退/越界/容量；查找窗口容只读拒写；抛错后 `accessState` 复位可继续（D-060） | 重入 |
| S013 | P006、P011，共享 `ModToken` 全部边界、快照独立性与空表/非空 `clear()` | 断言修改 `keys()`/`toArray()` 返回数组不影响原映射；部分消费后、空表未 `next()` 后、末项未 `None` 前修改均抛 `CME`（再调仍抛）；同令牌 `it1` 先尽 `None` 与 `it2` 互不干扰；空 `clear` 不失效不丢令牌、非空 `clear` 保留 `order` 容量（D-060） | 迭代与清理 |
| S014 | P012，包依赖、负编译不可作 `std.collection.Map` 及静态/`combined` 外部消费 | 断言零 Oros 生产依赖、`liboros.so` 无测试/native 符号，外部消费重放贯穿顺序场景（D-060） | 打包消费 |
| S015 | P013，`BitSet` 0/63/64/65/上限边界、两集长度不同及集合运算 | 断言位读写、计数、掩码清零、越界拒绝与非法输入无副作用（D-061，[§3 已冻结](collection-c1-c5-design.md#3-p2-01-collection-c3-bitsetoroscollectionbitset)） | 位集 |
| S016 | P014，`PriorityQueue` 空/单/满表、重复优先级、比较器抛错或重入 | 断言出队顺序、满表拒绝、异常透传、堆不变量与释放（D-061，[§4 已冻结](collection-c1-c5-design.md#4-p2-01-collection-c3-priority-queueoroscollectionpriorityqueuet)） | 优先队列 |
| S017 | P015，固定容量双端队列头尾交替进出触发多次回绕、满/空边界与清空 | 断言严格上限、首尾元素顺序、失效令牌与弱引用释放（D-061，[§5 已冻结](collection-c1-c5-design.md#5-p2-01-collection-c3-bounded-dequeoroscollectionboundeddequet)） | 双端队列 |
| S018 | P016，`MultiMap` 同键多值删空、`MultiSet` 计数溢出与归零、`BiMap` 值冲突与 OOM | 断言关系原子一致、无孤立键/值、精确返回与弱引用释放（D-061，[§6–§8 已冻结](collection-c1-c5-design.md#6-p2-01-collection-c4-multimaporoscollectionmultimapk-v)） | 关系容器 |
| S019 | P016，`oros.algorithm` 一次分组、频次计数与集合运算（空/重复/异常） | 断言无容器所有权、保序语义、边界与异常透传（D-061，[§9 已冻结](collection-c1-c5-design.md#9-p2-01-collection-c4-algorithmorosalgorithm-增量)） | 算法 |
| S020 | P017，各入选项独立静态/`combined` 消费、负编译、差分模型与独立服务器性能对照 | 断言零反向依赖、无测试/native 符号、模型一致及同机绑定采样（D-061） | 验收与成本 |

### 测试计划

| 测试 ID | 场景与路径 | 输入和判定方法 |
| --- | --- | --- |
| T001 | S001；P001 | 同一小程序按 SDK 分开构建。用 `[1,2,3,4,5]` 选中 1 后在 3 抛错、零删除、含 `NaN` 的值、自删三项、19 个升序键、移位后预留和首节点拆分逐项断言，保留各版实际结果（C0 已执行） |
| T002 | S002、S003、S004；P002、P003、P004、P006 | 使用计数源和指定异常，按操作前快照断言自插入结果，另查取值次数、旧迭代器和失败前后状态（C1，`pass`，[c1/acceptance.tsv](../../evidence/p2/p2-01-collection-c1/acceptance.tsv)） |
| T003 | S005、S006；P005、P006 | 在每次调用前持有迭代器与快照，断言下一项、结束或确切异常及访问序列；在 63、64、65 项时跨标记字边界复查首尾删除（C1，`pass`，[c1/acceptance.tsv](../../evidence/p2/p2-01-collection-c1/acceptance.tsv)） |
| T004 | S007、S009、S012、S013；P006、P007、P008、P011 | 断言 D-060 核心契约、包内 `nextOrderCapacity` `Int64.Max` 算术及 `clear` `order` 容量保留、计数键零散列/零空表回调、共享 `ModToken` 全边界与回调重入/`Error` 恢复（`COLL-LHM-CAPACITY/ORDER/OPTION/LOOKUP/REMOVE/CLEAR/ITER/SNAPSHOT/REENTRY`，已通过独立验收 `core-tests.log`） |
| T005 | S010、S011；P009、P010 | 隔离进程/帧用公开 `WeakRef(..., CleanupPolicy.EAGER)` 与 `ulimit -v 1048576`、`cjHeapSize=8MB` 对照 `128MB` 断言键值/覆盖新键/旧迭代器释放、`preparedOrder`/`HashMap.addIfAbsent`/非空 `clear()` `HashMap(0)` OOM 原子保持及恢复（`COLL-LHM-RELEASE/OOM`，已通过独立验收 `core-tests.log` 及 `oom-*.log`） |
| T006 | S007、S009；P007、P008 | 固定种子生成 D-060 `LinkedHashMap` 随机操作序列（含 `put`/`remove`/`clear`/`keyAt`/`valueAt`/`keys`/`toArray`），断言每步与独立线性键值对数组模型一致；保留种子与最短失败前缀（`COLL-LHM-SNAPSHOT`，已通过独立验收 `core-tests.log`） |
| T007 | S014；P012 | 断言依赖闭包与包内导出边界、负编译拒绝 `std.collection.Map` 与容器 `==`；在静态及 `liboros.so` 重定位 `combined` 外部消费运行贯穿场景 `b:1,a:2,b:3 -> b:4`（`COLL-LHM-PACK`，已通过独立验收 `static-*` / `combined-*` / `reloc-*` / `collection-values.log`） |
| T008 | S008；P007、P008 | 断言重复去重、满表重复添加不失效与释放（C2 `LinkedHashSet`，`pass`，[c2-set/acceptance.tsv](../../evidence/p2/p2-01-collection-c2-set/acceptance.tsv)） |
| T009 | S015；P013 | 对 `BitSet` 断言 0/63/64/65 位边界、集合运算与模型对照及尾位掩码清零（C3，`pass`，原 2026-12-24 快照见 [bitset/acceptance.tsv](../../evidence/p2/p2-01-collection-c3-bitset/acceptance.tsv)，`D-063` 复采见 [d063/acceptance.tsv](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)） |
| T010 | S016；P014 | 固定种子对照线性有序列表校验 `PriorityQueue` 进出队、比较器抛错/重入与释放（C3，`pass`，[pq/acceptance.tsv](../../evidence/p2/p2-01-collection-c3-priority-queue/acceptance.tsv)） |
| T011 | S017；P015 | 对固定容量双端队列断言头尾回绕模型对照、严格容量、失效令牌与释放（C3，`pass`，原 2026-12-24 快照见 [deque/acceptance.tsv](../../evidence/p2/p2-01-collection-c3-bounded-deque/acceptance.tsv)，`D-063` 复采见 [d063/acceptance.tsv](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)） |
| T012 | S018；P016 | 固定种子模型对照 `MultiMap`、`MultiSet`、`BiMap` 的冲突、溢出、归零、OOM 原子性与释放（C4，`pass`，[multimap](../../evidence/p2/p2-01-collection-c4-multimap/acceptance.tsv)／[multiset](../../evidence/p2/p2-01-collection-c4-multiset/acceptance.tsv)／[bimap](../../evidence/p2/p2-01-collection-c4-bimap/acceptance.tsv)） |
| T013 | S019；P016 | 对 `oros.algorithm` 一次分组、计数与集合运算断言空/重复/顺序/异常语义（C4，`pass`，原 2026-12-24 快照见 [algorithm/acceptance.tsv](../../evidence/p2/p2-01-collection-c4-algorithm/acceptance.tsv)，`D-063` 复采见 [d063/acceptance.tsv](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)） |
| T014 | S020；P017 | 按入选项运行静态/`combined` 外部消费、负编译、40/40 OOM、独立验收及独立 NUMA 服务器 `pyperf` 观测采样（C5，`7/7 pass`，[c5/acceptance.tsv](../../evidence/p2/p2-01-collection-c5/acceptance.tsv)；`COLL-C5-PERF` 2026-12-24 `-O2` `1.85×–12.26×`，2026-12-26 `D-063` R1/R2 `0.556×–1.570×` + R3 严格同版本 5 对闭合收口，详见 [perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md)） |

**成本对照。** 同一 SDK、构建模式、输入与结果校验下，比较空表、小表、增长边界、大批删除、反复覆写和删除重插。分别记录构建、按位遍历、更新、快照、临时分配及峰值；含引用和整数负载。准入前固定代表负载、可接受成本和停止条件，正式计时按[仓库性能规则](../../AGENTS.md#81-性能测试在独立服务器运行)在独立服务器执行。没有可比样本不宣称提速。

**评审缺口。** C0（T001、公开泛型存储、`WeakRef` 释放与 `8MB` OOM 一致性）已在 `20261221` 完成实证；C2 `LinkedHashMap` 已完成设计冻结与源码实现（[DECISIONS D-060](../../DECISIONS.md#d-060c2-插入保序映射-linkedhashmap)、[TRACEABILITY `COLL-LHM-*`](../acceptance/TRACEABILITY.md#p2-01-collectionlinkedhashmap-义务)、[API 手册](api.md#插入保序映射d-060)及 [实施计划增量切片](../engineering/IMPLEMENTATION_PLAN.md#p2-01-collectionc2-插入保序映射设计)）。依 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 与 [D-062](../../DECISIONS.md#d-062接受最新-130-cjnative-daily-sdk)，C1–C5 已于 2026-12-24（Daily `1.3.0-alpha.15 (cjnative)`）完成实现、独立验收与独立 NUMA 服务器 `pyperf` 采样（经 `D-063` 复审与 Round 3 严格同版本补测后当前 C1–C5 `103/103 pass`、`0 partial`、`0 stale`，`COLL-D063-*` `10/10 pass`；`COLL-C5-PERF` 2026-12-24 整进程较标准基线慢 `1.85×–12.26×`，2026-12-26 `D-063` 复测 `0.556×–1.570×`，已依 `D-063` Round 3 严格同版本补测与 `perf-notes.md` 收口门槛转为 `pass`；D-063 消费冒烟与负编译已并入 `examples/collection`、`tests/consumer/negative/collection_d063.cj` 与 `scripts/validate_packaging.sh` 并通过完整打包门与 Daily 门（`1.3.0-alpha.15 (cjnative)`））；`C6` 维持暂缓。`C2-LHM-REV1` 至 `C2-LHM-REV3` 已给出 `APPROVED_FOR_DESIGN_FREEZE`；未参与实现的独立代码审查（`CodeReviewer` Round 2 `APPROVED`）与独立验收复审（`AcceptanceVerifier` Round 3 `APPROVED`，`12/12 pass`）已全部签收（[验收证据索引](../../evidence/p2/p2-01-collection/acceptance.tsv)）。本页不扩展历史 `SUPPORT.md` 全库基线；C1–C5 独立 NUMA 服务器 `pyperf` 采样已完成（见 `T014` 与 [perf-pyperf-summary.tsv](../../evidence/p2/p2-01-collection-c5/perf-pyperf-summary.tsv)）。
