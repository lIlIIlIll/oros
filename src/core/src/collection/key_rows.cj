package oros.collection

// Rebuild only from cached hashes. This is called when all physical rows are live,
// including a table whose ordered IDs have been reused after removals.
internal func resizedRowIndex(hashes: Array<Int64>, size: Int64, capacity: Int64): (Array<Int64>, Array<Int64>) {
    var n = int64InitialHashCap(capacity)
    while (int64GrowThreshold(n) < capacity) { n = int64NextSlotsCap(n) }
    let slots = Array<Int64>(n, repeat: 0)
    let next = Array<Int64>(capacity, repeat: 0)
    if (size != 0) { hashes.copyTo(next, 0, 0, size) }
    for (row in 0..size) {
        slots[int64FindEmptySlot(slots, next[row])] = row + 1
    }
    (next, slots)
}

internal func rowCapacity(size: Int64, limit: Int64): Int64 {
    if (size == 128) { min(limit, 512) } else { int64EntryCapacity(size, limit) }
}

internal func slotForRow(slots: Array<Int64>, hash: Int64, row: Int64): Int64 {
    let mask = slots.size - 1
    var slot = mixInt64(hash) & mask
    while (slots[slot] != row + 1) { slot = (slot + 1) & mask }
    slot
}

internal func eraseRowHash(slots: Array<Int64>, hashes: Array<Int64>, row: Int64): Unit {
    // A zero-length view omits position tracking without allocating during removal.
    int64BackwardShiftDelete(slots, hashes, slots[0..0], slotForRow(slots, hashes[row], row))
}

internal func unlinkDenseRow(slots: Array<Int64>, hashes: Array<Int64>, row: Int64, last: Int64): Unit {
    eraseRowHash(slots, hashes, row)
    if (row != last) {
        let slot = slotForRow(slots, hashes[last], last)
        hashes[row] = hashes[last]
        slots[slot] = row + 1
    }
}

// A zero slot is vacant, otherwise the slot stores a one-based row ID. K can itself
// be an Option. Only the key owner invokes hashCode/== under its callback guard.
internal class KeyRows<K> where K <: Hashable & Equatable<K> {
    let limit: Int64
    var keys = Array<Option<K>>()
    var hashes = Array<Int64>()
    var slots = Array<Int64>()
    var size: Int64 = 0
    // For insertion-ordered stores, [size, high) in the order array is the free stack.
    var high: Int64 = 0
    // Reusing a lower row ID can break the order. Deletion alone never does.
    private var ascending = true

    @Frozen
    init(limit: Int64) { this.limit = limit }

    // A sequential hint may point past the last row or to a recycled slot.
    @Frozen
    func matches(row: Int64, key: K): Bool {
        if (row < keys.size && let Some(existing) <- keys[row]) { return existing == key }
        false
    }

    // Negative results encode the vacant slot as -slot-1. Growth invalidates that hint.
    @Frozen
    func find(key: K, hash: Int64): Int64 {
        let table = slots
        if (table.size == 0) { return -1 }
        let mask = table.size - 1
        var i = mixInt64(hash) & mask
        while (true) {
            let row = table[i] - 1
            if (row < 0) { return -(i + 1) }
            if (hashes[row] == hash) {
                if (let Some(existing) <- keys[row] && existing == key) { return row }
            }
            i = (i + 1) & mask
        }
        -1
    }

    @Frozen
    func at(row: Int64): K {
        match (keys[row]) {
            case Some(value) => value
            case None => throw IllegalStateException("Missing live key")
        }
    }

    @Frozen
    func grow(): Unit {
        let capacity = rowCapacity(size, limit)
        let (nextHashes, nextSlots) = resizedRowIndex(hashes, size, capacity)
        let nextKeys = Array<Option<K>>(capacity, repeat: None)
        if (size != 0) { keys.copyTo(nextKeys, 0, 0, size) }
        keys = nextKeys
        hashes = nextHashes
        slots = nextSlots
    }

    // Reuse the vacancy only while its slot array is unchanged.
    @Frozen
    func insertionSlot(hash: Int64, probe: Int64): Int64 {
        if (size < keys.size) { return -probe - 1 }
        grow()
        return int64FindEmptySlot(slots, hash)
    }

    // The order suffix is a free stack. All allocations and callbacks must finish first.
    @Frozen
    func appendOrdered(order: Array<Int64>, key: K, hash: Int64, slot: Int64): Int64 {
        let row = if (size == high) { size } else { order[size] }
        install(row, key, hash, slot)
        order[size] = row
        if (size == high) {
            high++
        } else if (size != 0 && row < order[size - 1]) {
            ascending = false
        }
        size++
        row
    }

    @Frozen
    func removeOrdered(order: Array<Int64>, row: Int64): Unit {
        eraseRowHash(slots, hashes, row)
        size--
        recycleRow(order, size, row, ascending)
        keys[row] = None
    }

    @Frozen
    private func install(row: Int64, key: K, hash: Int64, slot: Int64): Unit {
        keys[row] = Some(key)
        hashes[row] = hash
        slots[slot] = row + 1
    }

    @Frozen
    func append(key: K, hash: Int64, slot: Int64): Unit {
        install(size, key, hash, slot)
        size++
    }

    @Frozen
    func replace(row: Int64, key: K, hash: Int64): Unit {
        eraseRowHash(slots, hashes, row)
        install(row, key, hash, int64FindEmptySlot(slots, hash))
    }

    @Frozen
    func remove(row: Int64): Unit {
        let last = size - 1
        unlinkDenseRow(slots, hashes, row, last)
        if (row != last) { keys[row] = keys[last] }
        keys[last] = None
        size = last
    }
}

// Skip repeated small copies, but keep large retained order arrays on 1.5x growth.
internal func growRowOrder(order: Array<Int64>, limit: Int64): Array<Int64> {
    let size = order.size
    let capacity = if (size <= 4 || size >= 512) {
        nextOrderCapacity(size, limit)
    } else if (size < 16) {
        min(16, limit)
    } else {
        rowCapacity(size, limit)
    }
    let next = Array<Int64>(capacity, repeat: 0)
    if (size != 0) { order.copyTo(next, 0, 0, size) }
    next
}

private func sortedRow(order: Array<Int64>, size: Int64, row: Int64): Int64 {
    // The hash lookup already established membership in the live prefix.
    var lo: Int64 = 0
    var hi = size
    while (lo < hi) {
        let mid = lo + ((hi - lo) >> 1)
        let id = order[mid]
        if (id == row) { return mid }
        if (id < row) { lo = mid + 1 } else { hi = mid }
    }
    throw IllegalStateException("Missing ordered row")
}

private func recycleRow(order: Array<Int64>, newSize: Int64, row: Int64, ascending: Bool): Unit {
    let pos = if (ascending) {
        sortedRow(order, newSize + 1, row)
    } else {
        int64FindInOrder(order, newSize + 1, row)
    }
    if (pos < newSize) { order.copyTo(order, pos + 1, pos, newSize - pos) }
    order[newSize] = row
}
