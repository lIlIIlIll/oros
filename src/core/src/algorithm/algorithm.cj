package oros.algorithm

import oros.iter.{Cursor, toArray}
import std.collection.{ArrayList, HashMap, HashSet}

/*
 * Algorithms operate on cursors or arrays and never own a container of their
 * own. Each reports what it decided instead of throwing for an ordinary miss.
 */

/* First index satisfying the predicate, or None. */
public func findIndex<T>(items: Array<T>, predicate: (T) -> Bool): Option<Int64> {
    for (i in 0..items.size) {
        if (predicate(items[i])) { return Some(i) }
    }
    None
}

public func find<T>(items: Array<T>, predicate: (T) -> Bool): Option<T> {
    match (findIndex(items, predicate)) {
        case Some(index) => Some(items[index])
        case None => None
    }
}

public func any<T>(items: Array<T>, predicate: (T) -> Bool): Bool { findIndex(items, predicate).isSome() }

public func all<T>(items: Array<T>, predicate: (T) -> Bool): Bool {
    findIndex(items, { v: T => !predicate(v) }).isNone()
}

public func count<T>(items: Array<T>, predicate: (T) -> Bool): Int64 {
    var total: Int64 = 0
    for (item in items) {
        if (predicate(item)) { total++ }
    }
    total
}

/*
 * Stable merge sort. Stability is the reason this exists next to std's sort:
 * callers that group by a secondary key cannot rely on an unstable order.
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

public func sortDescending<T>(items: Array<T>, compare: (T, T) -> Int64): Array<T> {
    sortBy(items, { a: T, b: T => compare(b, a) })
}

/*
 * Groups consecutive elements sharing a key. Runs, not sets: the output order
 * and the run boundaries are both observable, so a caller can rely on them.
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

/* Splits into fixed-size batches; the last batch may be shorter. */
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

/* Blank-delimited word split with an explicit predicate, no implicit trim. */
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

/* Collects a cursor and applies a bounded window, never materializing twice. */
public func window<T>(source: Cursor<T>, size: Int64): Array<Array<T>> {
    if (size <= 0) { throw IllegalArgumentException("window size must be positive") }
    chunk(toArray(source), size)
}

/* Deduplicates elements preserving first-seen order without mutating input. */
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

/* Single-pass deduplication over a cursor, allocating lazily on the first element. */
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

/* Groups all elements by key in first-seen key and in-group order, calling `key` once per item. */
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

/* Counts element frequencies by key in first-seen key order, calling `key` once per item. */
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

/* Set union preserving first-seen order (`left`, then `right`). */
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

/* Set intersection preserving `left` first-seen order via single-lookup `rightSet.remove`. */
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

/* Set difference (`left \ right`) preserving `left` first-seen order. */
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
