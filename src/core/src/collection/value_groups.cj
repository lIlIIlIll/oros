package oros.collection

// Plain integers share fixed-width rows until promotion. Reference-bearing values
// always own their bucket, including its spare slots, so removal releases aliases.
internal class ValueGroups<K, V> where K <: Hashable & Equatable<K> {
    let rows: KeyRows<K>
    private let limit: Int64
    private var values = Array<Array<V>>()
    // lengths[row] <= InlineValues selects the row slice for integer values.
    // Larger groups own a bucket; its descriptor table grows only on promotion.
    private var inline = Array<V>()
    var lengths = Array<Int64>()
    private var order = Array<Int64>()
    private let empty = Array<V>()
    private var hint: Int64 = 0

    @Frozen
    private prop useInline: Bool {
        get() {
            Array<V>() is Array<Int32> || Array<V>() is Array<UInt32> ||
            Array<V>() is Array<Int64> || Array<V>() is Array<UInt64>
        }
    }

    @Frozen
    init(limit: Int64) {
        this.limit = limit
        rows = KeyRows<K>(limit)
    }

    @Frozen
    prop size: Int64 { get() { rows.size } }

    func keyAt(i: Int64): K { rows.at(order[i]) }
    func valueAt(i: Int64): Array<V> { prefix(order[i]) }

    @Frozen
    private func prefix(row: Int64): Array<V> {
        let len = lengths[row]
        if (useInline && len <= InlineValues) {
            let offset = row * InlineValues
            return inline[offset..offset + len]
        }
        let bucket = values[row]
        if (len == bucket.size) { bucket } else { bucket[0..len] }
    }

    @Frozen
    func snapshot(row: Int64): Array<V> {
        // The fixed extent lets the compiler unroll a full row without exposing a view.
        if (useInline && lengths[row] == InlineValues) {
            let begin = row * InlineValues
            let data = inline
            return Array<V>(InlineValues, { i => data[begin + i] })
        }
        prefix(row).clone()
    }

    @Frozen
    func lookup(key: K): Int64 {
        // A nested read during equality can move the hint, not the selected row.
        let candidate = hint
        let row = if (rows.matches(candidate, key)) { candidate } else { rows.find(key, key.hashCode()) }
        if (row >= 0) { hint = if (row + 1 == rows.high) { 0 } else { row + 1 } }
        row
    }

    @Frozen
    func append(key: K, value: V): Unit {
        var row = hint
        if (!rows.matches(row, key)) {
            let hash = key.hashCode()
            row = rows.find(key, hash)
            if (row < 0) { return insert(key, value, hash, row) }
        }
        let used = lengths[row]
        if (useInline && used < InlineValues) {
            inline[row * InlineValues + used] = value
        } else if (useInline && used == InlineValues) {
            promote(row, value)
        } else {
            let bucket = values[row]
            if (used == bucket.size) { growBucket(row, value) } else { bucket[used] = value }
        }
        lengths[row] = used + 1
        hint = if (row + 1 == rows.high) { 0 } else { row + 1 }
    }

    @Frozen
    private func insert(key: K, value: V, hash: Int64, probe: Int64): Unit {
        let slot = rows.insertionSlot(hash, probe)
        let n = rows.size
        if (lengths.size == n) { prepare(value) }
        let bucket = if (useInline) { empty } else { Array<V>(min(limit, InlineValues), repeat: value) }
        let id = rows.appendOrdered(order, key, hash, slot)
        if (useInline) { inline[id * InlineValues] = value } else { values[id] = bucket }
        lengths[id] = 1
    }

    private func promote(row: Int64, value: V): Unit {
        let bucket = Array<V>(min(2 * InlineValues, limit), repeat: value)
        inline.copyTo(bucket, row * InlineValues, 0, InlineValues)
        if (row >= values.size) {
            let next = Array<Array<V>>(lengths.size, repeat: empty)
            if (values.size > 0) { values.copyTo(next, 0, 0, values.size) }
            values = next
        }
        values[row] = bucket
    }

    @Frozen
    func removeFirst(row: Int64): V {
        let first = prefix(row)[0]
        let remaining = lengths[row] - 1
        if (remaining == 0) {
            removeGroup(row)
            return first
        }
        if (useInline && remaining < InlineValues) {
            let offset = row * InlineValues
            let data = inline
            for (i in 0..remaining) { data[offset + i] = data[offset + i + 1] }
        } else if (useInline && remaining == InlineValues) {
            values[row].copyTo(inline, 1, row * InlineValues, remaining)
            values[row] = empty
        } else {
            let bucket = values[row]
            if (bucket.size > InlineValues && remaining <= (bucket.size >> 2)) {
                let next = Array<V>(bucket.size >> 1, repeat: bucket[1])
                bucket.copyTo(next, 1, 0, remaining)
                values[row] = next
            } else {
                bucket.copyTo(bucket, 1, 0, remaining)
                if (!useInline) {
                    for (i in remaining..bucket.size) { bucket[i] = bucket[0] }
                }
            }
        }
        lengths[row] = remaining
        first
    }

    @Frozen
    func detach(row: Int64): Array<V> {
        // A partial reference bucket would keep spare-slot aliases alive behind the returned slice.
        let len = lengths[row]
        let needsCopy = if (useInline) { len <= InlineValues } else { len < values[row].size }
        let result = if (needsCopy) { snapshot(row) } else { prefix(row) }
        removeGroup(row)
        result
    }

    private func growBucket(row: Int64, value: V): Unit {
        let bucket = values[row]
        let next = Array<V>(int64ArrayGrowCap(bucket.size, limit), repeat: value)
        bucket.copyTo(next, 0, 0, bucket.size)
        values[row] = next
    }

    func keys(): Array<K> { Array<K>(size, { i => keyAt(i) }) }

    // Reserve side arrays before modifying the index. Growth can only occur
    // while all allocated key rows are live.
    @Frozen
    private func prepare(value: V): Unit {
        let cap = rows.keys.size
        if (useInline && cap > Int64.Max / InlineValues) { throw IllegalStateException("Group capacity exceeded") }
        let nextLengths = Array<Int64>(cap, repeat: 0)
        let nextOrder = Array<Int64>(cap, repeat: 0)
        if (size > 0) {
            lengths.copyTo(nextLengths, 0, 0, size)
            order.copyTo(nextOrder, 0, 0, size)
        }
        if (useInline) {
            let next = Array<V>(cap * InlineValues, repeat: value)
            if (inline.size != 0) { inline.copyTo(next, 0, 0, inline.size) }
            inline = next
        } else {
            let next = Array<Array<V>>(cap, repeat: empty)
            if (size > 0) { values.copyTo(next, 0, 0, size) }
            values = next
        }
        lengths = nextLengths
        order = nextOrder
    }

    @Frozen
    private func removeGroup(row: Int64): Unit {
        rows.removeOrdered(order, row)
        if (row < values.size) { values[row] = empty }
    }
}
