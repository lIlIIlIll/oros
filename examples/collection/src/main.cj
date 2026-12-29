package oros_collection_example

import oros.algorithm.{countBy, difference, distinct, groupBy, intersect, union}
import oros.collection.{
    BiMap, BitSet, BoundedDeque, Int64BiMap, Int64LinkedHashMap, Int64LinkedHashSet,
    Int64MultiMap, Int64MultiSet, Int64PriorityQueue, Int64Vector, LinkedHashMap, PriorityQueue, Vector
}
import std.collection.{ArrayList, ConcurrentModificationException}
import std.runtime.blackBox

private class IdentityKey <: Hashable & Equatable<IdentityKey> {
    let id: Int64
    let tag: String

    init(id: Int64, tag: String) {
        this.id = id
        this.tag = tag
    }

    public func hashCode(): Int64 { id.hashCode() }

    public operator func ==(other: IdentityKey): Bool { id == other.id }
}

private class ReentryProbe {
    var hook: ?() -> Unit = None
}

private class HookKey <: Hashable & Equatable<HookKey> {
    let id: Int64
    let probe: ReentryProbe

    init(id: Int64, probe: ReentryProbe) {
        this.id = id
        this.probe = probe
    }

    public func hashCode(): Int64 {
        if (let Some(fn) <- probe.hook) { fn() }
        id.hashCode()
    }

    public operator func ==(other: HookKey): Bool { id == other.id }
}

private func drainChunk(chunks: ArrayList<Array<Byte>>, chunkBytes: Int64): Unit {
    try {
        while (true) {
            chunks.add(Array<Byte>(chunkBytes, repeat: 1))
        }
    } catch (_: OutOfMemoryError) {}
}

private func fillChunkCount(chunks: ArrayList<Array<Byte>>, count: Int64, chunkBytes: Int64): Unit {
    var i: Int64 = 0
    while (i < count) {
        chunks.add(Array<Byte>(chunkBytes, repeat: 1))
        i++
    }
}

private func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

private func verifyBaselineFlow(): Unit {
    let map = LinkedHashMap<String, Int64>(2)
    require(map.put("b", 1).isNone(), "first b insert")
    require(map.put("a", 2).isNone(), "first a insert")
    require(map.put("b", 3) == Some(1), "overwrite b on full map")
    require(map.size == 2 && map.maxSize == 2 && !map.isEmpty, "full size invariant")
    require(map.keyAt(0) == "b" && map.valueAt(0) == 3, "overwrite preserves position 0")
    require(map.keyAt(1) == "a" && map.valueAt(1) == 2, "position 1 unchanged")

    try {
        let _ = map.put("c", 9)
        throw IllegalStateException("full map accepted third key")
    } catch (_: IllegalStateException) {}

    require(map.remove("b") == Some(3), "remove b")
    require(map.put("b", 4).isNone(), "reinsert b at tail")
    let keys = map.keys()
    let pairs = map.toArray()
    require(keys.size == 2 && keys[0] == "a" && keys[1] == "b", "reinsert key order")
    require(pairs.size == 2 && pairs[0][0] == "a" && pairs[0][1] == 2 &&
        pairs[1][0] == "b" && pairs[1][1] == 4, "reinsert pair order")
    keys[0] = "tampered"
    require(map.keyAt(0) == "a" && map.valueAt(1) == 4, "keys snapshot isolation")

    let it = map.iterator()
    var seen = 0
    for ((k, v) in it) {
        if (seen == 0) { require(k == "a" && v == 2, "iter 0") }
        if (seen == 1) { require(k == "b" && v == 4, "iter 1") }
        seen++
    }
    require(seen == 2 && it.next().isNone(), "iterator finished cleanly")
}

