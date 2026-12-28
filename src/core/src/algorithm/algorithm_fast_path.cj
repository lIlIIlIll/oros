package oros.algorithm

import std.overflow.WrappingOp

/*
 * Concrete Int64 batch fast paths and try*Fast dispatchers for whole-array
 * entry points. Kept non-generic so cjc emits specialized code inside this
 * static archive without adding @Frozen to the public .cjo ABI.
 *
 * Table state lives in a single-allocation scratch box only across batch calls
 * while each hot loop caches arrays/masks in local variables to avoid per-item
 * CJ_MCC_ReadRefField barriers and method calls.
 */

private let probeInt64GroupArray = Array<(Int64, Array<Int64>)>()
private let probeStringGroupArray = Array<(String, Array<String>)>()
private let probeInt64CountArray = Array<(Int64, Int64)>()
private let probeStringCountArray = Array<(String, Int64)>()

func mixInt64(value: Int64): Int64 {
    let h = value.wrappingMul(0x517cc1b727220a95)
    (h ^ (h >> 32)) & 0x7fff_ffff_ffff_ffff
}

private func pow2Cap(minSlots: Int64): Int64 {
    var cap: Int64 = 16
    let maxCap: Int64 = 1 << 61
    while (cap < minSlots && cap < maxCap) {
        cap <<= 1
    }
    cap
}

private func growThreshold(cap: Int64): Int64 {
    cap - (cap >> 2)
}

private func initialIntSetCap(hint: Int64): Int64 {
    if (hint <= 0) { return 16 }
    if (hint < 128) { pow2Cap(hint * 2) } else { pow2Cap(hint) }
}

private func copyPrefixInt64To(src: Array<Int64>, len: Int64, newCap: Int64): Array<Int64> {
    let out = Array<Int64>(newCap, repeat: 0)
    src.copyTo(out, 0, 0, len)
    out
}

private func finishInt64(out: Array<Int64>, outLen: Int64): Array<Int64> {
    if (outLen == out.size) { out } else { copyPrefixInt64To(out, outLen, outLen) }
}

private func findEmptyInt64(keys: Array<Int64>, value: Int64, mask: Int64): Int64 {
    var idx = mixInt64(value) & mask
    while (keys[idx] != 0) {
        idx = (idx + 1) & mask
    }
    idx
}

private func findEmptyByState(states: Array<UInt8>, value: Int64, mask: Int64): Int64 {
    var idx = mixInt64(value) & mask
    while (states[idx] != 0u8) {
        idx = (idx + 1) & mask
    }
    idx
}

private func findEmptyByInt(occupancy: Array<Int64>, value: Int64, mask: Int64): Int64 {
    var idx = mixInt64(value) & mask
    while (occupancy[idx] != 0) {
        idx = (idx + 1) & mask
    }
    idx
}

private func rehashInt64Set(oldKeys: Array<Int64>, newCap: Int64): Array<Int64> {
    let newMask = newCap - 1
    let newKeys = Array<Int64>(newCap, repeat: 0)
    for (k in oldKeys) {
        if (k != 0) {
            newKeys[findEmptyInt64(newKeys, k, newMask)] = k
        }
    }
    newKeys
}

private func rehashInt64States(
    oldKeys: Array<Int64>,
    oldStates: Array<UInt8>,
    newCap: Int64
): (Array<Int64>, Array<UInt8>) {
    let newMask = newCap - 1
    let newKeys = Array<Int64>(newCap, repeat: 0)
    let newStates = Array<UInt8>(newCap, repeat: 0u8)
    for (i in 0..oldKeys.size) {
        if (oldStates[i] != 0u8) {
            let ni = findEmptyByState(newStates, oldKeys[i], newMask)
            newKeys[ni] = oldKeys[i]
            newStates[ni] = oldStates[i]
        }
    }
    (newKeys, newStates)
}

