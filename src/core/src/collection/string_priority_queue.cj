package oros.collection

// Prefixes need not be monotone under the supplied comparator. This search
// produces only a candidate gap in [0, count], never an ordering decision.
internal func prefixPosition(keys: Array<UInt64>, count: Int64, rank: UInt64): Int64 {
    var lo: Int64 = 0
    var hi = count
    while (lo < hi) {
        let mid = lo + ((hi - lo) >> 1)
        let right = keys[mid] > rank
        lo = if (right) { mid + 1 } else { lo }
        hi = if (right) { hi } else { mid }
    }
    lo
}

// In descending storage, a higher-priority predecessor rules out the entire
// suffix; a lower-priority successor rules out the prefix. Otherwise the gap
// is valid by transitivity of the comparator's strict weak order.
internal func checkedPosition(items: Array<String>, count: Int64, guess: Int64, value: String,
    compare: (String, String) -> Int64): Int64 {
    var lo = guess
    var hi = guess
    if (guess > 0 && compare(items[guess - 1], value) < 0) {
        lo = 0
        hi = guess - 1
    } else if (guess < count && compare(value, items[guess]) < 0) {
        lo = guess + 1
        hi = count
    }
    while (lo < hi) {
        let mid = lo + ((hi - lo) >> 1)
        if (compare(value, items[mid]) < 0) { lo = mid + 1 } else { hi = mid }
    }
    lo
}

// Compare cached UTF-8 prefixes for natural order only. Equal prefixes, including
// zero-padded short strings, always fall back to the full string comparison.
internal class StringPriorityQueue {
    private let limit: Int64
    private var heap = Array<String>()
    private var prefixes = Array<UInt64>()
    private var count: Int64 = 0

    init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("PriorityQueue maxSize must not be negative")
        }
        this.limit = maxSize
    }

    prop size: Int64 {
        get() { count }
    }

    prop maxSize: Int64 {
        get() { limit }
    }

    @When[test]
    prop capacityForTest: Int64 {
        get() { heap.size }
    }

    func peek(): Option<String> {
        if (count == 0) {
            return None
        }
        Some(heap[0])
    }

    func push(value: String): Unit {
        if (count == limit) {
            throw IllegalStateException("PriorityQueue has reached maxSize (${limit})")
        }
        if (count == heap.size) {
            let next = Array<String>(nextOrderCapacity(heap.size, limit), repeat: "")
            let keys = Array<UInt64>(next.size, repeat: 0u64)
            if (count > 0) {
                prefixes.copyTo(keys, 0, 0, count)
                heap.copyTo(next, 0, 0, count)
            }
            prefixes = keys
            heap = next
        }
        let slots = heap
        let keys = prefixes
        let rank = stringPrefix(value)
        var pos = count
        while (pos > 0) {
            let parent = (pos - 1) >> 1
            let parentKey = keys[parent]
            if (rank < parentKey || (rank == parentKey && value < slots[parent])) {
                slots[pos] = slots[parent]
                keys[pos] = parentKey
                pos = parent
            } else {
                break
            }
        }
        slots[pos] = value
        keys[pos] = rank
        count++
    }

    // Floyd's sift-down: one child comparison per level to leaf, then sift last back up.
    func pop(): Option<String> {
        if (count == 0) {
            return None
        }
        let slots = heap
        let keys = prefixes
        let top = slots[0]
        let newCount = count - 1
        if (newCount > 0) {
            let last = slots[newCount]
            let rank = keys[newCount]
            slots[newCount] = ""
            let half = newCount >> 1
            var pos: Int64 = 0
            while (pos < half) {
                let left = (pos << 1) + 1
                let right = left + 1
                let takeRight = right < newCount && (keys[right] < keys[left] ||
                    (keys[right] == keys[left] && slots[right] < slots[left]))
                let best = if (takeRight) { right } else { left }
                slots[pos] = slots[best]
                keys[pos] = keys[best]
                pos = best
            }
            while (pos > 0) {
                let parent = (pos - 1) >> 1
                let parentKey = keys[parent]
                if (rank < parentKey || (rank == parentKey && last < slots[parent])) {
                    slots[pos] = slots[parent]
                    keys[pos] = parentKey
                    pos = parent
                } else {
                    break
                }
            }
            slots[pos] = last
            keys[pos] = rank
        } else {
            slots[0] = ""
        }
        count = newCount
        Some(top)
    }

    func clear(): Unit {
        if (count == 0) {
            return
        }
        for (i in 0..count) {
            heap[i] = ""
        }
        count = 0
    }

    func toArray(): Array<String> { heap.clone(0..count) }

    func readUnchecked(index: Int64): String {
        heap[index]
    }
}