private func verifyIdentityOptionsAndReentry(): Unit {
    let optMap = LinkedHashMap<IdentityKey, Option<Int64>>(2)
    require(optMap.put(IdentityKey(1, "k1"), None).isNone(), "store None")
    require(optMap.contains(IdentityKey(1, "probe")), "contains stored None")
    require(optMap.get(IdentityKey(1, "probe")) == Some(None<Int64>), "get stored None")
    require(optMap.get(IdentityKey(9, "miss")).isNone(), "absent key")
    require(optMap.valueAt(0).isNone(), "valueAt stored None")
    require(optMap.put(IdentityKey(1, "k1-dup"), Some(7)) == Some(None<Int64>), "overwrite None")
    require(optMap.keyAt(0).tag == "k1", "equal-key overwrite preserves original key identity")
    require(optMap.remove(IdentityKey(1, "probe")) == Some(Some(7)), "remove Some")

    let zeroMap = LinkedHashMap<String, Int64>(0)
    require(zeroMap.isEmpty && zeroMap.maxSize == 0, "maxSize=0 allowed")
    try {
        let _ = zeroMap.put("x", 1)
        throw IllegalStateException("maxSize=0 accepted put")
    } catch (_: IllegalStateException) {}

    let reentrant = LinkedHashMap<HookKey, Int64>(4)
    let probe = ReentryProbe()
    let k1 = HookKey(1, probe)
    let _ = reentrant.put(k1, 10)
    let activeIt = reentrant.iterator()
    probe.hook = Some({ =>
        require(reentrant.size == 1 && reentrant.maxSize == 4 && !reentrant.isEmpty, "properties readable")
        try {
            let _ = activeIt.next()
            throw IllegalStateException("reentered active iterator inside put")
        } catch (_: IllegalStateException) {}
        try {
            let _ = reentrant.keyAt(-1)
            throw IllegalStateException("reentered keyAt(-1) inside put")
        } catch (_: IllegalStateException) {}
    })
    let _ = reentrant.put(HookKey(2, probe), 20)
    probe.hook = None
    try {
        let _ = activeIt.next()
        throw IllegalStateException("stale iterator did not throw CME")
    } catch (_: ConcurrentModificationException) {}
}

// A mixed pair exercises the generic index rather than the packed Int64 store.
private func executePutUnderPressure(
    map: LinkedHashMap<Int64, UInt64>,
    key: Int64,
    capped: Bool,
    step: String
): ?Error {
    let chunks = ArrayList<Array<Byte>>()
    if (capped) {
        // Keep exhaustion and its catch in a separate frame from the mutation at -O2.
        let drain = blackBox(drainChunk)
        if (step == "order") {
            drain(chunks, 200 * 1024)
            drain(chunks, 64 * 1024)
        } else {
            drain(chunks, 1024 * 1024)
            drain(chunks, 512 * 1024)
        }
    } else {
        let count = if (step == "order") { 92 } else { 81 }
        fillChunkCount(chunks, count, 64 * 1024)
    }
    let result: ?Error = try {
        let _ = map.put(key, UInt64(key * 10))
        None
    } catch (e: Error) {
        Some(e)
    }
    // Keep pressure live through the mutation even when size checks fold away.
    let _ = blackBox(chunks)
    result
}

private func executeClearUnderPressure(map: LinkedHashMap<Int64, UInt64>, capped: Bool): ?Error {
    let ballast = Array<Array<Byte>>(5, { _ => Array<Byte>(1024 * 1024, repeat: 1) })
    let chunks = ArrayList<Array<Byte>>()
    if (capped) {
        let drain = blackBox(drainChunk)
        drain(chunks, 64 * 1024)
        drain(chunks, 4096)
        drain(chunks, 1024)
        drain(chunks, 256)
    } else {
        fillChunkCount(chunks, 32, 64 * 1024)
    }
    let result: ?Error = try {
        map.clear()
        None
    } catch (e: Error) {
        Some(e)
    }
    let _ = blackBox(ballast)
    let _ = blackBox(chunks)
    result
}

