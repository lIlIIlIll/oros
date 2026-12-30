package oros.algorithm

import std.collection.{ArrayList, HashMap, HashSet}

/*
 * Concrete String batch fast paths using std.collection tables directly.
 * Kept non-generic so cjc emits specialized code inside this static archive
 * without adding @Frozen; avoids large preallocated Array<String> buffers that
 * increased GC overhead under Server pyperf measurements.
 */

// Bound speculative storage when most inputs are duplicates.
private func stringSet(size: Int64): HashSet<String> {
    HashSet<String>(if (size > 512) { 512 } else { size })
}

func distinctString(items: Array<String>): Array<String> {
    let seen = stringSet(items.size)
    let out = ArrayList<String>()
    for (item in items) {
        if (seen.add(item)) {
            out.add(item)
        }
    }
    out.toArray()
}

/**
 * 按字符串键分组，组内保留原顺序。
 *
 * @param items 待分组的字符串数组。
 * @param key 从每项提取字符串键，每项调用一次。
 * @return 按键首次出现顺序排列的键与字符串数组对。
 */
public func groupBy(items: Array<String>, key: (String) -> String): Array<(String, Array<String>)> {
    if (items.size == 0) {
        return Array<(String, Array<String>)>()
    }
    groupByString(items, key)
}

/**
 * 按字符串键统计出现次数。
 *
 * @param items 待统计的字符串数组。
 * @param key 从每项提取字符串键，每项调用一次。
 * @return 按键首次出现顺序排列的键与次数对。
 */
public func countBy(items: Array<String>, key: (String) -> String): Array<(String, Int64)> {
    if (items.size == 0) {
        return Array<(String, Int64)>()
    }
    countByString(items, key)
}

func groupByString(items: Array<String>, key: (String) -> String): Array<(String, Array<String>)> {
    let index = HashMap<String, Int64>()
    let keys = ArrayList<String>()
    let groups = ArrayList<ArrayList<String>>()
    for (item in items) {
        let k = key(item)
        match (index.get(k)) {
            case Some(existing) => groups[existing].add(item)
            case None =>
                let _ = index.add(k, groups.size)
                keys.add(k)
                let bucket = ArrayList<String>()
                bucket.add(item)
                groups.add(bucket)
        }
    }
    Array<(String, Array<String>)>(keys.size, { i => (keys[i], groups[i].toArray()) })
}

func countByString(items: Array<String>, key: (String) -> String): Array<(String, Int64)> {
    let index = HashMap<String, Int64>()
    let keys = ArrayList<String>()
    let counts = ArrayList<Int64>()
    for (item in items) {
        let k = key(item)
        match (index.get(k)) {
            case Some(existing) => counts[existing] += 1
            case None =>
                let _ = index.add(k, counts.size)
                keys.add(k)
                counts.add(1)
        }
    }
    Array<(String, Int64)>(keys.size, { i => (keys[i], counts[i]) })
}

func unionString(left: Array<String>, right: Array<String>): Array<String> {
    let seen = stringSet(max(left.size, right.size))
    let out = ArrayList<String>()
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

func intersectString(left: Array<String>, right: Array<String>): Array<String> {
    let rightSet = stringSet(right.size)
    for (item in right) {
        let _ = rightSet.add(item)
    }
    let out = ArrayList<String>()
    for (item in left) {
        if (rightSet.remove(item)) {
            out.add(item)
        }
    }
    out.toArray()
}

func differenceString(left: Array<String>, right: Array<String>): Array<String> {
    let seen = stringSet(max(left.size, right.size))
    for (item in right) {
        let _ = seen.add(item)
    }
    let out = ArrayList<String>()
    for (item in left) {
        if (seen.add(item)) {
            out.add(item)
        }
    }
    out.toArray()
}
