package oros.algorithm

import oros.iter.{Cursor, toArray}
import std.collection.{ArrayList, HashMap, HashSet}

/*
 * Algorithms operate on cursors or arrays and never own a container of their
 * own. Each reports what it decided instead of throwing for an ordinary miss.
 */

/**
 * 从头查找首个满足条件的位置，命中即停止。
 *
 * @param items 按下标递增顺序检查的数组。
 * @param predicate 判断当前元素是否匹配。
 * @return 从零开始的下标；未命中时为 None。
 */
public func findIndex<T>(items: Array<T>, predicate: (T) -> Bool): Option<Int64> {
    for (i in 0..items.size) {
        if (predicate(items[i])) { return Some(i) }
    }
    None
}

/**
 * 从头查找首个匹配元素。
 *
 * @param items 待查找的数组。
 * @param predicate 返回 true 时停止查找。
 * @return 首个匹配值；未命中时为 None。
 */
public func find<T>(items: Array<T>, predicate: (T) -> Bool): Option<T> {
    match (findIndex(items, predicate)) {
        case Some(index) => Some(items[index])
        case None => None
    }
}

/**
 * 判断是否存在符合条件的元素。
 *
 * @param items 待检查的数组。
 * @param predicate 返回 true 时停止检查。
 * @return 至少一次命中为 true；空数组为 false。
 */
public func any<T>(items: Array<T>, predicate: (T) -> Bool): Bool { findIndex(items, predicate).isSome() }

/**
 * 判断是否所有元素都满足条件。
 *
 * @param items 待检查的数组。
 * @param predicate 返回 false 时停止检查。
 * @return 没有反例为 true，包括空数组。
 */
public func all<T>(items: Array<T>, predicate: (T) -> Bool): Bool {
    findIndex(items, { v: T => !predicate(v) }).isNone()
}

/**
 * 统计符合条件的元素个数。
 *
 * @param items 逐项遍历的数组。
 * @param predicate 返回 true 的项计入总数。
 * @return 匹配次数，重复项分别计数。
 */
public func count<T>(items: Array<T>, predicate: (T) -> Bool): Int64 {
    var total: Int64 = 0
    for (item in items) {
        if (predicate(item)) { total++ }
    }
    total
}

/**
 * 按比较器稳定排序，不改变输入。
 *
 * @param items 待排序的数组。
 * @param compare 负数表示左项在前，零表示同序，正数表示右项在前。
 * @return 有序的新数组，等价元素保留原顺序。
 */
public func sortBy<T>(items: Array<T>, compare: (T, T) -> Int64): Array<T> {
    if (items.size <= 1) { return items.clone() }
    stableSort(items.clone(), compare)
}

func stableSort<T>(items: Array<T>, compare: (T, T) -> Int64): Array<T> {
    if (items.size <= 1) { return items }
    let middle = items.size / 2
    let left = stableSort(items.slice(0, middle), compare)
    let right = stableSort(items.slice(middle, items.size - middle), compare)
    let out = Array<T>(items.size, repeat: items[0])
    var l = 0
    var r = 0
    var write = 0
    while (l < left.size && r < right.size) {
        /* `<= 0` keeps the left element first, which is what makes it stable. */
        if (compare(left[l], right[r]) <= 0) {
            out[write] = left[l]
            l++
        } else {
            out[write] = right[r]
            r++
        }
        write++
    }
    while (l < left.size) {
        out[write] = left[l]
        l++
        write++
    }
    while (r < right.size) {
        out[write] = right[r]
        r++
        write++
    }
    out
}

/**
 * 按比较器的反向顺序稳定排序，不改变输入。
 *
 * @param items 待排序的数组。
 * @param compare 按正序比较，左项较小时返回负数，等价时返回零，较大时返回正数。
 * @return 降序的新数组，等价元素保留原顺序。
 */
public func sortDescending<T>(items: Array<T>, compare: (T, T) -> Int64): Array<T> {
    sortBy(items, { a: T, b: T => compare(b, a) })
}

/**
 * 将相邻且键相同的元素合为一段，隔开的同键段不合并。
 *
 * @param items 按原顺序分段的数组。
 * @param key 为每个元素计算整数键。
 * @return 按出现顺序排列的非空段，空输入得到零段。
 */
