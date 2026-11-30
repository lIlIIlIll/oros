package oros.algorithm

import oros.iter.{Cursor, toArray}
import std.collection.ArrayList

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
