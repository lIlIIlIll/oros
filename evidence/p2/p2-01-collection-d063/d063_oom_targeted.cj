import std.collection.ArrayList
import std.env.getCommandLine
import std.runtime.gc
import oros.collection.{
    Int64LinkedHashMap, Int64LinkedHashSet, Int64MultiMap, Int64BiMap
}

private func drainChunk(chunks: ArrayList<Array<Byte>>, size: Int64): Unit {
    try {
        while (true) {
            chunks.add(Array<Byte>(size, repeat: 1u8))
        }
    } catch (_: OutOfMemoryError) {}
}

private func dropChunks(chunks: ArrayList<Array<Byte>>, count: Int64): Int64 {
    var i: Int64 = 0
    while (i < count && !chunks.isEmpty()) {
        let _ = chunks.remove(at: chunks.size - 1)
        i++
    }
    i
}

private func canaryFits(count: Int64, arrLen: Int64): Bool {
    let held = Array<Option<Array<Int64>>>(count, repeat: None)
    let ok = try {
        var i: Int64 = 0
        while (i < count) {
            held[i] = Some(Array<Int64>(arrLen, repeat: 1))
            i++
        }
        true
    } catch (_: OutOfMemoryError) {
        false
    }
    for (i in 0..count) { held[i] = None }
    ok
}

private func checkCanary(fitCount: Int64, failCount: Int64, arrLen: Int64): Bool {
    let fit = canaryFits(fitCount, arrLen)
    gc(heavy: true)
    if (!fit) { return false }
    let fail = !canaryFits(failCount, arrLen)
    gc(heavy: true)
    fail
}

private func calibrateBallast(fitCount: Int64, failCount: Int64, arrLen: Int64): (ArrayList<Array<Byte>>, Int64) {
    let chunks = ArrayList<Array<Byte>>()
    drainChunk(chunks, 64 * 1024)
    // Reserve ~128 KB baseline margin so GC/runtime/exception frames stay allocatable during probing.
    var dropped = dropChunks(chunks, 2)
    gc(heavy: true)
    while (!chunks.isEmpty() && dropped < 512) {
        if (checkCanary(fitCount, failCount, arrLen)) {
            return (chunks, dropped)
        }
        dropped += dropChunks(chunks, 1)
        gc(heavy: true)
    }
    throw Exception("failed to calibrate ballast for fit=${fitCount} fail=${failCount} arrLen=${arrLen} dropped=${dropped}")
}

private func tryOp(op: () -> Unit): Bool {
    try {
        op()
        false
    } catch (_: OutOfMemoryError) {
        true
    }
}

private func verifyLhmAll(m: Int64LinkedHashMap, count: Int64): Unit {
    if (m.size != count) { throw Exception("lhm size mismatch: ${m.size} != ${count}") }
    for (i in 0..count) {
        if (m.get(i) != Some(i * 10) || m.keyAt(i) != i || m.valueAt(i) != i * 10) {
            throw Exception("lhm corrupted at ${i}")
        }
    }
}

private func verifyLhsAll(s: Int64LinkedHashSet, count: Int64): Unit {
    if (s.size != count) { throw Exception("lhs size mismatch: ${s.size} != ${count}") }
    for (i in 0..count) {
        if (!s.contains(i) || s.elementAt(i) != i) {
            throw Exception("lhs corrupted at ${i}")
        }
    }
}

private func verifyMmAll(mm: Int64MultiMap, count: Int64): Unit {
    if (mm.size != count || mm.keyCount != count) {
        throw Exception("mm size mismatch: size=${mm.size} keys=${mm.keyCount} expected=${count}")
    }
    for (i in 0..count) {
        if (mm.get(i) != [i * 3]) {
            throw Exception("mm corrupted at ${i}")
        }
    }
}

