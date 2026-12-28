package oros.collection

// Shared pure helpers for concrete Int64 flat open-addressing tables and bounded arrays (D-063).
// Kept non-generic with no class wrappers so cjc -O2 avoids per-element field barriers.

@Frozen
@OverflowWrapping
internal func mixInt64(value: Int64): Int64 {
    // Multiply before folding so repeated 16-bit lanes cannot cancel each other.
    // The odd multiplier still permutes consecutive small IDs in a power-of-two table.
    let multiplier = 0x517cc1b727220a95
    let high = (value >> 16) * multiplier
    ((value * multiplier) ^ (high >> 32)) & 0x7fff_ffff_ffff_ffff
}

internal func int64Pow2Cap(minSlots: Int64): Int64 {
    var cap: Int64 = 16
    let maxCap: Int64 = 1 << 61
    while (cap < minSlots && cap < maxCap) {
        cap <<= 1
    }
    cap
}

internal func int64GrowThreshold(cap: Int64): Int64 {
    cap - (cap >> 2)
}

internal func int64NextSlotsCap(current: Int64): Int64 {
    if (current >= (1 << 61)) {
        throw IllegalStateException("Int64 hash table capacity limit exceeded")
    }
    current << 1
}

internal func int64ArrayGrowCap(current: Int64, limit: Int64): Int64 {
    if (current == 0) {
        return if (limit < 16) { limit } else { 16 }
    }
    if (current > limit - current) {
        return limit
    }
    current << 1
}

// Avoid repeated parallel array copies for small tables; large tables still double.
internal func int64EntryCapacity(current: Int64, limit: Int64): Int64 {
    if (current == 16) { return min(128, limit) }
    int64ArrayGrowCap(current, limit)
}

internal func int64InitialHashCap(maxSize: Int64): Int64 {
    if (maxSize >= 9) { 32 } else { 16 }
}

internal func int64FindInOrder(order: Array<Int64>, count: Int64, target: Int64): Int64 {
    var i: Int64 = 0
    while (i < count) {
        if (order[i] == target) {
            return i
        }
        i++
    }
    -1
}

internal func int64RehashOrdered(
    keys: Array<Int64>,
    order: Array<Int64>,
    count: Int64,
    slotOfPos: Array<Int64>,
    newCap: Int64
): Array<Int64> {
    let newSlots = Array<Int64>(newCap, repeat: 0)
    let mask = newCap - 1
    for (p in 0..count) {
        let id = order[p]
        var idx = mixInt64(keys[id]) & mask
        while (newSlots[idx] != 0) {
            idx = (idx + 1) & mask
        }
        newSlots[idx] = id + 1
        slotOfPos[id] = idx
    }
    newSlots
}

internal func int64BackwardShiftDelete(
    slots: Array<Int64>,
    keys: Array<Int64>,
    slotOfPos: Array<Int64>,
    startHole: Int64,
    keyStride!: Int64 = 1
): Unit {
    let mask = slots.size - 1
    var hole = startHole
    slots[hole] = 0
    var scan = (hole + 1) & mask
    while (slots[scan] != 0) {
        let entryIdx = slots[scan] - 1
        let ideal = mixInt64(keys[entryIdx * keyStride]) & mask
        if (((scan - ideal) & mask) >= ((scan - hole) & mask)) {
            slots[hole] = slots[scan]
            // String indexes locate moved rows by their cached hash instead of a reverse array.
            if (slotOfPos.size != 0) { slotOfPos[entryIdx] = hole }
            slots[scan] = 0
            hole = scan
        }
        scan = (scan + 1) & mask
    }
}

internal func int64FindEmptySlot(slots: Array<Int64>, key: Int64): Int64 {
    let mask = slots.size - 1
    var idx = mixInt64(key) & mask
    while (slots[idx] != 0) {
        idx = (idx + 1) & mask
    }
    idx
}

internal func int64FillDense(keys: Array<Int64>, count: Int64, newSlots: Array<Int64>, slotOfPos: Array<Int64>): Unit {
    let mask = newSlots.size - 1
    for (i in 0..count) {
        var idx = mixInt64(keys[i]) & mask
        while (newSlots[idx] != 0) {
            idx = (idx + 1) & mask
        }
        newSlots[idx] = i + 1
        slotOfPos[i] = idx
    }
}
