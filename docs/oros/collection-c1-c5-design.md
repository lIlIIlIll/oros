# Collection C1–C5 冻结设计规范（Rev 4，`APPROVED_FOR_DESIGN_FREEZE`）

> 状态：`APPROVED_FOR_DESIGN_FREEZE`（2026-12-24，依据 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5)）。
> 独立设计评审：Round 1（`REV-C-1..8`、`REV-R-1..11`）19/19 于 Round 2 关闭并获 `APPROVED_FOR_DESIGN_FREEZE`；Rev 3 修复 `§8.2 BiMap.put` 替换分支 `missingPrev` 回滚遗漏（改为 `BiEntry.value: var`，彻底消除 `forward.add`）并补齐 `§5.2 peek`、`§6.2`/`§8.2` 写方法 `accessState = -1` 显式说明，经 Round 3 定向复核签发 `APPROVED_FOR_DESIGN_FREEZE`。
> 范围：10 个独立切片（`P2-01-collection-c1` 至 `c5`），不含 `C6`，不改动已签收的 [D-060](../../DECISIONS.md#d-060c2-插入保序映射-linkedhashmap) `src/core/src/collection/linked_hash_map.cj` 或 `evidence/p2/p2-01-collection/`。
> C1–C5 已于 2026-12-24（Daily `1.3.0-alpha.15 (cjnative)`）完成两轮独立代码审查（16/16 关闭、9/9 `PASS`）、跨容器 `WeakRef<*ModToken>` 统一破环修订（Rev 4，含 `§0`）、独立验收审计及独立 NUMA 服务器 `pyperf` 观测采样：当时 **102/103 原子义务 `pass`、`1/103` `partial`**（`COLL-C5-PERF` 记录 `-O2` 较标准基线慢 `1.85×–12.26×`，未设前置成本阈值；后已于 2026-12-26 经 [D-063](../../DECISIONS.md#d-063collection-专项受控-frozen-与具体类型增量追平标准库) Round 3 严格同版本补测与 [perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md) 收口门槛转为 **103/103 `pass`、`0 partial`**）。`D-060` 已签收的 `LinkedHashMap` 按历史快照 `cd01e83` 未改（保留强 `activeToken` 环，实测 `owner=false elem=false`）；`MultiSet`/`BiMap` 未轮询失效迭代器仍保留旧 `HashMapIterator`（符合 `§0`/`§7.1`/`§8.1`）。

## 0. 共同契约与复用机制

适用于所有 `oros.collection` 新增容器（`oros.algorithm` 见 §9）：

- **包边界与依赖**：`oros.collection` 位于 `core` 模块，仅依赖标准库，零 Oros 生产依赖、零 native 代码、零后台任务、零 `oros.testing` 依赖、零 `zeroValue` 或私有 ABI；`oros.algorithm` 仅依赖 `oros.iter` 与标准库，**不依赖 `oros.collection`**。
- **容量与分配**：构造时显式传入非负 `maxSize` / `maxBits` / `maxDistinct` / `maxEntries`（允许 `0`，负数抛 `IllegalArgumentException`），不按上限预分配。达到逻辑上限仍允许原地更新或无变化操作；新增超限抛 `IllegalStateException`，绝不隐式淘汰。复用 `src/core/src/collection/linked_hash_map.cj` 的包内 `internal func nextOrderCapacity(current: Int64, maxSize: Int64): Int64`（初始 `min(4, maxSize)`，增量 `max(1, current >> 1)` 先截断到 `maxSize - current` 防溢出），不修改 `linked_hash_map.cj`（保护 `D-060` `selected.sha256`）。
- **所有权与表面边界**：容器拥有存储，不克隆、不关闭元素；快照返回独立数组，元素按原值/引用语义共享。删除、替换与清空须立即将废槽置 `None` 释放强引用。非线程安全，由调用方外部同步。**不实现** `std.collection.List`/`Set`/`Map`（避免活动视图或冲突默认方法），**不定义**容器内容 `==`、`!=`、`hashCode`。
- **重入守卫**：持有用户回调（键 `hashCode`/`==`、比较器、谓词、`Iterable` 取源）的容器维护单一 `accessState: Int64`（`0` 空闲，`> 0` 只读回调嵌套深度，`-1` 修改回调窗口），所有状态变更包裹在 `try/finally` 内（保证 `Exception` 与 `Error` 均恢复）。**重入检查最先执行**（先于参数校验、空表早退、越界检查与容量上限检查），除非某方法显式说明例外。常数只读属性（`size`/`maxSize`/`maxBits`/`maxDistinct`/`maxEntries`/`capacity`/`isEmpty`/`isFull`/`cardinality`/`distinctSize`/`totalCount`/`keyCount`）不受重入拦截，始终返回已提交稳定值。
- **迭代失效**：全部 8 个 C1–C4 `Iterable` 容器采用惰性共享 `ModToken(var owner: ?Self)`，但容器侧以 `private var activeToken: ?WeakRef<*ModToken> = None`（`CleanupPolicy.EAGER`）弱引用该令牌（活迭代器持强引用），消除 `cjnative` 下未失效已尽/已弃迭代器留下的 `owner <-> ModToken` 强环（`1.3.0-alpha.15` release 实测强环 8/8 `owner=false elem=false`，弱环 5 试次单试次呈 `1/5–4/5` 非全确定回收而未改强环 `D-060 LinkedHashMap` 为 `0/5`）。仅在成功提交变更时经 `activeToken?.value` 置 `token.owner = None` 并清 `activeToken = None` 立即断开失效迭代器对整个容器的强引用。`D-060` `LinkedHashMap` 为保护历史 `cd01e83` 快照未同步修改。`next()` 严格按序执行（复用 `linked_hash_map.cj:51-59` 的嵌套 `match`，不使用无效的 `is None` 语法）：
  1. `if (done) { return None }`
  2. `let owner = match (token) { case Some(active) => match (active.owner) { case Some(c) => c; case None => token = None; clearInner(); throw ConcurrentModificationException(...) }; case None => clearInner(); throw ConcurrentModificationException(...) }`（再次调用仍抛该异常；包装 `HashMap` 迭代器的容器必须在 `clearInner()` 中同步置 `inner = None` 防止钉住旧桶数组）
  3. 有 `accessState` 时：`if (owner.accessState < 0) { throw IllegalStateException(...) }`
  4. 结束判定（按容器类型）：
     - 致密数组型（`Vector`、`LinkedHashSet`、`PriorityQueue`、`BoundedDeque`）：`if (cursor >= owner.count) { done = true; token = None; return None }`
     - 稀疏位集（`BitSet`）：`match (owner.nextSetBit(cursor)) { case Some(bit) => cursor = bit + 1; return Some(bit); case None => done = true; token = None; return None }`（`maxBits == Int64.Max` 时最大有效 `bit` 为 `Int64.Max - 1`，`bit + 1` 不溢出）
     - 嵌套桶型（`MultiMap`）：维护 `(keyIndex, valueIndex)`，经 `groups.keyAt`/`groups.valueAt` 推进（见 §6.2）
     - 包装 `HashMap` 迭代型（`MultiSet`、`BiMap`）：调用 `inner.next()`，返回 `None` 时同步置 `done = true; token = None; inner = None`
  5. 产出当前项并推进游标（不得在末项预置 `done`）。
- **异常、引用比较与错误**：不吞异常、不包装原 `Exception`/`Error`。仓颉无 `===`/`!==` 运算符，引用身份比较一律使用 `refEq(a, b)`。仓颉中 `Exception` 与 `Error` 分属独立继承树，回滚路径须同时捕获 `Exception` 与 `Error` 且不得掩盖主异常。
- **测试钩子隔离**：仅允许 `@When[test] internal prop ...ForTest` 验证内部容量/状态，严禁公开导出。非字面量右移位宽操作数须显式转换为 `UInt64`（如 `UInt64(i & 63)`）。

---

## 1. `P2-01-collection-c1`：`oros.collection.Vector<T>`

### 1.1 存储选型比较与冻结决策

| 方案 | 优点 | 缺点 | 裁决 |
| --- | --- | --- | --- |
| `Array<Option<T>>` | 严格满足 `0 <= size <= capacity <= maxSize`；区分 `None` 与 `Some(None)`；引用类享空指针压缩（10,000 槽 `81,968 B`）；零依赖标准 `ArrayList` 私有扩容 | 值类型 `2×`（`163,864 B`）、嵌套 `Option<Int64>` `2.95×`（`241,728 B`） | **采用** |
| 包装 `ArrayList<T>` | 值类型 `1×` 槽位 | `1.5×` 扩容会越过自定义 `maxSize`（C0 实测 `cap=4` 时 `reserve(1)` 与 `add` 均扩到 `6`）；`ArrayList.removeIf` 抛错损毁 | 不采用 |

### 1.2 公开签名

```cangjie
public class Vector<T> <: Iterable<T> {
    public init(maxSize: Int64)
    public prop size: Int64
    public prop maxSize: Int64
    public prop capacity: Int64
    public prop isEmpty: Bool
    public operator func [](index: Int64): T
    public operator func [](index: Int64, value!: T): Unit
    public func reserve(additional: Int64): Unit
    public func add(value: T): Unit
    public func insertAll(at: Int64, source: Iterable<T>): Int64
    public func remove(at: Int64): T
    public func removeIf(predicate: (T) -> Bool): Int64
    public func clear(): Unit
    public func toArray(): Array<T>
    public func iterator(): Iterator<T>
}
```

### 1.3 关键边界与提交次序

- **状态字段**：`limit: Int64`、`var items = Array<Option<T>>()`、`var count: Int64 = 0`、`var accessState: Int64 = 0`、`var activeToken: ?WeakRef<VectorModToken<T>> = None`（`CleanupPolicy.EAGER`）。
- **`reserve(additional)`**：`accessState != 0` → `IllegalStateException`；`additional < 0` → `IllegalArgumentException`；`additional > limit - count` → `IllegalStateException`；`capacity - count >= additional` → 直接返回（不分配、不失效）；否则计算 `needed = count + additional`，`grown = nextOrderCapacity(capacity, limit)`，`target = if (needed > grown) { needed } else { grown }`，分配复制后再发布 `items`。不改变 `count`，不失效迭代器。
- **`add(value)`**：`accessState != 0` → `IllegalStateException`；`count == limit` → `IllegalStateException`；若 `count == items.size`，先按 `nextOrderCapacity(items.size, limit)` 分配新数组并复制 `[0..count)` 后再发布 `items`（OOM 保持原状）；写 `items[count] = Some(value)`、`count++`、失效旧迭代器。
- **`[]` 读写、`toArray()`、`iterator()`**：写查 `accessState != 0`；读、`toArray()`、`iterator()` 查 `accessState < 0`（因 `Vector` 从不置 `accessState = -1`，该检查仅为与 §0 契约统一）；越界 `[0, count)` 抛 `IndexOutOfBoundsException`。写操作即使值相等也使旧迭代器失效。
- **`insertAll(at, source)`**：`accessState != 0` → `IllegalStateException`；`at < 0 || at > count` → `IndexOutOfBoundsException`（先于取源）。取源阶段执行 `accessState++`（`try/finally`；允许只读访问 `this`，故 `vector.insertAll(at, vector)` 自插入天然读到变更前浅快照；拒绝一切写/预留）：`let headroom = limit - count`，按 `source.iterator()` 仅取一次迭代器；**`staged: ?ArrayList<T> = None` 懒分配**（收到首个元素前零分配，避免 `limit == Int64.Max` 时空源也预分配 OOM），最多暂存 `headroom` 项；若已存 `headroom` 项后再取出一项则抛 `IllegalStateException`（不计算 `headroom + 1`）。无元素时直接返回 `0`（满表与零上限均成功，不分配、不失效）。取源结束并恢复 `accessState` 后进入零回调提交：`needed = count + staged.size`；若 `needed > items.size`，按 `grown = nextOrderCapacity(items.size, limit)` 与 `target = if (needed > grown) { needed } else { grown }` 分配 `next` 并三段拼接（`[0..at)`、`staged`、`[at..count)`）再发布 `items`（OOM 保持原状）；否则原地倒序后移后缀再写入 `staged`。`count = needed`，失效旧迭代器，返回 `staged.size`。
- **`removeIf(predicate)`**：`accessState != 0` → `IllegalStateException`；`count == 0` → 返回 `0`（不分配、不失效）。在 `accessState++` 保护下按 `0..count` 升序对每项调用 `predicate` 一次；首次返回 `true` 时才懒分配 `Array<UInt64>(((count - 1) >> 6) + 1, repeat: 0u64)`，用 `1u64 << UInt64(i & 63)` 标记待删位。谓词抛错则原样传播并恢复 `accessState`，原内容、容量与旧迭代器完全不变；若谓词自行捕获内层拒绝异常并正常返回布尔值，外层按返回值继续。无命中直接返回 `0` 不写不失效。有命中时零回调升序压实、尾槽置 `None`、更新 `count`、失效旧迭代器并返回删除数。
- **`remove(at)`**：`accessState != 0`；越界 `[0, count)`；取元素、左移后缀、尾槽置 `None`、`count--`、失效。
- **`clear()`**：`accessState != 0`；空表直接返回；非空置 `[0..count)` 为 `None`、保留 `capacity`、`count = 0`、失效。
- **成本**：下标/追加（摊销）/属性 O(1)；`remove(at)`/`clear`/`toArray` O(n)；`insertAll` O(n+m)（暂存 O(m)）；`removeIf` O(n)（标记最多 `⌈n/64⌉` 个 `UInt64`）。

### 1.4 原子义务（`COLL-VEC-*`，`T002–T003`）

`COLL-VEC-CAPACITY`、`COLL-VEC-INDEX`、`COLL-VEC-RESERVE`、`COLL-VEC-INSERTALL`、`COLL-VEC-REMOVE`、`COLL-VEC-REMOVEIF`、`COLL-VEC-CLEAR`、`COLL-VEC-ITER`、`COLL-VEC-REENTRY`、`COLL-VEC-OOM`、`COLL-VEC-RELEASE`、`COLL-VEC-PACK`。

---

## 2. `P2-01-collection-c2-set`：`oros.collection.LinkedHashSet<T>`

### 2.1 存储选型比较与冻结决策

| 方案 | 优点 | 缺点 | 裁决 |
| --- | --- | --- | --- |
| 独立 `src/core/src/collection/linked_hash_set.cj`（复用 `internal nextOrderCapacity`） | 不改动 `linked_hash_map.cj`（保持 `D-060` `selected.sha256` 完好）；`addIfAbsent` 单次查找；避免 `contains`+`put` 双回调在异常/不稳定键下误失效；无 `Unit` 载荷 | 与 `LinkedHashMap` 有结构相似的约 180 行维护成本 | **采用** |
| 包装 `LinkedHashMap<T, Unit>` | 代码最少 | 不改 `linked_hash_map.cj` 时重复 `add` 必须先 `contains` 再 `put`（两次散列/比较，不稳定键可出现 `contains=false` 后 `put=Some(())` 导致误失效）；若改 `linked_hash_map.cj` 则破坏 `D-060` 签收摘要 | 不采用 |

> 成本说明：C0 实测 `CompactSet` 2,000 项 `886,976 B`，比 `HashSet + ArrayList`（`685,680 B`）多 `29.4%`；这是在 `D-061` 强制立项下显式接受的开销，将在 C5 与双容器对照复测。

### 2.2 公开签名

```cangjie
public class LinkedHashSet<T> <: Iterable<T> where T <: Hashable & Equatable<T> {
    public init(maxSize: Int64)
    public prop size: Int64
    public prop maxSize: Int64
    public prop isEmpty: Bool
    public func contains(value: T): Bool
    public func add(value: T): Bool
    public func remove(value: T): Bool
    public func clear(): Unit
    public func elementAt(index: Int64): T
    public func toArray(): Array<T>
    public func iterator(): Iterator<T>
}
```

### 2.3 关键边界与提交次序

- **键要求**：`hashCode()` 与 `==` 须稳定、符合等价关系、相等键散列相同、不抛错、不重入。保留首次插入的元素对象身份，重复添加不移位、不替换对象、不失效旧迭代器。
- **`add(value)`**：`accessState != 0` → `IllegalStateException`；`limit == 0` → `IllegalStateException`（零回调、零分配）。进入 `accessState = -1`（`try/finally`）：
  1. **空表路径（`count == 0`）**：按需分配 `preparedOrder`（`order.size == 0` 时按 `nextOrderCapacity(0, limit)`），构造 `entry` 并仅调用一次 `index.addIfAbsent(value, entry)`；若意外返回 `Some(_)` 抛 `IllegalStateException` 且不改动 `order`/`count`/迭代器；否则发布 `order = preparedOrder`、`order[0] = Some(entry)`、`count = 1`、失效并返回 `true`（新构造与已清空空表均单次查找，对齐 `D-060`）。
  2. **空槽快路径（`count > 0 && count < order.size`）**：直接构造 `entry` 调用 `index.addIfAbsent(value, entry)`（单次查找）；返回 `Some(_)` 则丢弃 `entry` 返回 `false`（不失效）；返回 `None` 则写 `order[count] = Some(entry)`、`count++`、失效并返回 `true`。
  3. **边界路径（`count > 0 && count == order.size`，满表或即将扩容）**：先调用 `index.contains(value)`，若 `true` 直接返回 `false`（零分配、零 OOM、不失效）；若 `false`，当 `count == limit` 抛 `IllegalStateException`，否则备妥 `preparedOrder`（`nextOrderCapacity`）和 `entry` 后调用 `index.addIfAbsent(value, entry)`；若意外返回 `Some(_)` 抛 `IllegalStateException` 且不改动 `order`/`count`/迭代器；否则发布 `order = preparedOrder`、写槽、`count++`、失效并返回 `true`。
- **`contains`、`remove`、`clear`、`elementAt`、`toArray`、`iterator`**：完全沿用 `D-060` 语义——重入校验在先，空表早退零回调；`remove` 单次 `index.remove` 后左移后缀更新 `entry.index`（后缀零散列/零比较）并置尾槽 `None`；非空 `clear` 先在局部变量构造 `HashMap<T, LinkedSetEntry<T>>(0)` 成功后再替换 `index` 并清零 `order` 保留容量；`elementAt` 先查重入再校验 `[0, count)`。

### 2.4 原子义务（`COLL-LHS-*`，`T008`）

`COLL-LHS-CAPACITY`、`COLL-LHS-ORDER`、`COLL-LHS-DEDUP`、`COLL-LHS-LOOKUP`、`COLL-LHS-REMOVE`、`COLL-LHS-CLEAR`、`COLL-LHS-ITER`、`COLL-LHS-SNAPSHOT`、`COLL-LHS-REENTRY`、`COLL-LHS-OOM`、`COLL-LHS-RELEASE`、`COLL-LHS-PACK`。

---

## 3. `P2-01-collection-c3-bitset`：`oros.collection.BitSet`

### 3.1 表示与公开签名

- **表示**：`let limit: Int64`（`maxBits >= 0`）、`var words = Array<UInt64>()`（按需懒分配，最大字数 `maxWords = if (limit == 0) { 0 } else { ((limit - 1) >> 6) + 1 }`；最高有效字超出 `limit` 的尾比特恒为 `0`，若直接构造尾掩码须特判 `(limit & 63) == 0`）、`var setCount: Int64 = 0`（精确置位数，维护 `0 <= setCount <= maxBits`）、`var activeToken: ?WeakRef<BitSetModToken> = None`（`CleanupPolicy.EAGER`）。无用户回调，不需要 `accessState`。

```cangjie
public class BitSet <: Iterable<Int64> {
    public init(maxBits: Int64)
    public prop maxBits: Int64
    public prop cardinality: Int64
    public prop isEmpty: Bool
    public func test(bit: Int64): Bool
    public func set(bit: Int64): Bool
    public func clear(bit: Int64): Bool
    public func clear(): Unit
    public func nextSetBit(fromIndex: Int64): Option<Int64>
    public func unionWith(other: BitSet): Bool
    public func intersectWith(other: BitSet): Bool
    public func subtractWith(other: BitSet): Bool
    public func xorWith(other: BitSet): Bool
    public func toArray(): Array<Int64>
    public func iterator(): Iterator<Int64>
}
```

### 3.2 关键边界与提交次序

- **位边界与无溢出索引**：`test`/`set`/`clear(bit)` 要求 `0 <= bit < maxBits`，否则抛 `IndexOutOfBoundsException`（无副作用）。一律用 `let wordIdx = bit >> 6` 并比较 `wordIdx >= words.size`（禁止 `words.size << 6` 以防溢出），位掩码为 `1u64 << UInt64(bit & 63)`。
- **`set(bit)` 扩容与 OOM 原子性**：若 `wordIdx >= words.size`，计算 `needed = wordIdx + 1`、`grown = nextOrderCapacity(words.size, maxWords)`、`target = if (needed > grown) { needed } else { grown }`，先分配 `preparedWords = Array<UInt64>(target, repeat: 0u64)` 并复制现有字，写入目标位并递增 `setCount` 后整体发布 `words` 与失效旧迭代器（OOM 保持原状）；已在范围内时按位翻转判定，仅 `0 -> 1` 递增 `setCount`、失效并返回 `true`。
- **`clear(bit)` 与 `clear()`**：`clear(bit)` 仅 `1 -> 0` 递减 `setCount`、失效并返回 `true`。无参 `clear()` 空集（`setCount == 0`）直接返回不失效；非空将 `words[0..words.size]` 置 `0u64`、保留 `words.size`、`setCount = 0` 并失效旧迭代器。
- **`nextSetBit(fromIndex)`**：`fromIndex < 0 || fromIndex > maxBits` 抛 `IndexOutOfBoundsException`；`fromIndex == maxBits` 返回 `None`；移位使用 `UInt64(fromIndex & 63)`。只扫描 `words.size` 范围，不按 `maxBits` 空扫。
- **集合运算（`unionWith`/`intersectWith`/`subtractWith`/`xorWith`）**：
  - 要求 `other.maxBits == this.maxBits`，否则抛 `IllegalArgumentException`（零修改）。
  - **自别名（`refEq(other, this)`）**：`unionWith`/`intersectWith` 直接返回 `false`（不失效）；`subtractWith`/`xorWith` 等价于非空检查的 `clear()`（返回 `oldCount > 0`，非空才失效）。
  - **空集短路与去尾零字**：若 `other.isEmpty`，`unionWith`/`xorWith`/`subtractWith` 直接返回 `false`（零分配、不失效）；`intersectWith` 等价于 `clear()` 并返回 `oldCount > 0`。对非空 `other`，先扫描得到有效字长 `effectiveOtherLen`（忽略尾部 `0u64` 字），仅在 `effectiveOtherLen > words.size` 时为 `unionWith`/`xorWith` 分配 `preparedWords` 并复制计算（OOM 不损毁原集合）。
  - **变化判定**：所有四项运算均按逐字 `updated != oldWord` 置 `changed = true`（严禁以 `newCount != setCount` 代替，否则 `{0, 1} xor {1, 2} = {0, 2}` 会漏判变化与失效）。仅 `changed == true` 时失效旧迭代器。
  - **尾字掩码不变量**：因 `other` 满足同样掩码且单字 `set` 仅写合法位，四项运算后高位尾比特恒为 `0`。

### 3.3 原子义务（`COLL-BIT-*`，`T009`）

`COLL-BIT-CAPACITY`、`COLL-BIT-BOUNDS`、`COLL-BIT-MUTATE`、`COLL-BIT-MASK`、`COLL-BIT-SETOPS`、`COLL-BIT-ALIAS`、`COLL-BIT-ITER`、`COLL-BIT-OOM`、`COLL-BIT-PACK`。

---

## 4. `P2-01-collection-c3-priority-queue`：`oros.collection.PriorityQueue<T>`

### 4.1 表示与公开签名

- **顺序语义**：最小堆——`compare(a, b) < 0` 表示 `a` 优先级高于 `b`（先出队）。**不承诺等优先级元素的先后顺序（非稳定堆）**。`compare` 须为严格弱序、在队期间一致、不抛错、不重入。
- **表示**：`let limit: Int64`、`let comparator: (T, T) -> Int64`、`var heap = Array<Option<T>>()`（复用 `nextOrderCapacity`）、`var count: Int64 = 0`、`var accessState: Int64 = 0`、`var activeToken: ?WeakRef<PqModToken<T>> = None`（`CleanupPolicy.EAGER`）。

```cangjie
public class PriorityQueue<T> <: Iterable<T> {
    public init(maxSize: Int64, compare: (T, T) -> Int64)
    public prop size: Int64
    public prop maxSize: Int64
    public prop isEmpty: Bool
    public func peek(): Option<T>
    public func push(value: T): Unit
    public func pop(): Option<T>
    public func clear(): Unit
    public func toArray(): Array<T>
    public func iterator(): Iterator<T>
}
```

### 4.2 异常原子堆操作（零额外堆分配）

- **重入窗口**：`peek()`、`toArray()`、`iterator()` 检查 `accessState < 0`；`push`/`pop`/`clear` 检查 `accessState != 0`。`push`/`pop` 调用 `comparator` 期间持有 `accessState = -1`（`try/finally`），拒绝一切读写、`clear`/`toArray`/`iterator`/有效 `it.next()`。
- **`push(value)`**：`accessState != 0` → `IllegalStateException`；`count == limit` → `IllegalStateException`；**先**按需分配 `preparedHeap`（OOM 时原堆完全不变）。在 `accessState = -1` 保护下执行**纯读上浮定位**：`var hole = count; while (hole > 0) { let parent = (hole - 1) >> 1; if (comparator(value, itemAt(parent)) < 0) { hole = parent } else { break } }`（零写入 `heap`）。定位成功后零回调提交：发布 `heap = preparedHeap`、沿 `count -> hole` 将祖先下移一格、写入 `value`、`count++`、失效旧迭代器。若 `comparator` 抛出 `Exception`/`Error`，原堆内容、容量与旧迭代器完全不变。
- **`pop()`**：`accessState != 0` → `IllegalStateException`；`count == 0` → `None`。`count == 1` 直接取槽置 `None`、`count = 0`、失效。`count > 1` 时令 `newCount = count - 1`、`last = itemAt(newCount)`，在 `accessState = -1` 保护下执行**纯读下沉定位**：
  - 循环条件必须为 `while (i < (newCount >> 1))`（严格保证 `left = (i << 1) + 1 <= newCount - 1` 且 `right = left + 1 <= newCount`，零 `Int64` 溢出；`count == 2` 时 `newCount >> 1 == 0`，直接跳过循环与比较器）。
  - 路径位掩码采用 **LSB-first** 编码（最大堆深 ≤ 62，单 `UInt64` 足够，零堆分配）：选定右子时 `path |= 1u64 << UInt64(depth)`，`depth++`；提交时从 `step = 0..depth` 按 `((path >> UInt64(step)) & 1u64) != 0u64` 解码左右子节点并上移一格，最终写入 `last`、将 `heap[newCount]` 置 `None`、`count = newCount`、失效并返回 `Some(top)`。若 `comparator` 抛出，原堆完全不变。
- **`clear()`**：`accessState != 0` → `IllegalStateException`；`count == 0` → 直接返回（不失效）；非空将 `heap[0..count]` 置 `None` 释放强引用、保留 `heap.size`、`count = 0`、失效。
- **`toArray()` / `iterator()`**：返回或遍历内部堆序（**明确非排序序**），O(n)，不调用 `comparator`；按优先级排空请循环 `pop()`。

### 4.3 原子义务（`COLL-PQ-*`，`T010`）

`COLL-PQ-CAPACITY`、`COLL-PQ-ORDER`、`COLL-PQ-OPTION`、`COLL-PQ-ATOMIC-PUSH-POP`、`COLL-PQ-REENTRY`、`COLL-PQ-CLEAR`、`COLL-PQ-ITER`、`COLL-PQ-OOM`、`COLL-PQ-RELEASE`、`COLL-PQ-PACK`。

---

## 5. `P2-01-collection-c3-bounded-deque`：`oros.collection.BoundedDeque<T>`

### 5.1 表示与公开签名

- **表示**：`let limit: Int64`、`var ring = Array<Option<T>>()`（复用 `nextOrderCapacity`）、`var head: Int64 = 0`、`var count: Int64 = 0`、`var activeToken: ?WeakRef<DequeModToken<T>> = None`（`CleanupPolicy.EAGER`）。无用户回调，不需要 `accessState`。
- **无溢出索引**：`slotAt(offset)` 满足 `0 <= offset <= count <= ring.size`（非空扩容判定前用 `offset < ring.size`），`let right = ring.size - head; if (offset < right) { head + offset } else { offset - right }`（不用 `head + offset` 或 `%`）。

```cangjie
public class BoundedDeque<T> <: Iterable<T> {
    public init(maxSize: Int64)
    public prop size: Int64
    public prop maxSize: Int64
    public prop capacity: Int64
    public prop isEmpty: Bool
    public prop isFull: Bool
    public func pushFront(value: T): Unit
    public func pushBack(value: T): Unit
    public func popFront(): Option<T>
    public func popBack(): Option<T>
    public func peekFront(): Option<T>
    public func peekBack(): Option<T>
    public func clear(): Unit
    public func toArray(): Array<T>
    public func iterator(): Iterator<T>
}
```

### 5.2 关键边界与提交次序

- **入队与扩容原子性**：`count == limit` 时 `pushFront`/`pushBack` 抛 `IllegalStateException`（严禁超过 `maxSize`）。
  - 需扩容（`count == ring.size`）：先分配 `next = Array<Option<T>>(nextOrderCapacity(ring.size, limit), repeat: None)`：`pushBack` 复制现有元素到 `next[0..count)` 并写 `next[count] = Some(value)`；`pushFront` 复制到 `next[1..count+1)` 并写 `next[0] = Some(value)`；随后发布 `ring = next; head = 0; count++` 并失效。OOM 保持原状。
  - 非扩容（`count < ring.size`）：`pushFront` 更新 `head = if (head == 0) { ring.size - 1 } else { head - 1 }` 并写 `ring[head] = Some(value)`；`pushBack` 写 `ring[slotAt(count)] = Some(value)`；二者均递增 `count` 并失效。
- **查看、出队与清空**：`peekFront`/`peekBack` 空表返回 `None`，非空 O(1) 返回队首/队尾元素，无回调且不失效旧迭代器。`popFront`/`popBack` 空表返回 `None`；非空立即将原槽置 `None`，若 `count` 归 `0` 则重置 `head = 0`，失效旧迭代器。`clear()` 空表无操作；非空将所有有效槽置 `None`、重置 `head = 0; count = 0`、保留 `ring` 容量、失效。
- **顺序**：`toArray()` 与 `iterator()` 按队首到队尾顺序产出。

### 5.3 原子义务（`COLL-DEQ-*`，`T011`）

`COLL-DEQ-CAPACITY`、`COLL-DEQ-WRAP`、`COLL-DEQ-OPTION`、`COLL-DEQ-CLEAR`、`COLL-DEQ-ITER`、`COLL-DEQ-SNAPSHOT`、`COLL-DEQ-OOM`、`COLL-DEQ-RELEASE`、`COLL-DEQ-PACK`。

---

## 6. `P2-01-collection-c4-multimap`：`oros.collection.MultiMap<K, V>`

### 6.1 表示与公开签名

- **表示与不变量**：`private let limit: Int64`、`private let groups = LinkedHashMap<K, ArrayList<V>>(maxEntries)`、`private var totalEntries: Int64 = 0`、`private var accessState: Int64 = 0`、`private var activeToken: ?WeakRef<MmModToken<K, V>> = None`（`CleanupPolicy.EAGER`）。键按首次插入顺序排列，同键允许重复值并按插入序追加；不要求 `V <: Equatable<V>`；`0 <= keyCount <= size <= maxEntries`（`size` 为总条目数，`keyCount` 为 `groups.size`）。键 `hashCode`/`==` 须稳定、等价、不抛错、不重入；键删空立即移除键组，重插排尾。不用于 HTTP 头。

```cangjie
public class MultiMap<K, V> <: Iterable<(K, V)> where K <: Hashable & Equatable<K> {
    public init(maxEntries: Int64)
    public prop size: Int64
    public prop keyCount: Int64
    public prop maxEntries: Int64
    public prop isEmpty: Bool
    public func containsKey(key: K): Bool
    public func valueCount(key: K): Int64
    public func get(key: K): Array<V>
    public func add(key: K, value: V): Unit
    public func removeFirst(key: K): Option<V>
    public func removeAll(key: K): Array<V>
    public func clear(): Unit
    public func keys(): Array<K>
    public func toArray(): Array<(K, V)>
    public func iterator(): Iterator<(K, V)>
}
```

### 6.2 关键边界与原子性

- **重入守卫与空表早退**：所有只读方法（`containsKey`/`valueCount`/`get`/`keys`/`toArray`/`iterator`）先检查 `accessState < 0`（抛 `IllegalStateException`），非空查找包裹 `accessState++`/`try/finally accessState--`；所有写方法（`add`/`removeFirst`/`removeAll`/`clear`）**先**检查 `accessState != 0`（抛 `IllegalStateException`），再做空表早退或上限判断。
- **`add(key, value)`**：`accessState != 0` → `IllegalStateException`；`totalEntries == limit` → `IllegalStateException`（零回调）。在 `accessState = -1` 保护下：若键已存在，直接 `bucket.add(value)`（OOM 时 `totalEntries` 未改且未失效）；若键不存在，先构造 `bucket = ArrayList<V>(1); bucket.add(value)`，再调 `groups.put(key, bucket)`（依赖 `D-060` 延迟发布，OOM 保持原映射不变）；成功后 `totalEntries++`、失效。
- **`removeFirst(key)`**：`accessState != 0` → `IllegalStateException`；`totalEntries == 0` → `None`（零回调、不失效）。在 `accessState = -1` 保护下：键缺失返回 `None`（不失效）。若 `bucket.size == 1`，**先**调用 `groups.remove(key)`：返回 `Some(_)` 后再 `let first = bucket.remove(at: 0); totalEntries--; invalidateIterators(); return Some(first)`（若意外返回 `None` 抛 `IllegalStateException`，桶与 `totalEntries` 未改，杜绝留下空桶 `("k", [])`）；若 `bucket.size > 1`，直接弹出 `bucket.remove(at: 0)`、`totalEntries--`、失效并返回 `Some(first)`。
- **`removeAll(key)`**：`accessState != 0` → `IllegalStateException`；`totalEntries == 0` → `[]`（零回调、不失效）。在 `accessState = -1`（`try/finally`）保护下：命中移除键组、按 `bucket.size` 递减 `totalEntries`、失效并返回独立 `Array<V>`；缺失返回空数组且不失效。
- **`get(key)`**：缺失返回空数组；存在返回 `bucket.toArray()` 独立快照，绝不暴露内部 `ArrayList`。
- **`clear()`**：`accessState != 0` → `IllegalStateException`；`totalEntries == 0` 直接返回（不失效）；非空调用 `groups.clear()`（先构造 `HashMap(0)`），成功后置 `totalEntries = 0` 并失效（OOM 保持原状）。
- **`iterator()`**：`MultiMapIterator` 维护 `(keyIndex: Int64, valueIndex: Int64)`，经 `groups.keyAt(keyIndex)` 与 `groups.valueAt(keyIndex)` 在 O(1) 步内按 `(键插入序, 键内值插入序)` 产出 `(K, V)`（不嵌套 `LinkedHashMapIterator`）；`keyIndex >= groups.size` 时置 `done = true; token = None; return None`；失效同样立即置 `token = None`。
- **封闭 `ArrayList` 假设说明**：已有桶 `ArrayList.add` 的 OOM 原子性与多值 `removeFirst`（`m >= 2`）的 `WeakRef` 释放尚未在 C0 单测，已列入 `§10` `COLL-C5-OOM` / `COLL-C5-RELEASE` 强制验证。

### 6.3 原子义务（`COLL-MM-*`，`T012`）

`COLL-MM-CAPACITY`、`COLL-MM-ORDER`、`COLL-MM-OPTION`、`COLL-MM-LOOKUP`、`COLL-MM-REMOVE`、`COLL-MM-CLEAR`、`COLL-MM-ITER`、`COLL-MM-SNAPSHOT`、`COLL-MM-REENTRY`、`COLL-MM-OOM`、`COLL-MM-RELEASE`、`COLL-MM-PACK`。

---

## 7. `P2-01-collection-c4-multiset`：`oros.collection.MultiSet<T>`

### 7.1 表示与公开签名

- **表示**：`private class CountEntry { var count: Int64 }`（消除更新分支二次散列/OOM 与不稳定键分裂风险）；`let limit: Int64`（`maxDistinct >= 0`）、`var counts = HashMap<T, CountEntry>(0)`、`var total: Int64 = 0`、`var accessState: Int64 = 0`、`var activeToken: ?WeakRef<MsModToken<T>> = None`（`CleanupPolicy.EAGER`）。不同元素数受 `maxDistinct` 约束，总计数受 `Int64.Max` 约束（溢出抛 `OverflowException`，禁止回绕）。遍历顺序未指定（标准 `HashMap` 序）。
- **迭代器释放**：`MultiSetIterator` 持有 `private var inner: ?Iterator<(T, CountEntry)>`，在 `done = true` 与 `ConcurrentModificationException` 两条路径均同步置 `inner = None; token = None`，绝不钉住旧 `HashMap` 桶数组。

```cangjie
public class MultiSet<T> <: Iterable<(T, Int64)> where T <: Hashable & Equatable<T> {
    public init(maxDistinct: Int64)
    public prop distinctSize: Int64
    public prop totalCount: Int64
    public prop maxDistinct: Int64
    public prop isEmpty: Bool
    public func contains(item: T): Bool
    public func count(item: T): Int64
    public func add(item: T, delta!: Int64 = 1): Int64
    public func remove(item: T, delta!: Int64 = 1): Int64
    public func removeAll(item: T): Int64
    public func clear(): Unit
    public func toArray(): Array<(T, Int64)>
    public func iterator(): Iterator<(T, Int64)>
}
```

### 7.2 关键边界与返回语义

- **重入守卫与空表早退**：只读方法（`contains`/`count`/`toArray`/`iterator`）先检查 `accessState < 0`，非空查找包裹 `accessState++`/`try/finally accessState--`；全部写方法（`add`/`remove`/`removeAll`/`clear`）**先**检查 `accessState != 0`（抛 `IllegalStateException`），再做参数、溢出、空表与上限校验。
- **`add(item, delta!: 1)`**（返回新计数 `Int64`）：`accessState != 0` → `IllegalStateException`；`delta < 0` → `IllegalArgumentException`。若 `delta == 0`：`counts.size == 0` 直接返回 `0`（零回调、不失效），否则在 `accessState = -1` 保护下查询 `counts.get(item)` 返回现有计数（缺失返回 `0`，满表不报错、不分配、不失效）。`delta > 0`：先查 `delta > Int64.Max - total` → `OverflowException`（优先于 `maxDistinct` 与键回调）；在 `accessState = -1` 保护下查 `counts.get(item)`：命中则直接原地更新 `entry.count += delta`、`total += delta`、失效并返回 `entry.count`（零二次查找/分配）；缺失且 `counts.size == limit` 抛 `IllegalStateException`，否则构造 `CountEntry(delta)` 调 `counts.addIfAbsent(item, entry)`（意外 `Some(_)` 抛 `IllegalStateException`）、`total += delta`、失效并返回 `delta`。
- **`remove(item, delta!: 1)`**（返回**实际移除数量** `Int64`）：`accessState != 0` → `IllegalStateException`；`delta < 0` → `IllegalArgumentException`；`delta == 0` 或 `counts.size == 0` 直接返回 `0`（零回调、不失效）。在 `accessState = -1` 保护下：缺失返回 `0`（不失效）；命中且 `entry.count <= delta` 时调用 `counts.remove(item)`（验证返回 `Some(_)`，意外 `None` 抛 `IllegalStateException`）、`let removed = entry.count; total -= removed`、失效并返回 `removed`；否则原地更新 `entry.count -= delta`、`total -= delta`、失效并返回 `delta`。
- **`removeAll(item)`**：`accessState != 0` → `IllegalStateException`；`counts.size == 0` 返回 `0`；命中调用 `counts.remove(item)`、`total -= entry.count`、失效并返回 `entry.count`；缺失返回 `0`（不失效）。
- **`clear()`**：`accessState != 0` → `IllegalStateException`；`counts.size == 0` 直接返回（不失效）；非空先构造 `HashMap<T, CountEntry>(0)` 成功后再替换 `counts`、`total = 0`、失效。

### 7.3 原子义务（`COLL-MS-*`，`T012`）

`COLL-MS-CAPACITY`、`COLL-MS-OVERFLOW`、`COLL-MS-ADD-REMOVE`、`COLL-MS-ZERO-PRUNE`、`COLL-MS-LOOKUP`、`COLL-MS-CLEAR`、`COLL-MS-ITER`、`COLL-MS-SNAPSHOT`、`COLL-MS-REENTRY`、`COLL-MS-OOM`、`COLL-MS-RELEASE`、`COLL-MS-PACK`。

---

## 8. `P2-01-collection-c4-bimap`：`oros.collection.BiMap<K, V>`

### 8.1 表示与公开签名

- **键/值要求**：`K` 与 `V` 的 `hashCode()` 与 `==` 在表存续期间须稳定、符合等价关系、相等元素散列一致、不抛错且不重入本容器。`Option<U>` 键或值严格区分已存 `Some(None)` 与缺失 `None`。
- **语义**：严格双射——每个键唯一映射一个值，每个值唯一对应一个键；无隐式抢占其他键的绑定；`put(k, v)` 当 `(k, v)` 已匹配（`refEq` 同一条目）时无操作返回 `Some(oldV)`（不失效）；`k` 存在且 `v` 未绑定其他键时更换 `k` 的值并保留原键对象身份、失效返回 `Some(oldV)`；`v` 已被另一键持有时抛 `IllegalStateException`。迭代顺序未指定。
- **表示与迭代器释放**：`private class BiEntry<K, V> { let key: K; var value: V }`（仅在 `accessState = -1` 且 `reverse` 切换成功后原地更新 `value`，对齐 `LinkedMapEntry`）；`let limit: Int64`、`var forward = HashMap<K, BiEntry<K, V>>(0)`、`var reverse = HashMap<V, BiEntry<K, V>>(0)`、`var accessState: Int64 = 0`、`var activeToken: ?WeakRef<BmModToken<K, V>> = None`（`CleanupPolicy.EAGER`）。`BiMapIterator` 持有 `private var inner: ?Iterator<(K, BiEntry<K, V>)>`，在 `done = true` 与 `ConcurrentModificationException` 两条路径均同步置 `inner = None; token = None`。

```cangjie
public class BiMap<K, V> <: Iterable<(K, V)>
    where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    public init(maxSize: Int64)
    public prop size: Int64
    public prop maxSize: Int64
    public prop isEmpty: Bool
    public func containsKey(key: K): Bool
    public func containsValue(value: V): Bool
    public func get(key: K): Option<V>
    public func getKey(value: V): Option<K>
    public func put(key: K, value: V): Option<V>
    public func removeKey(key: K): Option<V>
    public func removeValue(value: V): Option<K>
    public func clear(): Unit
    public func toArray(): Array<(K, V)>
    public func iterator(): Iterator<(K, V)>
}
```

### 8.2 双索引原子提交、回滚与重入规则

- **重入守卫与空表早退**：只读方法（`containsKey`/`containsValue`/`get`/`getKey`/`toArray`/`iterator`）先检查 `accessState < 0`，非空查找包裹 `accessState++`/`try/finally accessState--`；全部写方法（`put`/`removeKey`/`removeValue`/`clear`）**先**检查 `accessState != 0`（抛 `IllegalStateException`），再做空表早退或上限判断。
- **`put(key, value)`**：`accessState != 0` → `IllegalStateException`；`limit == 0` → `IllegalStateException`（零回调）。在 `accessState = -1` 保护下：
  - 若 `forward.get(key)` 命中 `existing`：
    - 查 `reverse.get(value)`：若命中另一条目（`!refEq(other, existing)`）抛 `IllegalStateException`（零修改）；若命中 `existing` 自身直接返回 `Some(existing.value)`（无变化、不失效）。
    - 否则保存 `let oldV = existing.value`，先调 `reverse.addIfAbsent(value, existing)`（OOM 时双表与 `existing.value` 均未改；意外 `Some(_)` 抛 `IllegalStateException`；此处不调用 `forward.add`，杜绝在 `forward` 中插入孤立项）。再 `try { let oldRev = reverse.remove(oldV); if (oldRev.isNone()) { missingOld = true } } catch (e: Exception) { try { let _ = reverse.remove(value) } catch (_: Exception) {} catch (_: Error) {}; throw e } catch (e: Error) { try { let _ = reverse.remove(value) } catch (_: Exception) {} catch (_: Error) {}; throw e }`（回滚异常不得掩盖主异常 `e`）。退出 `try` 后若 `missingOld` 为真，执行一次 `try { let _ = reverse.remove(value) } catch (_: Exception) {} catch (_: Error) {}` 并抛 `IllegalStateException`（`forward` 与 `existing.value` 均未改）。仅在 `reverse.remove(oldV)` 返回 `Some(_)` 后执行零回调提交：`existing.value = value`、`invalidateIterators()` 并返回 `Some(oldV)`。
  - 若 `key` 缺失：
    - 若 `forward.size == limit` 抛 `IllegalStateException`；若 `reverse.contains(value)` 抛 `IllegalStateException`。
    - 构造 `entry = BiEntry(key, value)`；若 `forward.addIfAbsent(key, entry)` 意外返回 `Some(_)` 抛 `IllegalStateException`；在 `try` 内仅执行 `reverse.addIfAbsent(value, entry)` 并用布尔标志 `var unexpectedDup = false` 记录意外 `Some(_)`（不在 `try` 内抛该异常以免触发重复 `forward.remove`）；`catch (e: Exception)` / `catch (e: Error)` 中吞除回滚自身失败后原样重抛主异常 `e`。退出 `try` 后若 `unexpectedDup` 为真则执行一次 `forward.remove(key)` 并抛 `IllegalStateException`；否则 `invalidateIterators()` 并返回 `None`。
- **`removeKey(key)` / `removeValue(value)`**：`accessState != 0` → `IllegalStateException`；`forward.size == 0` → `None`（零回调、不失效）。在 `accessState = -1`（`try/finally`）保护下：先从主表移除；若返回 `Some(entry)`，**立即** `invalidateIterators()`，再从镜像表移除对应值/键并校验返回 `Some(_)`（意外 `None` 抛 `IllegalStateException`）。
- **`clear()`**：`accessState != 0` → `IllegalStateException`；`forward.size == 0` 直接返回（不失效）；非空先在局部变量同时构造 `freshForward = HashMap<K, BiEntry<K, V>>(0)` 和 `freshReverse = HashMap<V, BiEntry<K, V>>(0)`，二者均成功后才同时替换两个字段并失效（OOM 零半清）。
- **残余风险披露**：封闭标准 `HashMap.remove`（覆盖新键回滚 `forward.remove(key)`、替换路径的 `reverse.remove(oldV)` 与回滚 `reverse.remove(value)`、以及 `removeKey`/`removeValue` 的镜像移除）在极端 OOM 或不稳定键/值回调下是否永不分配/永不抛错未经源码审计；上述路径在主异常发生时不掩盖主异常，替换路径已消除 `forward.add` 孤立风险；若回滚 `reverse.remove(value)`／`forward.remove(key)` 本身失败，或 `removeKey`/`removeValue` 提交后镜像移除抛错或返回 `None`，对应映射可能残留孤立项并造成双射分裂。C5 8MB OOM 夹具须覆盖上述全部路径。

### 8.3 原子义务（`COLL-BM-*`，`T012`）

`COLL-BM-CAPACITY`、`COLL-BM-BIJECTION`、`COLL-BM-CONFLICT`、`COLL-BM-OPTION`、`COLL-BM-LOOKUP`、`COLL-BM-REMOVE`、`COLL-BM-CLEAR`、`COLL-BM-ITER`、`COLL-BM-SNAPSHOT`、`COLL-BM-REENTRY`、`COLL-BM-OOM`、`COLL-BM-RELEASE`、`COLL-BM-PACK`。

---

## 9. `P2-01-collection-c4-algorithm`：`oros.algorithm` 增量

仅依赖现有 `oros.iter.Cursor` 与标准 `ArrayList`/`HashMap`/`HashSet`（**零依赖 `oros.collection`**），不持有持久容器、不修改输入数组：

```cangjie
public func distinct<T>(items: Array<T>): Array<T> where T <: Hashable & Equatable<T>
public func distinct<T>(source: Cursor<T>): Array<T> where T <: Hashable & Equatable<T>
public func groupBy<T, K>(items: Array<T>, key: (T) -> K): Array<(K, Array<T>)> where K <: Hashable & Equatable<K>
public func countBy<T, K>(items: Array<T>, key: (T) -> K): Array<(K, Int64)> where K <: Hashable & Equatable<K>
public func union<T>(left: Array<T>, right: Array<T>): Array<T> where T <: Hashable & Equatable<T>
public func intersect<T>(left: Array<T>, right: Array<T>): Array<T> where T <: Hashable & Equatable<T>
public func difference<T>(left: Array<T>, right: Array<T>): Array<T> where T <: Hashable & Equatable<T>
```

- **保序与身份规则**：全部按首次出现顺序输出（`distinct`/`union` 先 `left` 后 `right`；`intersect`/`difference` 按 `left` 首次出现序去重；`groupBy`/`countBy` 按首次键序及组内输入序，每项仅调用 `key(item)` 一次并保留首次出现的 `K` 对象身份）。`distinct(source)` 单遍拉取直至首个 `None`（不预调 `toArray`），`source` 在返回后不再被拉取。
- **键稳定性与重入/异常边界（`COLL-ALG-REENTRY-ERROR`）**：`T`/`K` 的 `hashCode()` 与 `==` 须稳定、符合等价关系、不抛错；输入数组在回调期间不得被调用方原地修改；`Float64.NaN` 不满足自反性，不保证哈希去重/分组语义（与 C0 观察一致）。自由函数无持久容器状态，不存在容器重入破坏；任何来自 `source.next()`、`key`、`hashCode`/`==` 或分配的 `Exception`/`Error` 均原样透传且不留下共享副作用。
- **空输入与零分配**：`distinct([])`、`groupBy([], key)`、`countBy([], key)`、`union([], [])`、`intersect([], r)`、`intersect(l, [])`、`difference([], r)` 直接返回空数组，不分配 `HashSet`/`HashMap` 且不调用 `key`。`union([], r)` / `union(l, [])` 与 `difference(l, [])` 直接委托 `distinct`。`distinct(source)` 在拉到首个元素前不分配 `HashSet`/`ArrayList`。
- **实现策略**：`distinct`/`union`/`difference` 用 `HashSet.add` 布尔返回避免双查找；**`intersect` 先建 `rightSet`（从 `right`），再遍历 `left` 调用 `rightSet.remove(item)`（单次查找同时判定存在与去重）**；`groupBy`/`countBy` 用 `HashMap<K, Int64>` 映射到结果 `ArrayList` 下标（避免重复散列与二次拷贝）。
- **与 `groupRuns` 区分**：保留既有 `groupRuns(items, key: (T) -> Int64)`（仅合并连续相同键），`groupBy` 为全量按键分组。`groupBy`/`countBy`/集合运算仅接受 `Array<T>`（`Cursor` 调用方使用 `oros.iter.toArray`）。

### 原子义务（`COLL-ALG-*`，`T013`）

`COLL-ALG-DISTINCT`、`COLL-ALG-GROUPBY`、`COLL-ALG-COUNTBY`、`COLL-ALG-SETOPS`、`COLL-ALG-EMPTY-ORDER`、`COLL-ALG-REENTRY-ERROR`、`COLL-ALG-PACK`。

---

## 10. `P2-01-collection-c5`：验证、成本对照与独立验收协议

每个已实现切片独立执行下列 7 项门槛，互不抵消；未实现或未通过评审前不得修改 `tests/consumer/negative/collection_unselected.cj` 或 `scripts/validate_packaging.sh`。**每切片使用独立证据目录（如 `evidence/p2/p2-01-collection-c1/`、`evidence/p2/p2-01-collection-c2-set/` 等），绝不修改或覆写历史 `evidence/p2/p2-01-collection/`**（`evidence/p2/p2-01-collection/selected.sha256` 绑定的是 `D-060` 历史提交树）。

1. **`COLL-C5-DIFF`**：固定种子差分测试（每容器 ≥ 5,000 步、多组上限含 `0`/小表/扩容边界/满表），每步对比独立朴素参考模型；保留种子与最短失败前缀。
2. **`COLL-C5-RELEASE`**：隔离栈帧 + `WeakRef(..., CleanupPolicy.EAGER)` 验证所有含引用容器（`Vector`、`LinkedHashSet`、`PriorityQueue`、`BoundedDeque`、`MultiMap` 含 `m >= 2` 的 `removeFirst`、`MultiSet`、`BiMap` 含已失效/已结束 `inner` 置 `None`）在删、替、清、扩/缩容与遗弃容器后活迭代器仍可回收过期强引用。`BitSet`（纯 `Int64`）无元素引用可测，仅验证迭代器 `token = None`。
3. **`COLL-C5-OOM`**：`ulimit -v 1048576`、`cjHeapSize=8MB` 对照 `128MB` 触发真实 `OutOfMemoryError`，覆盖：`Vector`（`reserve`/`add`/`insertAll` 扩容）、`LinkedHashSet`（`order`/`index`/`clear`）、`BitSet`（`set`/`unionWith`/`xorWith` 扩容）、`PriorityQueue`（`preparedHeap`）、`BoundedDeque`（`ring` 扩容）、`MultiMap`（新桶/已有桶 `ArrayList.add`/`clear`）、`MultiSet`（`addIfAbsent`/`clear`）、`BiMap`（双索引 `put` 新建与替换、回滚路径、双 `HashMap(0)` `clear`）。注意 `scripts/validate_packaging.sh:201` 当前硬编码 `for step in order index clear`，扩展新切片时须同步扩展校验夹具并保持历史 `D-060` 夹具可复现。
4. **`COLL-C5-CONSUMER`**：新切片优先使用独立消费入口或版本化夹具（避免静默破坏历史 `D-060` `examples/collection` 对照），验证静态消费、Daily overlay 与负编译禁止表面（`std.collection` 互换、容器 `==`/`hashCode`、内部测试钩子）。
5. **`COLL-C5-PACK`**：纯库 `combined`（`liboros.so` 排除 `src/core/src/testing/*` 与原生符号）重定位消费；`readelf`/`nm` 无原生及测试符号；仅在对应切片验收通过后同步从 `tests/consumer/negative/collection_unselected.cj` 与 `scripts/validate_packaging.sh:129` 移出已交付符号（若改动被历史 `D-060` `selected.sha256` 固定的文件，须注明该清单仅对应 `cd01e83` 历史快照）。
6. **`COLL-C5-PERF`**：正式性能测试放 `bench/src/main.cj`（AGENTS §1.1），按 [AGENTS §8.1](../../AGENTS.md#81-性能测试在独立服务器运行) 在独立 NUMA 服务器先执行 `numactl --hardware` 核对拓扑（绑定失败即停止），运行：
   `pyperf command --affinity="${BENCH_CPU:?}" --rigorous -o "${BENCH_RUN:?}/result.json" -- numactl --membind="${BENCH_NODE:?}" "${BENCH_EXE:?}"`
   该命令含进程启动成本，不作单次 API 调用耗时；各切片对照基线：`LinkedHashMap` vs `HashMap + ArrayList`、`LinkedHashSet` vs `HashSet + ArrayList`、`Vector` vs `ArrayList`、`BoundedDeque` vs `ArrayDeque`、`BitSet` vs `Array<Bool>`、`MultiMap` vs `HashMap<K, ArrayList<V>>`、`MultiSet` vs `HashMap<T, Int64>`。开发机计时不作性能结论。
7. **`COLL-C5-INDEPENDENT`**：未参与实现者分别完成代码审查与验收复审，在新切片独立证据目录绑定 `selected.sha256`、`receipts.sha256` 与 `acceptance.tsv`；§2.5 统一度量未校准时如实记 `not-run`。

---

## 11. 独立设计评审记录（2026-12-24）

| 评审域（独立只读 Agent） | Round 1 | Round 2 | 关闭项与非阻断实现提示 |
| --- | --- | --- | --- |
| `§0`–`§5`（`DesignRevCore`） | `CHANGES_REQUESTED`（`REV-C-1..8`：2 High / 4 Medium / 2 Low） | `APPROVED_FOR_DESIGN_FREEZE` | 8/8 `CLOSED`；实现提示：`BitSet.intersectWith` 仍须清零 `>= effectiveOtherLen` 的高位字；`PriorityQueue.pop` 在 `i == (newCount >> 1) - 1` 且 `newCount` 为偶数时须先判 `right < newCount` 再读 `heap[right]` |
| `§6`–`§10` 与跨文档一致性（`DesignRevRelAndAcc`） | `CHANGES_REQUESTED`（`REV-R-1..11`：1 Blocking / 4 High / 4 Medium / 2 Low） | `APPROVED_FOR_DESIGN_FREEZE`（Round 3 复核 Rev 3 `BiEntry.value: var` 通过） | 11/11 `CLOSED`；实现提示：`MultiSet.removeAll` 须校验 `counts.remove(item)` 返回 `Some(_)`；`bench/src/main.cj` 补全 `PriorityQueue`、`BiMap` 与 `oros.algorithm` 对照基线 |

说明：评审环境未安装 `cjc`，语法与 API 约束依据仓内既有 `src/core/src/` 验证（如 `refEq`、嵌套 `match`、`UInt64(...)` 移位、`HashSet.add` 布尔返回）；封闭标准库内部实现（`HashMap`/`ArrayList` OOM 与尾槽释放）仍须在 C5 运行门实测。