public func groupRuns<T>(items: Array<T>, key: (T) -> Int64): Array<Array<T>> {
    let out = ArrayList<Array<T>>()
    if (items.size == 0) { return out.toArray() }
    var current = ArrayList<T>()
    current.add(items[0])
    var currentKey = key(items[0])
    for (i in 1..items.size) {
        let nextKey = key(items[i])
        if (nextKey == currentKey) {
            current.add(items[i])
        } else {
            out.add(current.toArray())
            current = ArrayList<T>()
            current.add(items[i])
            currentKey = nextKey
        }
    }
    out.add(current.toArray())
    out.toArray()
}

/**
 * 按固定上限切出互不重叠的批次。
 *
 * @param items 为各批次共享底层存储的原数组。
 * @param size 每批最多包含的元素数。
 * @return 按原顺序排列的切片，末批可较短，空输入得到零批。
 * @throws IllegalArgumentException 批大小不为正数。
 */
public func chunk<T>(items: Array<T>, size: Int64): Array<Array<T>> {
    if (size <= 0) { throw IllegalArgumentException("chunk size must be positive") }
    let out = ArrayList<Array<T>>()
    var start: Int64 = 0
    while (start < items.size) {
        let length = if (items.size - start < size) { items.size - start } else { size }
        out.add(items.slice(start, length))
        start += length
    }
    out.toArray()
}

/**
 * 在每个分隔元素处切分，丢弃分隔元素并保留空段。
 *
 * @param items 待切分的数组。
 * @param separator 返回 true 表示该元素是分隔符。
 * @return 按顺序排列的各段，空输入也有一个空段。
 */
public func splitWhen<T>(items: Array<T>, separator: (T) -> Bool): Array<Array<T>> {
    let out = ArrayList<Array<T>>()
    var current = ArrayList<T>()
    for (item in items) {
        if (separator(item)) {
            out.add(current.toArray())
            current = ArrayList<T>()
        } else {
            current.add(item)
        }
    }
    out.add(current.toArray())
    out.toArray()
}

/**
 * 收集游标的全部剩余元素，再切为互不重叠的窗口。
 *
 * @param source 将被消耗至结束的有限游标。
 * @param size 每个窗口的最大元素数。
 * @return 按读取顺序排列的窗口，末窗可较短。
 * @throws IllegalArgumentException 窗口大小不为正数，尚未读取游标。
 */
public func window<T>(source: Cursor<T>, size: Int64): Array<Array<T>> {
    if (size <= 0) { throw IllegalArgumentException("window size must be positive") }
    chunk(toArray(source), size)
}

/**
 * 按相等性去重，不修改原数组。
 *
 * @param items 可能含重复值的数组。
 * @return 按首次出现顺序排列的不同元素。
 */
public func distinct<T>(items: Array<T>): Array<T> where T <: Hashable & Equatable<T> {
    if (items.size == 0) {
        return Array<T>()
    }
    if (let Some(res) <- tryDistinctFast(items)) { return res }
    let seen = HashSet<T>()
    let out = ArrayList<T>()
    for (item in items) {
        if (seen.add(item)) {
            out.add(item)
        }
    }
    out.toArray()
}

/**
 * 单次遍历游标，对剩余元素去重。
 *
 * @param source 将被消耗至结束的有限游标。
 * @return 按首次读到的顺序排列的不同元素。
 */
public func distinct<T>(source: Cursor<T>): Array<T> where T <: Hashable & Equatable<T> {
    var seen: ?HashSet<T> = None
    var out: ?ArrayList<T> = None
    while (let Some(item) <- source.next()) {
        let set = match (seen) {
            case Some(existing) => existing
            case None =>
                let created = HashSet<T>()
                seen = Some(created)
                created
        }
        if (set.add(item)) {
            let list = match (out) {
                case Some(existing) => existing
                case None =>
                    let created = ArrayList<T>()
                    out = Some(created)
                    created
            }
            list.add(item)
        }
    }
    match (out) {
        case Some(list) => list.toArray()
        case None => Array<T>()
    }
}

/**
 * 按键合并所有同键元素，各组内保留原顺序。
 *
 * @param items 待分组的数组。
 * @param key 为每项提取分组键，每项调用一次。
 * @return 按键首次出现顺序排列的键与元素数组对。
 */
