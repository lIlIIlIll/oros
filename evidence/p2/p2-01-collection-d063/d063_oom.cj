import std.collection.ArrayList
import std.env.getCommandLine
import std.runtime.gc
import oros.collection.{
    BitSet, BoundedDeque,
    Int64Vector, Int64LinkedHashMap, Int64LinkedHashSet,
    Int64PriorityQueue, Int64MultiMap, Int64MultiSet, Int64BiMap
}

private func drainChunk(chunks: ArrayList<Array<Byte>>, size: Int64): Unit {
    try {
        while (true) {
            chunks.add(Array<Byte>(size, repeat: 1u8))
        }
    } catch (_: OutOfMemoryError) {}
}

private func fillHeap(capped: Bool, slack: Int64): ArrayList<Array<Byte>> {
    let chunks = ArrayList<Array<Byte>>()
    if (capped) {
        drainChunk(chunks, 64 * 1024)
        drainChunk(chunks, 4096)
        var i: Int64 = 0
        while (i < slack && !chunks.isEmpty()) {
            let _ = chunks.remove(at: chunks.size - 1)
            i++
        }
    }
    chunks
}

private func tryOp(capped: Bool, slack: Int64, op: () -> Unit): Bool {
    let chunks = fillHeap(capped, slack)
    let hit = try {
        op()
        false
    } catch (_: OutOfMemoryError) {
        true
    }
    if (chunks.size < 0) { return false }
    hit
}

private func runBitSet(kind: String, capped: Bool): Unit {
    let bigLimit: Int64 = 20_000_000
    let bs = BitSet(bigLimit)
    let _ = bs.set(3)
    let other = BitSet(bigLimit)
    if (kind == "unionWith" || kind == "xorWith") {
        let _ = other.set(bigLimit - 1)
    }
    let hitOom = tryOp(capped, 0) {
        if (kind == "set") { let _ = bs.set(bigLimit - 1) }
        else if (kind == "unionWith") { let _ = bs.unionWith(other) }
        else { let _ = bs.xorWith(other) }
    }
    gc(heavy: true)
    if (capped && !hitOom) { throw Exception("expected OOM for bitset-${kind}") }
    if (!capped && hitOom) { throw Exception("unexpected OOM in control bitset-${kind}") }
    if (!bs.test(3) || bs.cardinality != (if (hitOom) { 1 } else { 2 })) {
        throw Exception("state corrupted bitset-${kind}")
    }
    if (hitOom) {
        let _ = bs.set(5)
        if (!bs.test(5) || bs.cardinality != 2) { throw Exception("retry corrupted bitset-${kind}") }
    }
    println("PASS oom-${if (capped) { "capped" } else { "control" }}-bitset-${kind} oom=${hitOom}")
}

private func runDeque(capped: Bool): Unit {
    let dq = BoundedDeque<Int64>(500_000)
    for (i in 0..4) { dq.pushBack(i) }
    let hitOom = tryOp(capped, 0) {
        for (i in 4..500_000) { dq.pushBack(i) }
    }
    gc(heavy: true)
    let savedSize = dq.size
    if (capped && !hitOom) { throw Exception("expected OOM for deque") }
    if (!capped && hitOom) { throw Exception("unexpected OOM in control deque") }
    if (dq.peekFront() != Some(0)) { throw Exception("deque corrupted front") }
    if (hitOom) {
        dq.pushFront(-1)
        if (dq.size != savedSize + 1 || dq.peekFront() != Some(-1)) { throw Exception("deque retry corrupted") }
    }
    println("PASS oom-${if (capped) { "capped" } else { "control" }}-deque oom=${hitOom} size=${savedSize}")
}

private func runInt64Vec(capped: Bool): Unit {
    let v = Int64Vector(1_000_000)
    v.add(10); v.add(20)
    let hitOom = tryOp(capped, 0) {
        v.reserve(999_000)
    }
    gc(heavy: true)
    if (capped && !hitOom) { throw Exception("expected OOM for i64-vec") }
    if (!capped && hitOom) { throw Exception("unexpected OOM in control i64-vec") }
    if (hitOom && (v.size != 2 || v[0] != 10 || v[1] != 20)) { throw Exception("i64-vec corrupted") }
    v.add(30)
    if (v[v.size - 1] != 30) { throw Exception("i64-vec retry failed") }
    println("PASS oom-${if (capped) { "capped" } else { "control" }}-i64-vec oom=${hitOom}")
}