private func verifyOomOutcome(mode: String, step: String): Unit {
    let capped = mode == "capped"
    // Test the row index and order array at separate growth boundaries.
    let targetCount = match (step) {
        case "clear" => 4999
        case "index" => 16384
        case _ => 19683
    }
    let map = LinkedHashMap<Int64, UInt64>(100000)
    var i: Int64 = 0
    while (i < targetCount) {
        let _ = map.put(i, UInt64(i * 10))
        i++
    }

    let beforeIt = map.iterator()
    let head = beforeIt.next().getOrThrow()
    require(head[0] == 0 && head[1] == 0, "iterator pre-step")

    let outcome = if (step == "clear") {
        executeClearUnderPressure(map, capped)
    } else if (step == "order" || step == "index") {
        executePutUnderPressure(map, targetCount, capped, step)
    } else {
        throw IllegalArgumentException("Unknown oom step ${step}")
    }

    if (let Some(err) <- outcome) {
        match (err) {
            case oomErr: OutOfMemoryError =>
                require(capped, "control mode step=${step} unexpectedly hit OOM")
                println("[collection] oom-refusal step=${step} error=OutOfMemoryError")
                let trace = oomErr.getStackTraceMessage()
                if (trace.size > 0) {
                    println("[collection] oom-trace step=${step}\n${trace}")
                }
            case other =>
                throw IllegalStateException("Expected OutOfMemoryError for ${step}, got different Error: ${other}")
        }
    } else {
        require(!capped, "capped OOM step=${step} unexpectedly succeeded")
        if (step == "clear") {
            require(map.isEmpty && map.size == 0, "control clear state")
        } else {
            require(map.size == targetCount + 1 && map.keyAt(targetCount) == targetCount, "control put state")
        }
        println("[collection] oom mode=${mode} step=${step} result=ok")
        return
    }

    require(map.size == targetCount, "OOM mutated map.size")
    require(map.keyAt(0) == 0 && map.valueAt(0) == 0, "OOM lost slot 0")
    require(map.keyAt(targetCount - 1) == targetCount - 1 &&
        map.valueAt(targetCount - 1) == UInt64((targetCount - 1) * 10), "OOM lost tail slot")
    if (step != "clear") {
        require(!map.contains(targetCount) && map.get(targetCount).isNone(), "OOM leaked failed key")
    }
    let snap = map.toArray()
    require(snap.size == targetCount && snap[targetCount - 1][0] == targetCount - 1, "OOM snapshot mismatch")

    // Pre-failure iterator must still be valid and yield key 1 next.
    let second = beforeIt.next().getOrThrow()
    require(second[0] == 1 && second[1] == 10, "OOM invalidated pre-existing iterator")

    // Recovery after freeing reserve: insert without hole, overwrite, remove, clear (proves accessState == 0).
    let freshKey = targetCount + 1
    require(map.put(freshKey, 777).isNone(), "recovery put failed")
    require(map.size == targetCount + 1 && map.keyAt(targetCount) == freshKey && map.valueAt(targetCount) == 777,
        "recovery put left a hole")
    require(map.put(0, 888) == Some(0) && map.valueAt(0) == 888, "recovery overwrite failed")
    require(map.remove(freshKey) == Some(777) && map.size == targetCount, "recovery remove failed")
    map.clear()
    require(map.isEmpty && map.size == 0, "recovery clear failed")
    require(map.put(1, 2).isNone() && map.keyAt(0) == 1 && map.valueAt(0) == 2, "reuse after clear failed")
    println("[collection] oom mode=${mode} step=${step} result=OutOfMemoryError")
}

private func verifyPackedPressure(capped: Bool): Unit {
    let map = LinkedHashMap<Int64, Int64>(16385)
    for (i in 0..16384) { let _ = map.put(i, i) }
    let it = map.iterator()
    let pairs = BiMap<Int64, Int64>(2)
    let _ = pairs.put(1, 2)
    let chunks = ArrayList<Array<Byte>>()
    if (capped) { drainChunk(chunks, 64 * 1024) }
    let refused = try {
        let _ = map.put(16384, 16384)
        false
    } catch (_: OutOfMemoryError) {
        true
    }
    // Replacing an existing packed binding must not grow either index.
    let replaced = pairs.put(1, 3)
    chunks.clear()
    require(replaced == Some(2) && pairs.getKey(3) == Some(1) && pairs.getKey(2).isNone(), "packed replacement")
    require(refused == capped, "packed growth pressure outcome")
    if (refused) {
        require(map.size == 16384 && !map.contains(16384) && it.next().isSome(), "packed growth atomicity")
        let _ = map.put(16384, 16384)
    }
    require(map.size == 16385 && map.keyAt(16384) == 16384, "packed growth recovery")
}

private func verifyGenericSurface(): Unit {
    let queue = PriorityQueue<Int64>.natural(3)
    let reverse = PriorityQueue<Int64>(3, { a, b => if (a > b) { -1 } else { 0 } })
    let vector = Vector<Int64>(3)
    for (x in [2, 1, 3]) {
        queue.push(x)
        reverse.push(x)
        vector.add(x)
    }
    require(queue.pop() == Some(1) && reverse.pop() == Some(3), "generic queue ordering")
    let words = PriorityQueue<String>.natural(4)
    for (word in ["z", "b", "a", "c"]) { words.push(word) }
    for (expected in ["a", "b", "c", "z"]) {
        require(words.pop() == Some(expected), "cross-package natural String ordering")
    }
    require(vector.removeIf { x => x == 1 } == 1 && vector.toArray() == [2, 3], "generic vector")
}