private func verifyBiMapAll(bm: Int64BiMap, count: Int64): Unit {
    if (bm.size != count) { throw Exception("bi-map size mismatch: ${bm.size} != ${count}") }
    for (i in 0..count) {
        if (bm.get(i) != Some(i + 1_000_000) || bm.getKey(i + 1_000_000) != Some(i)) {
            throw Exception("bi-map bijection split at ${i}")
        }
    }
}

private func runLhmAlloc(capped: Bool): Unit {
    let n: Int64 = 65536
    let limit: Int64 = n + 1
    let m = Int64LinkedHashMap(limit)
    for (i in 0..n) { let _ = m.put(i, i * 10) }
    if (!capped) {
        let _ = m.put(n, n * 10)
        verifyLhmAll(m, limit)
        println("PASS targeted-control-i64-lhm-alloc oom=false size=${m.size}")
        return
    }
    // 2 arrays fit (preparedOrder + nextKeys), 4 fail (nextValues/nextSlotOfPos in allocEntryId).
    let (ballast, dropped) = calibrateBallast(2, 4, limit)
    for (attempt in 0..3) {
        let hit = tryOp { let _ = m.put(n, n * 10) }
        gc(heavy: true)
        if (!hit) { throw Exception("expected allocEntryId OOM on attempt ${attempt}") }
        if (m.size != n || m.get(n) != None || m.keyAt(0) != 0 || m.valueAt(n - 1) != (n - 1) * 10) {
            throw Exception("lhm-alloc state corrupted on attempt ${attempt}")
        }
        if (!canaryFits(2, limit)) {
            throw Exception("lhm-alloc leaked backing array on attempt ${attempt}")
        }
        gc(heavy: true)
    }
    verifyLhmAll(m, n)
    ballast.clear()
    gc(heavy: true)
    let _ = m.put(n, n * 10)
    verifyLhmAll(m, limit)
    var fullRejected = false
    try { let _ = m.put(n + 1, 0) } catch (_: IllegalStateException) { fullRejected = true }
    if (!fullRejected) { throw Exception("lhm-alloc full guard broken") }
    println("PASS targeted-capped-i64-lhm-alloc oom=true attempts=3 canary=2fit/4fail post_canary=ok dropped64k=${dropped} size=${m.size} limit=${limit}")
}

private func runLhmPrepared(capped: Bool): Unit {
    let n: Int64 = 16384
    let limit: Int64 = n + 1
    let m = Int64LinkedHashMap(limit)
    for (i in 0..n) { let _ = m.put(i, i * 10) }
    if (!capped) {
        let _ = m.put(n, n * 10)
        verifyLhmAll(m, limit)
        println("PASS targeted-control-i64-lhm-prepared oom=false size=${m.size}")
        return
    }
    let ballast = ArrayList<Array<Byte>>()
    drainChunk(ballast, 64 * 1024)
    gc(heavy: true)
    let hit = tryOp { let _ = m.put(n, n * 10) }
    gc(heavy: true)
    if (!hit || m.size != n || m.get(n) != None) { throw Exception("lhm-prepared unexpected state") }
    verifyLhmAll(m, n)
    ballast.clear()
    gc(heavy: true)
    let _ = m.put(n, n * 10)
    verifyLhmAll(m, limit)
    println("PASS targeted-capped-i64-lhm-prepared oom=true size=${m.size} limit=${limit}")
}