private func rehashInt64Slots(
    oldKeys: Array<Int64>,
    oldSlots: Array<Int64>,
    newCap: Int64
): (Array<Int64>, Array<Int64>) {
    let newMask = newCap - 1
    let newKeys = Array<Int64>(newCap, repeat: 0)
    let newSlots = Array<Int64>(newCap, repeat: 0)
    for (i in 0..oldKeys.size) {
        if (oldSlots[i] != 0) {
            let ni = findEmptyByInt(newSlots, oldKeys[i], newMask)
            newKeys[ni] = oldKeys[i]
            newSlots[ni] = oldSlots[i]
        }
    }
    (newKeys, newSlots)
}

private func rehashInt64Counts(
    oldKeys: Array<Int64>,
    oldCounts: Array<Int64>,
    oldOrder: Array<Int64>,
    count: Int64,
    newCap: Int64
): (Array<Int64>, Array<Int64>, Array<Int64>) {
    let newMask = newCap - 1
    let newThr = growThreshold(newCap)
    let newKeys = Array<Int64>(newCap, repeat: 0)
    let newCounts = Array<Int64>(newCap, repeat: 0)
    let newOrder = Array<Int64>(newThr, repeat: 0)
    for (o in 0..count) {
        let oldIdx = oldOrder[o]
        let ni = findEmptyByInt(newCounts, oldKeys[oldIdx], newMask)
        newKeys[ni] = oldKeys[oldIdx]
        newCounts[ni] = oldCounts[oldIdx]
        newOrder[o] = ni
    }
    (newKeys, newCounts, newOrder)
}

private class Int64SetState {
    var keys: Array<Int64>
    var cap: Int64
    var nonZero: Int64 = 0
    var hasZero: Bool = false

    init(hint: Int64) {
        let initial = initialIntSetCap(hint)
        keys = Array<Int64>(initial, repeat: 0)
        cap = initial
    }
}

private func addUniqueInt64(items: Array<Int64>, state: Int64SetState, out: Array<Int64>, startLen: Int64): Int64 {
    var keys = state.keys
    var cap = state.cap
    var mask = cap - 1
    var threshold = growThreshold(cap)
    var nonZero = state.nonZero
    var hasZero = state.hasZero
    var outLen = startLen
    for (item in items) {
        if (item == 0) {
            if (!hasZero) {
                hasZero = true
                out[outLen] = 0
                outLen++
            }
            continue
        }
        var idx = mixInt64(item) & mask
        while (keys[idx] != 0 && keys[idx] != item) {
            idx = (idx + 1) & mask
        }
        if (keys[idx] == 0) {
            if (nonZero >= threshold) {
                cap <<= 1
                mask = cap - 1
                threshold = growThreshold(cap)
                keys = rehashInt64Set(keys, cap)
                idx = findEmptyInt64(keys, item, mask)
            }
            keys[idx] = item
            nonZero++
            out[outLen] = item
            outLen++
        }
    }
    state.keys = keys
    state.cap = cap
    state.nonZero = nonZero
    state.hasZero = hasZero
    outLen
}

private func markBlockedInt64(items: Array<Int64>, state: Int64SetState): Unit {
    var keys = state.keys
    var cap = state.cap
    var mask = cap - 1
    var threshold = growThreshold(cap)
    var nonZero = state.nonZero
    var hasZero = state.hasZero
    for (item in items) {
        if (item == 0) {
            hasZero = true
            continue
        }
        var idx = mixInt64(item) & mask
        while (keys[idx] != 0 && keys[idx] != item) {
            idx = (idx + 1) & mask
        }
        if (keys[idx] == 0) {
            if (nonZero >= threshold) {
                cap <<= 1
                mask = cap - 1
                threshold = growThreshold(cap)
                keys = rehashInt64Set(keys, cap)
                idx = findEmptyInt64(keys, item, mask)
            }
            keys[idx] = item
            nonZero++
        }
    }
    state.keys = keys
    state.cap = cap
    state.nonZero = nonZero
    state.hasZero = hasZero
}