private func runInt64Lhm(capped: Bool): Unit {
    let m = Int64LinkedHashMap(500_000)
    for (i in 0..16384) { let _ = m.put(i, i * 10) }
    // Small slack so growth inside put (order / keysArr / slots) hits OOM deterministically.
    let hitOom = tryOp(capped, 0) {
        var nextKey: Int64 = 16384
        while (nextKey < 500_000) {
            let _ = m.put(nextKey, nextKey * 10)
            nextKey++
        }
    }
    gc(heavy: true)
    let preSize = m.size
    if (capped && !hitOom) { throw Exception("expected OOM for i64-lhm") }
    if (!capped && hitOom) { throw Exception("unexpected OOM in control i64-lhm") }
    if (m.keyAt(0) != 0 || m.valueAt(preSize - 1) != (preSize - 1) * 10) { throw Exception("i64-lhm corrupted") }
    if (hitOom) {
        for (j in 0..64) {
            let k = preSize + j
            let _ = m.put(k, k * 10)
            if (m.get(k) != Some(k * 10) || m.keyAt(m.size - 1) != k) {
                throw Exception("i64-lhm retry mismatch")
            }
        }
    }
    println("PASS oom-${if (capped) { "capped" } else { "control" }}-i64-lhm oom=${hitOom} size=${preSize}")
}

private func runInt64Lhs(capped: Bool): Unit {
    let s = Int64LinkedHashSet(500_000)
    for (i in 0..16384) { let _ = s.add(i) }
    let hitOom = tryOp(capped, 0) {
        var nextVal: Int64 = 16384
        while (nextVal < 500_000) {
            let _ = s.add(nextVal)
            nextVal++
        }
    }
    gc(heavy: true)
    let preSize = s.size
    if (capped && !hitOom) { throw Exception("expected OOM for i64-lhs") }
    if (!capped && hitOom) { throw Exception("unexpected OOM in control i64-lhs") }
    if (s.elementAt(0) != 0 || s.elementAt(preSize - 1) != preSize - 1) { throw Exception("i64-lhs corrupted") }
    if (hitOom) {
        for (j in 0..64) {
            let v = preSize + j
            if (!s.add(v) || !s.contains(v) || s.elementAt(s.size - 1) != v) {
                throw Exception("i64-lhs retry mismatch")
            }
        }
    }
    println("PASS oom-${if (capped) { "capped" } else { "control" }}-i64-lhs oom=${hitOom} size=${preSize}")
}

private func runInt64Pq(capped: Bool): Unit {
    let pq = Int64PriorityQueue(500_000)
    for (i in 0..16384) { pq.push(100000 - i) }
    let hitOom = tryOp(capped, 0) {
        var n: Int64 = 16384
        while (n < 500_000) {
            pq.push(1000000 - n)
            n++
        }
    }
    gc(heavy: true)
    let preSize = pq.size
    if (capped && !hitOom) { throw Exception("expected OOM for i64-pq") }
    if (!capped && hitOom) { throw Exception("unexpected OOM in control i64-pq") }
    if (hitOom) {
        pq.push(Int64.Min)
        if (pq.size != preSize + 1 || pq.pop() != Some(Int64.Min)) { throw Exception("i64-pq retry corrupted") }
    }
    println("PASS oom-${if (capped) { "capped" } else { "control" }}-i64-pq oom=${hitOom} size=${preSize}")
}

