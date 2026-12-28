package oros.collection

// When a dense index removes a row, the last row moves into its place. Keep its
// original insertion position and close only the removed row's gap.
internal func removeStringOrder(order: Array<Int64>, size: Int64, row: Int64): Unit {
    let last = size - 1
    let pos = int64FindInOrder(order, size, row)
    if (row != last) { order[int64FindInOrder(order, size, last)] = row }
    if (pos < last) { order.copyTo(order, pos + 1, pos, last - pos) }
}

internal class StringOrder {
    var index: StringIndex
    private let limit: Int64
    private var order = Array<Int64>()
    private var values = Array<String>()

    init(limit: Int64) {
        this.limit = limit
        index = StringIndex(limit)
    }

    func get(key: String): ?String {
        let row = index.find(key)
        if (row < 0) { None } else { Some(values[row]) }
    }

    func put(key: String, value: String): ?String {
        if (limit == 0) { throw IllegalStateException("LinkedHashMap has maxSize 0") }
        let hash = stringFingerprint(key)
        let row = index.find(key, hash)
        if (row >= 0) {
            let old = values[row]
            values[row] = value
            return Some(old)
        }
        if (index.size == limit) { throw IllegalStateException("LinkedHashMap has reached maxSize (${limit})") }
        index.reserveRow()
        if (order.size == index.size) { grow() }
        order[index.size] = index.size
        values[index.size] = value
        index.append(key, hash)
        None
    }

    private func grow(): Unit {
        let nextOrder = Array<Int64>(index.keys.size, repeat: 0)
        let nextValues = Array<String>(index.keys.size, repeat: "")
        if (index.size > 0) {
            order.copyTo(nextOrder, 0, 0, index.size)
            values.copyTo(nextValues, 0, 0, index.size)
        }
        order = nextOrder
        values = nextValues
    }

    func remove(key: String): ?String {
        let row = index.find(key)
        if (row < 0) { return None }
        let old = values[row]
        removeStringOrder(order, index.size, row)
        index.remove(row)
        values[row] = values[index.size]
        values[index.size] = ""
        Some(old)
    }

    func clear(): Unit {
        let fresh = StringIndex(limit)
        for (i in 0..index.size) { values[i] = "" }
        index = fresh
    }

    func pairAt(position: Int64): (String, String) {
        if (position < 0 || position >= index.size) {
            throw IndexOutOfBoundsException("Index ${position} out of bounds for size ${index.size}")
        }
        let row = order[position]
        (index.keys[row], values[row])
    }

    @When[test]
    prop capacity: Int64 { get() { order.size } }
}