private func verifyD063Surface(): Unit {
    let bs = BitSet(256)
    let _ = bs.set(3)
    let _ = bs.set(130)
    let bsIt = bs.iterator()
    let _ = bs.clear(3)
    var bsCme = false
    try { let _ = bsIt.next() } catch (_: ConcurrentModificationException) { bsCme = true }
    require(bsCme && bs.nextSetBit(0) == Some(130), "BitSet D-063 smoke")

    let dq = BoundedDeque<Int64>(16)
    dq.pushBack(10)
    dq.pushFront(20)
    for (i in 0..8) { dq.pushBack(i) }
    require(dq.popFront() == Some(20) && dq.peekBack() == Some(7), "BoundedDeque D-063 smoke")

    let words: Array<String> = ["ab", "ac", "ba", "ab", "bb"]
    let g = groupBy(words, { s: String => s[0..1] })
    let c = countBy(words, { s: String => s[0..1] })
    require(g.size == 2 && g[0][0] == "a" && g[0][1].size == 3 && c[1][0] == "b" && c[1][1] == 2,
        "algorithm String overload smoke")
    require(groupBy(Array<String>(), { _ => throw IllegalStateException("must not call") }).size == 0,
        "algorithm empty groupBy")
    require(countBy(Array<String>(), { _ => throw IllegalStateException("must not call") }).size == 0,
        "algorithm empty countBy")
    let nums: Array<Int64> = [3, 1, 3, 2]
    let other: Array<Int64> = [2, 4]
    require(distinct(nums) == [3, 1, 2] && union(nums, other) == [3, 1, 2, 4] &&
        intersect(nums, other) == [2] && difference(nums, other) == [3, 1], "algorithm Int64 fast path")

    let v = Int64Vector(16)
    v.reserve(4)
    v.add(1); v.add(2); v.add(3)
    let _ = v.insertAll(1, [9])
    require(v.capacity == 4 && v.toArray() == [1, 9, 2, 3], "Int64Vector smoke")

    let m = Int64LinkedHashMap(16)
    let _ = m.put(2, 20); let _ = m.put(1, 10); let _ = m.put(2, 200)
    require(m.keyAt(0) == 2 && m.valueAt(0) == 200 && m.get(1) == Some(10), "Int64LinkedHashMap smoke")

    let s = Int64LinkedHashSet(16)
    let _ = s.add(5); let _ = s.add(3); let _ = s.add(5)
    require(s.elementAt(0) == 5 && s.toArray() == [5, 3], "Int64LinkedHashSet smoke")

    let pq = Int64PriorityQueue(16)
    pq.push(9); pq.push(2); pq.push(5)
    require(pq.pop() == Some(2) && pq.peek() == Some(5), "Int64PriorityQueue smoke")

    let mm = Int64MultiMap(32)
    for (i in 0..12) { mm.add(7, i) }
    require(mm.removeFirst(7) == Some(0) && mm.valueCount(7) == 11, "Int64MultiMap smoke")

    let ms = Int64MultiSet(16)
    let _ = ms.add(0, delta: 2)
    require(ms.count(0) == 2 && ms.remove(0, delta: 1) == 1, "Int64MultiSet smoke")

    let bm = Int64BiMap(16)
    let _ = bm.put(1, 100)
    require(bm.getKey(100) == Some(1) && bm.removeValue(100) == Some(1), "Int64BiMap smoke")

    let _ = BiMap<Int64, Int64>(1)
    println("[collection] d063=ok")
}

main(args: Array<String>): Int64 {
    if (args.size == 0) {
        verifyBaselineFlow()
        verifyIdentityOptionsAndReentry()
        verifyD063Surface()
        verifyGenericSurface()
        println("PASS collection")
        return 0
    }
    if (args.size == 3 && args[0] == "oom") {
        verifyOomOutcome(args[1], args[2])
        if (args[2] == "order") { verifyPackedPressure(args[1] == "capped") }
        println("PASS collection-oom-${args[1]}-${args[2]}")
        return 0
    }
    println("usage: main [oom <control|capped> <order|index|clear>]")
    2
}