private func runLhsAlloc(capped: Bool): Unit {
    let n: Int64 = 65536
    let limit: Int64 = n + 1
    let s = Int64LinkedHashSet(limit)
    for (i in 0..n) { let _ = s.add(i) }
    if (!capped) {
        if (!s.add(n)) { throw Exception("lhs-alloc control add returned false") }
        verifyLhsAll(s, limit)
        println("PASS targeted-control-i64-lhs-alloc oom=false size=${s.size}")
        return
    }
    // 2 arrays fit (preparedOrder + nextValues), 3 fail (nextSlotOfPos in allocEntryId).
    let (ballast, dropped) = calibrateBallast(2, 3, limit)
    for (attempt in 0..3) {
        let hit = tryOp { let _ = s.add(n) }
        gc(heavy: true)
        if (!hit) { throw Exception("expected allocEntryId OOM on attempt ${attempt}") }
        if (s.size != n || s.contains(n) || s.elementAt(0) != 0 || s.elementAt(n - 1) != n - 1) {
            throw Exception("lhs-alloc state corrupted on attempt ${attempt}")
        }
        if (!canaryFits(2, limit)) {
            throw Exception("lhs-alloc leaked backing array on attempt ${attempt}")
        }
        gc(heavy: true)
    }
    verifyLhsAll(s, n)
    ballast.clear()
    gc(heavy: true)
    if (!s.add(n)) { throw Exception("lhs-alloc retry add returned false") }
    verifyLhsAll(s, limit)
    var fullRejected = false
    try { let _ = s.add(n + 1) } catch (_: IllegalStateException) { fullRejected = true }
    if (!fullRejected) { throw Exception("lhs-alloc full guard broken") }
    println("PASS targeted-capped-i64-lhs-alloc oom=true attempts=3 canary=2fit/3fail post_canary=ok dropped64k=${dropped} size=${s.size} limit=${limit}")
}

private func runLhsPrepared(capped: Bool): Unit {
    let n: Int64 = 16384
    let limit: Int64 = n + 1
    let s = Int64LinkedHashSet(limit)
    for (i in 0..n) { let _ = s.add(i) }
    if (!capped) {
        if (!s.add(n)) { throw Exception("lhs-prepared control add returned false") }
        verifyLhsAll(s, limit)
        println("PASS targeted-control-i64-lhs-prepared oom=false size=${s.size}")
        return
    }
    let ballast = ArrayList<Array<Byte>>()
    drainChunk(ballast, 64 * 1024)
    gc(heavy: true)
    let hit = tryOp { let _ = s.add(n) }
    gc(heavy: true)
    if (!hit || s.size != n || s.contains(n)) { throw Exception("lhs-prepared unexpected state") }
    verifyLhsAll(s, n)
    ballast.clear()
    gc(heavy: true)
    if (!s.add(n)) { throw Exception("lhs-prepared retry add returned false") }
    verifyLhsAll(s, limit)
    println("PASS targeted-capped-i64-lhs-prepared oom=true size=${s.size} limit=${limit}")
}

private func runMmAlloc(capped: Bool): Unit {
    let n: Int64 = 16384
    let limit: Int64 = n + 1
    let mm = Int64MultiMap(limit)
    for (i in 0..n) { mm.add(i, i * 3) }
    if (!capped) {
        mm.add(n, n * 3)
        verifyMmAll(mm, limit)
        println("PASS targeted-control-i64-mm-alloc oom=false keys=${mm.keyCount}")
        return
    }
    // 2 arrays fit (preparedOrder + nextKeys; tiny Int64RingBucket fits), 4 fail (nextBuckets/nextSlotOfPos in allocKeyId).
    let (ballast, dropped) = calibrateBallast(2, 4, limit)
    for (attempt in 0..3) {
        let hit = tryOp { mm.add(n, n * 3) }
        gc(heavy: true)
        if (!hit) { throw Exception("expected allocKeyId OOM on attempt ${attempt}") }
        if (mm.size != n || mm.keyCount != n || mm.containsKey(n) || mm.get(0) != [0] || mm.get(n - 1) != [(n - 1) * 3]) {
            throw Exception("mm-alloc state corrupted on attempt ${attempt}")
        }
        if (!canaryFits(2, limit)) {
            throw Exception("mm-alloc leaked backing array on attempt ${attempt}")
        }
        gc(heavy: true)
    }
    verifyMmAll(mm, n)
    ballast.clear()
    gc(heavy: true)
    mm.add(n, n * 3)
    verifyMmAll(mm, limit)
    var fullRejected = false
    try { mm.add(n + 1, 0) } catch (_: IllegalStateException) { fullRejected = true }
    if (!fullRejected) { throw Exception("mm-alloc full guard broken") }
    println("PASS targeted-capped-i64-mm-alloc oom=true attempts=3 canary=2fit/4fail post_canary=ok dropped64k=${dropped} keys=${mm.keyCount} limit=${limit}")
}