func tryDistinctFast<T>(items: Array<T>): Option<Array<T>> where T <: Hashable & Equatable<T> {
    match (items) {
        case xs: Array<Int64> => distinctInt64(xs) as Array<T>
        case xs: Array<String> => distinctString(xs) as Array<T>
        case _ => None
    }
}

func tryGroupByFast<T, K>(items: Array<T>, key: (T) -> K): Option<Array<(K, Array<T>)>>
    where K <: Hashable & Equatable<K> {
    match ((items, key)) {
        case (xs: Array<Int64>, kfn: (Int64) -> Int64) =>
            // Check exact result array type before invoking `kfn` so a supertype K cannot call `key` twice.
            if (!(probeInt64GroupArray is Array<(K, Array<T>)>)) { return None }
            groupByInt64(xs, kfn) as Array<(K, Array<T>)>
        case (xs: Array<String>, kfn: (String) -> String) =>
            if (!(probeStringGroupArray is Array<(K, Array<T>)>)) { return None }
            groupByString(xs, kfn) as Array<(K, Array<T>)>
        case _ => None
    }
}

func tryCountByFast<T, K>(items: Array<T>, key: (T) -> K): Option<Array<(K, Int64)>>
    where K <: Hashable & Equatable<K> {
    match ((items, key)) {
        case (xs: Array<Int64>, kfn: (Int64) -> Int64) =>
            if (!(probeInt64CountArray is Array<(K, Int64)>)) { return None }
            countByInt64(xs, kfn) as Array<(K, Int64)>
        case (xs: Array<String>, kfn: (String) -> String) =>
            if (!(probeStringCountArray is Array<(K, Int64)>)) { return None }
            countByString(xs, kfn) as Array<(K, Int64)>
        case _ => None
    }
}

func tryUnionFast<T>(left: Array<T>, right: Array<T>): Option<Array<T>> where T <: Hashable & Equatable<T> {
    match ((left, right)) {
        case (l: Array<Int64>, r: Array<Int64>) => unionInt64(l, r) as Array<T>
        case (l: Array<String>, r: Array<String>) => unionString(l, r) as Array<T>
        case _ => None
    }
}

func tryIntersectFast<T>(left: Array<T>, right: Array<T>): Option<Array<T>> where T <: Hashable & Equatable<T> {
    match ((left, right)) {
        case (l: Array<Int64>, r: Array<Int64>) => intersectInt64(l, r) as Array<T>
        case (l: Array<String>, r: Array<String>) => intersectString(l, r) as Array<T>
        case _ => None
    }
}

func tryDifferenceFast<T>(left: Array<T>, right: Array<T>): Option<Array<T>> where T <: Hashable & Equatable<T> {
    match ((left, right)) {
        case (l: Array<Int64>, r: Array<Int64>) => differenceInt64(l, r) as Array<T>
        case (l: Array<String>, r: Array<String>) => differenceString(l, r) as Array<T>
        case _ => None
    }
}

// Dense nonnegative IDs need one byte of membership state instead of a hash table.
// Cap the working set and fall back before allocating if any ID is out of range.
private func denseDomain(left: Array<Int64>, right: Array<Int64>): Int64 {
    let size = min(max(left.size, right.size), 65536)
    if (size < 64) { return 0 }
    var bits: Int64 = 0
    for (v in left) { bits |= v }
    for (v in right) { bits |= v }
    if (bits < 0 || bits >= size) { return 0 }
    bits + 1
}

private func collectDense(items: Array<Int64>, seen: Array<UInt8>, out: Array<Int64>, start: Int64): Int64 {
    var n = start
    for (item in items) {
        if (seen[item] == 0u8) {
            seen[item] = 1u8
            out[n] = item
            n++
        }
    }
    n
}

