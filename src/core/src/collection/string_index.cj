package oros.collection

// The constructor selects exactly one store from the invariant type arguments.
internal enum KeyStorage<I, S, G> {
    | IntegerKeys(I)
    | StringKeys(S)
    | GenericKeys(G)

    @Frozen
    prop strings: S {
        get() {
            match (this) {
                case StringKeys(table) => table
                case _ => throw IllegalStateException("Expected string keys")
            }
        }
    }

    @Frozen
    prop integers: I {
        get() {
            match (this) {
                case IntegerKeys(table) => table
                case _ => throw IllegalStateException("Expected integer keys")
            }
        }
    }

    @Frozen
    prop general: G {
        get() {
            match (this) {
                case GenericKeys(table) => table
                case _ => throw IllegalStateException("Expected generic keys")
            }
        }
    }
}

// Big-endian prefix preserves UTF-8 byte order. A tie needs the original length
// and possibly the remaining bytes (including embedded zeros).
internal func stringPrefix(s: String): UInt64 {
    if (s.size >= 8) {
        return (UInt64(s[0]) << 56) | (UInt64(s[1]) << 48) | (UInt64(s[2]) << 40) | (UInt64(s[3]) << 32) |
            (UInt64(s[4]) << 24) | (UInt64(s[5]) << 16) | (UInt64(s[6]) << 8) | UInt64(s[7])
    }
    var result = 0u64
    for (i in 0..s.size) { result |= UInt64(s[i]) << UInt64(56 - i * 8) }
    result
}

// Odd multiplication modulo 2^64 and xor-shift are both invertible. For equal
// lengths up to eight this encodes the entire key. Longer keys always use == on a hash hit.
@OverflowWrapping
internal func stringFingerprint(s: String): Int64 {
    if (s.size > 8) { return s.hashCode() }
    let bits = stringPrefix(s) * 0x9e3779b97f4a7c15u64
    return Int64(bits ^ (bits >> 32))
}

// Dense rows share the integer index's probe sequence and backward-shift deletion.
internal class StringIndex {
    private let limit: Int64
    private var hashes = Array<Int64>()
    private var slots = Array<Int64>()
    var keys = Array<String>()
    var size: Int64 = 0

    init(limit: Int64) {
        this.limit = limit
    }

    func find(key: String): Int64 {
        if (size == 0) { return -1 }
        find(key, stringFingerprint(key))
    }

    func find(key: String, hash: Int64): Int64 { find<Unit>(key, hash, ()) }

    @Frozen
    func find<T>(key: String, hash: Int64, _: T): Int64 {
        if (size == 0) { return -1 }
        let mask = slots.size - 1
        var i = mixInt64(hash) & mask
        while (true) {
            let row = slots[i] - 1
            if (row < 0) { return -1 }
            if (hashes[row] == hash) {
                let stored = keys[row]
                if (stored.size == key.size && (key.size <= 8 || stored == key)) { return row }
            }
            i = (i + 1) & mask
        }
        -1
    }

    // Prepare every index and side array before publishing a new row. A failed
    // allocation can leave more capacity but never changes a live row or its index.
    func reserveRow(): Unit {
        if (size < keys.size) { return }
        let capacity = rowCapacity(size, limit)
        let (nextHashes, nextSlots) = resizedRowIndex(hashes, size, capacity)
        let nextKeys = Array<String>(capacity, repeat: "")
        if (size != 0) { keys.copyTo(nextKeys, 0, 0, size) }
        keys = nextKeys
        hashes = nextHashes
        slots = nextSlots
    }

    func append(key: String, hash: Int64): Unit {
        install(size, key, hash)
        size++
    }

    func replace(row: Int64, key: String, hash: Int64): Unit {
        eraseRowHash(slots, hashes, row)
        install(row, key, hash)
    }

    private func install(row: Int64, key: String, hash: Int64): Unit {
        let slot = int64FindEmptySlot(slots, hash)
        keys[row] = key
        hashes[row] = hash
        slots[slot] = row + 1
    }

    func remove(row: Int64): Unit {
        size--
        unlinkDenseRow(slots, hashes, row, size)
        if (row != size) { keys[row] = keys[size] }
        keys[size] = ""
    }
}
