package oros.collection

// Clearing a live row must not allocate between moving the last bucket and repairing its index.
private let emptyStringBucket = Array<String>()

private const GroupFields: Int64 = 3
private const MetaLen: Int64 = 0
private const MetaPrev: Int64 = 1
private const MetaNext: Int64 = 2

internal class StringGroups {
    let index: StringIndex
    private let limit: Int64
    // Dense row indices change on swap-removal; links preserve insertion order.
    private var meta = Array<Int64>()
    private var buckets = Array<Array<String>>()
    private var expectedRow: Int64 = 0
    var head: Int64 = -1
    private var tail: Int64 = -1

    init(limit: Int64) {
        this.limit = limit
        index = StringIndex(limit)
    }

    func nextRow(row: Int64): Int64 { meta[(row * GroupFields) + MetaNext] }

    func keyOfRow(row: Int64): String { index.keys[row] }

    // Borrowed only for reads during traversal, never returned to the caller.
    func bucketOfRow(row: Int64): Array<String> {
        let list = buckets[row]
        let len = meta[row * GroupFields + MetaLen]
        if (len == list.size) { list } else { list[0..len] }
    }

    func count(key: String): Int64 {
        let row = index.find(key)
        if (row < 0) { 0 } else { meta[row * GroupFields + MetaLen] }
    }

    func get(key: String): Array<String> {
        let row = index.find(key)
        if (row < 0) { return Array<String>() }
        bucketOfRow(row).clone()
    }

    // Only the no-growth write is specialized. Allocation and publication stay out of line.
    @Frozen
    private func tryAppend<T>(row: Int64, value: String, _: T): Bool {
        let base = row * GroupFields
        let count = meta[base + MetaLen]
        let list = buckets[row]
        if (count == list.size) { return false }
        list[count] = value
        meta[base + MetaLen] = count + 1
        expectedRow = if (row + 1 == index.size) { 0 } else { row + 1 }
        true
    }

    // Repeated column-wise appends often revisit dense rows in order. The hint
    // can be stale after a move or a miss: verify the full key before writing.
    @Frozen
    func appendNext<T>(key: String, value: String, _: T): Bool {
        let row = expectedRow
        if (row >= index.size) { return false }
        let candidate = index.keys[row]
        if (candidate.size != key.size) { return false }
        if (key.size >= 8) {
            let diff = (key[0] ^ candidate[0]) | (key[1] ^ candidate[1]) | (key[2] ^ candidate[2]) |
                (key[3] ^ candidate[3]) | (key[4] ^ candidate[4]) | (key[5] ^ candidate[5]) |
                (key[6] ^ candidate[6]) | (key[7] ^ candidate[7])
            if (diff != 0u8) { return false }
            if (key.size == 8) { return tryAppend<Unit>(row, value, ()) }
        }
        candidate == key && tryAppend<Unit>(row, value, ())
    }

    func appendByKey(key: String, item: String): Unit {
        let hash = stringFingerprint(key)
        let row = index.find<Unit>(key, hash, ())
        if (row < 0) {
            insert(key, item, hash)
        } else if (!tryAppend<Unit>(row, item, ())) {
            growBucket(row, item)
        }
    }

    private func growBucket(row: Int64, value: String): Unit {
        let list = buckets[row]
        let nextList = Array<String>(int64ArrayGrowCap(list.size, limit), repeat: "")
        list.copyTo(nextList, 0, 0, list.size)
        nextList[list.size] = value
        buckets[row] = nextList
        meta[row * GroupFields + MetaLen] = list.size + 1
    }

    private func insert(key: String, value: String, hash: Int64): Unit {
        let list = Array<String>(min(limit, InlineValues), repeat: "")
        list[0] = value
        index.reserveRow()
        let row = index.size
        if (buckets.size == row) { grow() }
        let base = row * GroupFields
        meta[base + MetaLen] = 1
        link(tail, row)
        link(row, -1)
        buckets[row] = list
        index.append(key, hash)
    }

    private func grow(): Unit {
        let cap = index.keys.size
        if (cap > Int64.Max / GroupFields) { throw IllegalStateException("Group capacity exceeded") }
        let nextMeta = Array<Int64>(cap * GroupFields, repeat: -1)
        let nextBuckets = Array<Array<String>>(cap, repeat: emptyStringBucket)
        if (index.size > 0) {
            meta.copyTo(nextMeta, 0, 0, index.size * GroupFields)
            buckets.copyTo(nextBuckets, 0, 0, index.size)
        }
        meta = nextMeta
        buckets = nextBuckets
    }

    func removeFirst(key: String): ?String {
        let row = index.find(key)
        if (row < 0) { return None }
        let base = row * GroupFields
        let list = buckets[row]
        let first = list[0]
        let remaining = meta[base + MetaLen] - 1
        if (remaining == 0) {
            removeRow(row)
        } else {
            list.copyTo(list, 1, 0, remaining)
            list[remaining] = ""
            meta[base + MetaLen] = remaining
        }
        Some(first)
    }

    func removeAll(key: String): Array<String> {
        let row = index.find(key)
        if (row < 0) { return Array<String>() }
        // Transfer the detached buffer; no live group may retain it.
        let result = bucketOfRow(row)
        removeRow(row)
        result
    }

    private func link(previous: Int64, next: Int64): Unit {
        if (previous >= 0) { meta[previous * GroupFields + MetaNext] = next } else { head = next }
        if (next >= 0) { meta[next * GroupFields + MetaPrev] = previous } else { tail = previous }
    }

    private func removeRow(row: Int64): Unit {
        let last = index.size - 1
        let base = row * GroupFields
        link(meta[base + MetaPrev], meta[base + MetaNext])
        if (row != last) {
            // Read the moved row's links after unlinking: the two rows may be adjacent.
            let moved = last * GroupFields
            link(meta[moved + MetaPrev], row)
            link(row, meta[moved + MetaNext])
            meta[base + MetaLen] = meta[moved + MetaLen]
            buckets[row] = buckets[last]
        }
        buckets[last] = emptyStringBucket
        index.remove(row)
    }
}