func distinctInt64(items: Array<Int64>): Array<Int64> {
    let size = denseDomain(items, Array<Int64>())
    if (size > 0) {
        let seen = Array<UInt8>(size, repeat: 0u8)
        let out = Array<Int64>(size, repeat: 0)
        return finishInt64(out, collectDense(items, seen, out, 0))
    }
    let state = Int64SetState(items.size)
    let out = Array<Int64>(items.size, repeat: 0)
    finishInt64(out, addUniqueInt64(items, state, out, 0))
}

func unionInt64(left: Array<Int64>, right: Array<Int64>): Array<Int64> {
    let size = denseDomain(left, right)
    if (size > 0) {
        let seen = Array<UInt8>(size, repeat: 0u8)
        let out = Array<Int64>(size, repeat: 0)
        let n = collectDense(left, seen, out, 0)
        return finishInt64(out, collectDense(right, seen, out, n))
    }
    let total = left.size + right.size
    let state = Int64SetState(total)
    let out = Array<Int64>(total, repeat: 0)
    let mid = addUniqueInt64(left, state, out, 0)
    finishInt64(out, addUniqueInt64(right, state, out, mid))
}

func differenceInt64(left: Array<Int64>, right: Array<Int64>): Array<Int64> {
    let size = denseDomain(left, right)
    if (size > 0) {
        let seen = Array<UInt8>(size, repeat: 0u8)
        for (v in right) { seen[v] = 1u8 }
        let out = Array<Int64>(min(size, left.size), repeat: 0)
        return finishInt64(out, collectDense(left, seen, out, 0))
    }
    let state = Int64SetState(left.size + right.size)
    markBlockedInt64(right, state)
    let out = Array<Int64>(left.size, repeat: 0)
    finishInt64(out, addUniqueInt64(left, state, out, 0))
}

private func buildRightStates(right: Array<Int64>): (Array<Int64>, Array<UInt8>, Int64) {
    var cap = initialIntSetCap(right.size)
    var mask = cap - 1
    var threshold = growThreshold(cap)
    var keys = Array<Int64>(cap, repeat: 0)
    var states = Array<UInt8>(cap, repeat: 0u8)
    var count: Int64 = 0
    for (item in right) {
        var idx = mixInt64(item) & mask
        while (states[idx] != 0u8 && keys[idx] != item) {
            idx = (idx + 1) & mask
        }
        if (states[idx] == 0u8) {
            if (count >= threshold) {
                cap <<= 1
                mask = cap - 1
                threshold = growThreshold(cap)
                let grown = rehashInt64States(keys, states, cap)
                keys = grown[0]
                states = grown[1]
                idx = findEmptyByState(states, item, mask)
            }
            states[idx] = 1u8
            keys[idx] = item
            count++
        }
    }
    (keys, states, mask)
}

func intersectInt64(left: Array<Int64>, right: Array<Int64>): Array<Int64> {
    let size = denseDomain(left, right)
    if (size > 0) {
        let seen = Array<UInt8>(size, repeat: 1u8)
        for (v in right) { seen[v] = 0u8 }
        let out = Array<Int64>(min(size, min(left.size, right.size)), repeat: 0)
        return finishInt64(out, collectDense(left, seen, out, 0))
    }
    let (keys, states, mask) = buildRightStates(right)
    let outCap = if (left.size < right.size) { left.size } else { right.size }
    let out = Array<Int64>(outCap, repeat: 0)
    var outLen: Int64 = 0
    for (item in left) {
        var idx = mixInt64(item) & mask
        while (states[idx] != 0u8 && keys[idx] != item) {
            idx = (idx + 1) & mask
        }
        if (states[idx] == 1u8) {
            states[idx] = 2u8
            out[outLen] = item
            outLen++
        }
    }
    finishInt64(out, outLen)
}