public func groupBy<T, K>(items: Array<T>, key: (T) -> K): Array<(K, Array<T>)>
    where K <: Hashable & Equatable<K> {
    if (items.size == 0) {
        return Array<(K, Array<T>)>()
    }
    if (let Some(res) <- tryGroupByFast(items, key)) { return res }
    let index = HashMap<K, Int64>()
    let keys = ArrayList<K>()
    let groups = ArrayList<ArrayList<T>>()
    for (item in items) {
        let k = key(item)
        if (let Some(pos) <- index.get(k)) {
            groups[pos].add(item)
        } else {
            let pos = groups.size
            let _ = index.add(k, pos)
            keys.add(k)
            let bucket = ArrayList<T>()
            bucket.add(item)
            groups.add(bucket)
        }
    }
    Array<(K, Array<T>)>(keys.size, { i => (keys[i], groups[i].toArray()) })
}

/**
 * 按键统计出现次数。
 *
 * @param items 待统计的数组。
 * @param key 为每项提取计数键，每项调用一次。
 * @return 按键首次出现顺序排列的键与次数对。
 */
public func countBy<T, K>(items: Array<T>, key: (T) -> K): Array<(K, Int64)>
    where K <: Hashable & Equatable<K> {
    if (items.size == 0) {
        return Array<(K, Int64)>()
    }
    if (let Some(res) <- tryCountByFast(items, key)) { return res }
    let index = HashMap<K, Int64>()
    let keys = ArrayList<K>()
    let counts = ArrayList<Int64>()
    for (item in items) {
        let k = key(item)
        if (let Some(pos) <- index.get(k)) {
            counts[pos] += 1
        } else {
            let pos = counts.size
            let _ = index.add(k, pos)
            keys.add(k)
            counts.add(1)
        }
    }
    Array<(K, Int64)>(keys.size, { i => (keys[i], counts[i]) })
}

/**
 * 先遍历左侧再遍历右侧，合并并去重。
 *
 * @param left 优先保留顺序的数组。
 * @param right 补充尚未出现的元素的数组。
 * @return 按首次出现顺序排列的并集。
 */
public func union<T>(left: Array<T>, right: Array<T>): Array<T> where T <: Hashable & Equatable<T> {
    if (left.size == 0) {
        return distinct(right)
    }
    if (right.size == 0) {
        return distinct(left)
    }
    if (let Some(res) <- tryUnionFast(left, right)) { return res }
    let seen = HashSet<T>()
    let out = ArrayList<T>()
    for (item in left) {
        if (seen.add(item)) {
            out.add(item)
        }
    }
    for (item in right) {
        if (seen.add(item)) {
            out.add(item)
        }
    }
    out.toArray()
}

/**
 * 保留两侧共有的元素并去重。
 *
 * @param left 决定输出顺序的数组。
 * @param right 用于判断成员资格的数组。
 * @return 按左侧首次出现顺序排列的交集。
 */
public func intersect<T>(left: Array<T>, right: Array<T>): Array<T> where T <: Hashable & Equatable<T> {
    if (left.size == 0 || right.size == 0) {
        return Array<T>()
    }
    if (let Some(res) <- tryIntersectFast(left, right)) { return res }
    let rightSet = HashSet<T>()
    for (item in right) {
        let _ = rightSet.add(item)
    }
    let out = ArrayList<T>()
    for (item in left) {
        if (rightSet.remove(item)) {
            out.add(item)
        }
    }
    out.toArray()
}

/**
 * 排除右侧已有的元素并去重。
 *
 * @param left 待筛选的数组。
 * @param right 提供排除项的数组。
 * @return 按左侧首次出现顺序排列的差集。
 */
public func difference<T>(left: Array<T>, right: Array<T>): Array<T> where T <: Hashable & Equatable<T> {
    if (left.size == 0) {
        return Array<T>()
    }
    if (right.size == 0) {
        return distinct(left)
    }
    if (let Some(res) <- tryDifferenceFast(left, right)) { return res }
    let seen = HashSet<T>()
    for (item in right) {
        let _ = seen.add(item)
    }
    let out = ArrayList<T>()
    for (item in left) {
        if (seen.add(item)) {
            out.add(item)
        }
    }
    out.toArray()
}
