package oros.algorithm

import std.collection.{ArrayList, HashMap, HashSet}

/*
 * Concrete String batch fast paths using std.collection tables directly.
 * Kept non-generic so cjc emits specialized code inside this static archive
 * without adding @Frozen; avoids large preallocated Array<String> buffers that
 * increased GC overhead under Server pyperf measurements.
 */

func distinctString(items: Array<String>): Array<String> {
    let seen = HashSet<String>()
    let out = ArrayList<String>()
    for (item in items) {
        if (seen.add(item)) {
            out.add(item)
        }
    }
    out.toArray()
}

func groupByString(items: Array<String>, key: (String) -> String): Array<(String, Array<String>)> {
    let index = HashMap<String, Int64>()
    let keys = ArrayList<String>()
    let groups = ArrayList<ArrayList<String>>()
    for (item in items) {
        let k = key(item)
        if (let Some(pos) <- index.get(k)) {
            groups[pos].add(item)
        } else {
            let pos = groups.size
            let _ = index.add(k, pos)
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
        if (let Some(pos) <- index.get(k)) {
            counts[pos] += 1
        } else {
            let pos = counts.size
            let _ = index.add(k, pos)
            keys.add(k)
            counts.add(1)
        }
    }
    Array<(String, Int64)>(keys.size, { i => (keys[i], counts[i]) })
}

func unionString(left: Array<String>, right: Array<String>): Array<String> {
    let seen = HashSet<String>()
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
    let rightSet = HashSet<String>()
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
    let seen = HashSet<String>()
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