func groupByInt64(items: Array<Int64>, key: (Int64) -> Int64): Array<(Int64, Array<Int64>)> {
    let n = items.size
    let groupOf = Array<Int64>(n, repeat: 0)
    var cap: Int64 = 128
    var mask: Int64 = 127
    var threshold: Int64 = 96
    var tableKeys = Array<Int64>(128, repeat: 0)
    var tableSlots = Array<Int64>(128, repeat: 0)
    var outKeys = Array<Int64>(96, repeat: 0)
    var sizes = Array<Int64>(96, repeat: 0)
    var numGroups: Int64 = 0
    for (i in 0..n) {
        let k = key(items[i])
        var idx = mixInt64(k) & mask
        while (tableSlots[idx] != 0 && tableKeys[idx] != k) {
            idx = (idx + 1) & mask
        }
        let s1 = tableSlots[idx]
        if (s1 != 0) {
            let g = s1 - 1
            sizes[g] += 1
            groupOf[i] = g
            continue
        }
        if (numGroups >= threshold) {
            cap <<= 1
            mask = cap - 1
            threshold = growThreshold(cap)
            let grown = rehashInt64Slots(tableKeys, tableSlots, cap)
            tableKeys = grown[0]
            tableSlots = grown[1]
            outKeys = copyPrefixInt64To(outKeys, numGroups, threshold)
            sizes = copyPrefixInt64To(sizes, numGroups, threshold)
            idx = findEmptyByInt(tableSlots, k, mask)
        }
        tableSlots[idx] = numGroups + 1
        tableKeys[idx] = k
        outKeys[numGroups] = k
        sizes[numGroups] = 1
        groupOf[i] = numGroups
        numGroups++
    }
    buildInt64Groups(items, groupOf, outKeys, sizes, numGroups)
}

private func buildInt64Groups(
    items: Array<Int64>,
    groupOf: Array<Int64>,
    outKeys: Array<Int64>,
    sizes: Array<Int64>,
    numGroups: Int64
): Array<(Int64, Array<Int64>)> {
    let buckets = Array<Array<Int64>>(numGroups, { g => Array<Int64>(sizes[g], repeat: 0) })
    let cursors = Array<Int64>(numGroups, repeat: 0)
    for (i in 0..items.size) {
        let g = groupOf[i]
        let pos = cursors[g]
        buckets[g][pos] = items[i]
        cursors[g] = pos + 1
    }
    Array<(Int64, Array<Int64>)>(numGroups, { g => (outKeys[g], buckets[g]) })
}

func countByInt64(items: Array<Int64>, key: (Int64) -> Int64): Array<(Int64, Int64)> {
    var cap: Int64 = 128
    var mask: Int64 = 127
    var threshold: Int64 = 96
    var tableKeys = Array<Int64>(128, repeat: 0)
    var tableCounts = Array<Int64>(128, repeat: 0)
    var order = Array<Int64>(96, repeat: 0)
    var outLen: Int64 = 0
    for (item in items) {
        let k = key(item)
        var idx = mixInt64(k) & mask
        while (tableCounts[idx] != 0 && tableKeys[idx] != k) {
            idx = (idx + 1) & mask
        }
        let c = tableCounts[idx]
        if (c != 0) {
            tableCounts[idx] = c + 1
            continue
        }
        if (outLen >= threshold) {
            cap <<= 1
            mask = cap - 1
            threshold = growThreshold(cap)
            let grown = rehashInt64Counts(tableKeys, tableCounts, order, outLen, cap)
            tableKeys = grown[0]
            tableCounts = grown[1]
            order = grown[2]
            idx = findEmptyByInt(tableCounts, k, mask)
        }
        tableKeys[idx] = k
        tableCounts[idx] = 1
        order[outLen] = idx
        outLen++
    }
    let tk = tableKeys
    let tc = tableCounts
    let ord = order
    Array<(Int64, Int64)>(outLen, { i => let slot = ord[i]; (tk[slot], tc[slot]) })
}
