package oros.collection

// Both indexes use the same dense row number. Prepare both allocations before
// inserting, and swap the same last row into the gap on either removal path.
internal class StringBindings {
    private let limit: Int64
    let forward: StringIndex
    let reverse: StringIndex

    init(limit: Int64) {
        this.limit = limit
        forward = StringIndex(limit)
        reverse = StringIndex(limit)
    }

    func get(key: String): ?String {
        let row = forward.find(key)
        if (row < 0) { None } else { Some(reverse.keys[row]) }
    }

    func getKey(value: String): ?String {
        let row = reverse.find(value)
        if (row < 0) { None } else { Some(forward.keys[row]) }
    }

    func put(key: String, value: String): ?String {
        let keyHash = stringFingerprint(key)
        let row = forward.find(key, keyHash)
        if (row < 0 && forward.size == limit) {
            throw IllegalStateException("BiMap has reached maxSize (${limit})")
        }
        let valueHash = stringFingerprint(value)
        let other = reverse.find(value, valueHash)
        if (other >= 0) {
            if (other != row) { throw IllegalStateException("BiMap value is already bound to another key") }
            return Some(reverse.keys[row])
        }
        if (row >= 0) {
            let old = reverse.keys[row]
            reverse.replace(row, value, valueHash)
            return Some(old)
        }
        forward.reserveRow()
        reverse.reserveRow()
        forward.append(key, keyHash)
        reverse.append(value, valueHash)
        None
    }

    func remove(row: Int64): Unit {
        forward.remove(row)
        reverse.remove(row)
    }
}
