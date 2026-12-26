package oros.collection

import std.overflow.WrappingOp

// Shared pure helpers for concrete Int64 flat open-addressing tables and bounded arrays (D-063).
// Kept non-generic with no class wrappers so cjc -O2 avoids per-element field barriers.

internal func mixInt64(value: Int64): Int64 {
    let h = value.wrappingMul(0x517cc1b727220a95)
    (h ^ (h >> 32)) & 0x7fff_ffff_ffff_ffff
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

internal func int64InitialHashCap(maxSize: Int64): Int64 {
    let target = if (maxSize <= 0) {
        16
    } else if (maxSize < 16) {
        maxSize * 2
    } else {
        16
    }
    int64Pow2Cap(target)
}

internal func int64BackwardShiftDelete(
    slots: Array<Int64>,
    keys: Array<Int64>,
    slotOfPos: Array<Int64>,
    startHole: Int64
): Unit {
    let mask = slots.size - 1
    var hole = startHole
    slots[hole] = 0
    var scan = (hole + 1) & mask
    while (slots[scan] != 0) {
        let entryIdx = slots[scan] - 1
        let ideal = mixInt64(keys[entryIdx]) & mask
        if (((scan - ideal) & mask) >= ((scan - hole) & mask)) {
            slots[hole] = slots[scan]
            slotOfPos[entryIdx] = hole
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

internal func int64RehashSlots(keys: Array<Int64>, count: Int64, newCap: Int64): (Array<Int64>, Array<Int64>) {
    let newSlots = Array<Int64>(newCap, repeat: 0)
    let newSlotOfPos = Array<Int64>(keys.size, repeat: 0)
    for (i in 0..count) {
        let idx = int64FindEmptySlot(newSlots, keys[i])
        newSlots[idx] = i + 1
        newSlotOfPos[i] = idx
    }
    (newSlots, newSlotOfPos)
}