private func runInt64Mm(capped: Bool): Unit {
    let mm = Int64MultiMap(200_000)
    for (i in 0..8192) { mm.add(i, i * 3) }
    let hitOom = tryOp(capped, 0) {
        var n: Int64 = 8192
        while (n < 200_000) {
            mm.add(n, n * 3)
            n++
        }
    }
    gc(heavy: true)
    let preKeys = mm.keyCount
    if (capped && !hitOom) { throw Exception("expected OOM for i64-mm") }
    if (!capped && hitOom) { throw Exception("unexpected OOM in control i64-mm") }
    if (hitOom) {
        for (j in 0..64) {
            let k = preKeys + j
            mm.add(k, k * 3)
            if (mm.get(k) != [k * 3]) { throw Exception("i64-mm retry mismatch") }
        }
    }
    println("PASS oom-${if (capped) { "capped" } else { "control" }}-i64-mm oom=${hitOom} keys=${preKeys}")
}

private func runInt64Ms(capped: Bool): Unit {
    let ms = Int64MultiSet(500_000)
    for (i in 0..16384) { let _ = ms.add(i, delta: 2) }
    let hitOom = tryOp(capped, 0) {
        var n: Int64 = 16384
        while (n < 500_000) {
            let _ = ms.add(n)
            n++
        }
    }
    gc(heavy: true)
    let preDistinct = ms.distinctSize
    let preTotal = ms.totalCount
    if (capped && !hitOom) { throw Exception("expected OOM for i64-ms") }
    if (!capped && hitOom) { throw Exception("unexpected OOM in control i64-ms") }
    if (hitOom) {
        for (j in 0..64) {
            let k = preDistinct + j
            if (ms.add(k) != 1 || ms.count(k) != 1) { throw Exception("i64-ms retry mismatch") }
        }
        if (ms.totalCount != preTotal + 64) { throw Exception("i64-ms total mismatch") }
    }
    println("PASS oom-${if (capped) { "capped" } else { "control" }}-i64-ms oom=${hitOom} distinct=${preDistinct}")
}

private func runInt64Bm(capped: Bool): Unit {
    let bm = Int64BiMap(500_000)
    for (i in 0..16384) { let _ = bm.put(i, i + 1_000_000) }
    let hitOom = tryOp(capped, 0) {
        var n: Int64 = 16384
        while (n < 500_000) {
            let _ = bm.put(n, n + 1_000_000)
            n++
        }
    }
    gc(heavy: true)
    let preSize = bm.size
    if (capped && !hitOom) { throw Exception("expected OOM for i64-bm") }
    if (!capped && hitOom) { throw Exception("unexpected OOM in control i64-bm") }
    for (i in 0..preSize) {
        if (i < 32 || i >= preSize - 32 || (i & 1023) == 0) {
            if (bm.get(i) != Some(i + 1_000_000) || bm.getKey(i + 1_000_000) != Some(i)) {
                throw Exception("i64-bm bijection split at ${i}")
            }
        }
    }
    if (hitOom) {
        for (j in 0..64) {
            let k = preSize + j
            let _ = bm.put(k, k + 1_000_000)
            if (bm.get(k) != Some(k + 1_000_000) || bm.getKey(k + 1_000_000) != Some(k)) {
                throw Exception("i64-bm retry bijection split")
            }
        }
    }
    println("PASS oom-${if (capped) { "capped" } else { "control" }}-i64-bm oom=${hitOom} size=${preSize}")
}

main() {
    let args = getCommandLine()
    let mode = args[1]
    let capped = args[2] == "capped"
    if (mode == "bitset-set") { runBitSet("set", capped) }
    else if (mode == "bitset-unionWith") { runBitSet("unionWith", capped) }
    else if (mode == "bitset-xorWith") { runBitSet("xorWith", capped) }
    else if (mode == "deque") { runDeque(capped) }
    else if (mode == "i64-vec") { runInt64Vec(capped) }
    else if (mode == "i64-lhm") { runInt64Lhm(capped) }
    else if (mode == "i64-lhs") { runInt64Lhs(capped) }
    else if (mode == "i64-pq") { runInt64Pq(capped) }
    else if (mode == "i64-mm") { runInt64Mm(capped) }
    else if (mode == "i64-ms") { runInt64Ms(capped) }
    else if (mode == "i64-bm") { runInt64Bm(capped) }
    else { throw Exception("unknown mode ${mode}") }
}