private func runMmPrepared(capped: Bool): Unit {
    let n: Int64 = 16384
    let limit: Int64 = n + 1
    let mm = Int64MultiMap(limit)
    for (i in 0..n) { mm.add(i, i * 3) }
    if (!capped) {
        mm.add(n, n * 3)
        verifyMmAll(mm, limit)
        println("PASS targeted-control-i64-mm-prepared oom=false keys=${mm.keyCount}")
        return
    }
    let ballast = ArrayList<Array<Byte>>()
    drainChunk(ballast, 64 * 1024)
    gc(heavy: true)
    let hit = tryOp { mm.add(n, n * 3) }
    gc(heavy: true)
    if (!hit || mm.size != n || mm.keyCount != n || mm.containsKey(n)) {
        throw Exception("mm-prepared unexpected state")
    }
    verifyMmAll(mm, n)
    ballast.clear()
    gc(heavy: true)
    mm.add(n, n * 3)
    verifyMmAll(mm, limit)
    println("PASS targeted-capped-i64-mm-prepared oom=true keys=${mm.keyCount} limit=${limit}")
}

private func runBmRehash(capped: Bool): Unit {
    let n: Int64 = 24576
    let limit: Int64 = 32768
    let newSlotsCap: Int64 = 65536
    let bm = Int64BiMap(limit)
    for (i in 0..n) { let _ = bm.put(i, i + 1_000_000) }
    if (!capped) {
        let _ = bm.put(n, n + 1_000_000)
        verifyBiMapAll(bm, n + 1)
        println("PASS targeted-control-i64-bm-rehash oom=false size=${bm.size}")
        return
    }
    // count == 24576 < keys.size == 32768 skips dense growth; threshold == 24576 enters dual-slot rehash.
    // 1 x 65536 fits (nextFwd succeeds), 2 x 65536 fail (nextRev throws OOM).
    let (ballast, dropped) = calibrateBallast(1, 2, newSlotsCap)
    for (attempt in 0..3) {
        let hit = tryOp { let _ = bm.put(n, n + 1_000_000) }
        gc(heavy: true)
        if (!hit) { throw Exception("expected dual-slot rehash OOM on attempt ${attempt}") }
        if (bm.size != n || bm.get(n) != None || bm.getKey(n + 1_000_000) != None) {
            throw Exception("bm-rehash state corrupted on attempt ${attempt}")
        }
        if (!canaryFits(1, newSlotsCap)) {
            throw Exception("bm-rehash leaked nextFwd on attempt ${attempt}")
        }
        gc(heavy: true)
    }
    verifyBiMapAll(bm, n)
    ballast.clear()
    gc(heavy: true)
    for (j in 0..64) {
        let _ = bm.put(n + j, n + j + 1_000_000)
    }
    verifyBiMapAll(bm, n + 64)
    println("PASS targeted-capped-i64-bm-rehash oom=true attempts=3 canary=1fit/2fail post_canary=ok dropped64k=${dropped} size=${bm.size}")
}

main() {
    let args = getCommandLine()
    let mode = args[1]
    let capped = args[2] == "capped"
    if (mode == "i64-lhm-alloc") { runLhmAlloc(capped) }
    else if (mode == "i64-lhm-prepared") { runLhmPrepared(capped) }
    else if (mode == "i64-lhs-alloc") { runLhsAlloc(capped) }
    else if (mode == "i64-lhs-prepared") { runLhsPrepared(capped) }
    else if (mode == "i64-mm-alloc") { runMmAlloc(capped) }
    else if (mode == "i64-mm-prepared") { runMmPrepared(capped) }
    else if (mode == "i64-bm-rehash") { runBmRehash(capped) }
    else { throw Exception("unknown mode ${mode}") }
}
