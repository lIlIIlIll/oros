package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException, HashMap, HashSet}
import std.ref.{CleanupPolicy, WeakRef}
import std.unittest.*
import std.unittest.testmacro.*

private class Int64TestBoom <: Exception {
    init(message: String) {
        super(message)
    }
}

private func stepRng(state: Int64): Int64 {
    ((state & 0x7fff_ffff) * 1103515245 + 12345) & 0x7fff_ffff
}

@Test
func int64VectorContractsAndAtomicOps(): Unit {
    try {
        let _ = Int64Vector(-1)
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}

    let zero = Int64Vector(0)
    @Expect(zero.isEmpty, true)
    @Expect(zero.insertAll(0, []), 0)
    try {
        zero.add(1)
        @Fail("Expected IllegalStateException on maxSize 0")
    } catch (_: IllegalStateException) {}

    let vec = Int64Vector(6)
    vec.reserve(4)
    @Expect(vec.capacity, 4)
    vec.add(0)
    vec.add(Int64.Min)
    vec.add(Int64.Max)
    @Expect(vec.insertAll(1, vec), 3)
    @Expect(vec.toArray(), [0, 0, Int64.Min, Int64.Max, Int64.Min, Int64.Max])

    // Predicate failure leaves vector and live iterators intact.
    let it = vec.iterator()
    try {
        let _ = vec.removeIf { v =>
            if (v == Int64.Max) { throw Int64TestBoom("boom") }
            v == 0
        }
        @Fail("Expected Int64TestBoom")
    } catch (_: Int64TestBoom) {}
    @Expect(vec.size, 6)
    @Expect(it.next(), Some(0))

    // Zero-match removeIf does not invalidate live iterators.
    @Expect(vec.removeIf { v => v == 42 }, 0)
    @Expect(it.next(), Some(0))

    // Matching removeIf compacts and invalidates live iterators.
    @Expect(vec.removeIf { v => v == 0 }, 2)
    @Expect(vec.toArray(), [Int64.Min, Int64.Max, Int64.Min, Int64.Max])
    try {
        let _ = it.next()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}

    // Reentry during removeIf rejects mutation.
    try {
        let _ = vec.removeIf { _ =>
            vec.add(1)
            false
        }
        @Fail("Expected IllegalStateException on reentry")
    } catch (_: IllegalStateException) {}
    @Expect(vec.remove(1), Int64.Max)
    vec[0] = 7
    @Expect(vec[0], 7)
    vec.clear()
    @Expect(vec.isEmpty, true)
    let afterClear = vec.iterator()
    vec.clear()
    @Expect(afterClear.next(), None)
}

@Test
func int64VectorGrowthAndLatePredicateFailure(): Unit {
    let vec = Int64Vector(513)
    for (i in 0..513) { vec.add(i) }
    @Expect(vec.capacity, 513)
    let it = vec.iterator()
    try {
        let _ = vec.removeIf { value =>
            if (value == 512) { throw Int64TestBoom("last") }
            value >= 63
        }
        @Fail("Expected predicate failure")
    } catch (_: Int64TestBoom) {}
    @Expect(it.next(), Some(0))
    @Expect(vec.toArray(), Array<Int64>(513, { i => i }))
    @Expect(vec.removeIf { value => value >= 63 && value < 512 }, 449)
    @Expect(vec.size, 64)
    @Expect(vec[63], 512)
}

@Test
func int64LinkedHashMapAndSetContractsAndDiff(): Unit {
    let map = Int64LinkedHashMap(0)
    @Expect(map.get(0), None)
    @Expect(map.remove(0), None)
    try {
        let _ = map.put(0, 1)
        @Fail("Expected IllegalStateException on maxSize 0")
    } catch (_: IllegalStateException) {}

    let bounded = Int64LinkedHashMap(3)
    @Expect(bounded.put(0, 10), None)
    @Expect(bounded.put(Int64.Min, 20), None)
    @Expect(bounded.put(Int64.Max, 30), None)
    @Expect(bounded.put(Int64.Min, 200), Some(20))
    @Expect(bounded.keys(), [0, Int64.Min, Int64.Max])
    @Expect(bounded.valueAt(1), 200)
    try {
        let _ = bounded.put(9, 9)
        @Fail("Expected IllegalStateException when full")
    } catch (_: IllegalStateException) {}

    let emptySet = Int64LinkedHashSet(0)
    @Expect(emptySet.contains(0), false)
    @Expect(emptySet.remove(0), false)

    // Differential fuzz across collisions, wrap-around backward-shift deletes, and resizes.
    var rng: Int64 = 98765
    for (limit in [1, 4, 16, 48, 128]) {
        let m = Int64LinkedHashMap(limit)
        let rm = HashMap<Int64, Int64>()
        let rOrder = ArrayList<Int64>()
        let s = Int64LinkedHashSet(limit)
        let rs = HashSet<Int64>()
        for (_ in 0..1100) {
            rng = stepRng(rng)
            let op = rng % 5
            rng = stepRng(rng)
            let k = match (rng % 7) {
                case 0 => 0
                case 1 => Int64.Min
                case 2 => Int64.Max
                case _ => rng % (limit * 2 + 3)
            }
            if (op < 2) {
                if (rm.contains(k) || rm.size < limit) {
                    @Expect(m.put(k, rng), rm.add(k, rng))
                    if (rs.add(k)) {
                        rOrder.add(k)
                        @Expect(s.add(k), true)
                    } else {
                        @Expect(s.add(k), false)
                    }
                }
            } else if (op == 2) {
                @Expect(m.get(k), rm.get(k))
                @Expect(s.contains(k), rs.contains(k))
            } else if (op == 3) {
                @Expect(m.remove(k), rm.remove(k))
                if (rs.remove(k)) {
                    @Expect(s.remove(k), true)
                    for (j in 0..rOrder.size) {
                        if (rOrder[j] == k) {
                            let _ = rOrder.remove(at: j)
                            break
                        }
                    }
                } else {
                    @Expect(s.remove(k), false)
                }
            } else {
                @Expect(m.keys(), rOrder.toArray())
                @Expect(s.toArray(), rOrder.toArray())
            }
        }
        @Expect(m.size, rOrder.size)
        @Expect(s.size, rOrder.size)
        m.clear()
        s.clear()
        @Expect(m.isEmpty, true)
        @Expect(s.isEmpty, true)
    }
}

@Test
func int64PriorityQueueContracts(): Unit {
    let empty = Int64PriorityQueue(0)
    @Expect(empty.peek(), None)
    @Expect(empty.pop(), None)
    try {
        empty.push(0)
        @Fail("Expected IllegalStateException")
    } catch (_: IllegalStateException) {}

    let pq = Int64PriorityQueue(8)
    let input: Array<Int64> = [5, Int64.Max, 0, Int64.Min, -3, 0, 12, -3]
    for (v in input) {
        pq.push(v)
    }
    try {
        pq.push(99)
        @Fail("Expected IllegalStateException when full")
    } catch (_: IllegalStateException) {}
    let it = pq.iterator()
    @Expect(pq.peek(), Some(Int64.Min))
    @Expect(it.next().isSome(), true)
    let drained = ArrayList<Int64>()
    while (let Some(v) <- pq.pop()) {
        drained.add(v)
    }
    @Expect(drained.toArray(), [Int64.Min, -3, -3, 0, 0, 5, 12, Int64.Max])
    try {
        let _ = it.next()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

@Test
func int64MultiMapMultiSetBiMapContracts(): Unit {
    // MultiMap insertion order, ring wrap-around, and group pruning.
    let mm = Int64MultiMap(6)
    mm.add(0, 1)
    mm.add(Int64.Min, 2)
    mm.add(0, 3)
    mm.add(0, 4)
    mm.add(0, 5)
    mm.add(0, 6)
    try {
        mm.add(9, 9)
        @Fail("Expected IllegalStateException when full")
    } catch (_: IllegalStateException) {}
    @Expect(mm.removeFirst(0), Some(1))
    mm.add(0, 7)
    @Expect(mm.get(0), [3, 4, 5, 6, 7])
    @Expect(mm.removeFirst(Int64.Min), Some(2))
    @Expect(mm.keys(), [0])
    mm.add(Int64.Min, 99)
    @Expect(mm.keys(), [0, Int64.Min])
    @Expect(mm.removeAll(0), [3, 4, 5, 6, 7])
    @Expect(mm.size, 1)
    mm.clear()
    @Expect(mm.isEmpty, true)

    // MultiSet OverflowException priority, zero key, and backward-shift prune.
    let ms = Int64MultiSet(2)
    @Expect(ms.add(0, delta: Int64.Max), Int64.Max)
    try {
        let _ = ms.add(1, delta: 1)
        @Fail("Expected OverflowException before maxDistinct")
    } catch (_: OverflowException) {}
    @Expect(ms.remove(0, delta: Int64.Max - 5), Int64.Max - 5)
    @Expect(ms.add(Int64.Min, delta: 2), 2)
    @Expect(ms.add(0, delta: 0), 5)
    @Expect(ms.removeAll(0), 5)
    @Expect(ms.contains(0), false)
    @Expect(ms.totalCount, 2)
    try {
        let _ = ms.add(7, delta: -1)
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}

    // BiMap strict bijection, conflict rejection, same-binding no-invalidation, swap-remove.
    let bm = Int64BiMap(3)
    @Expect(bm.put(0, Int64.Min), None)
    @Expect(bm.put(Int64.Max, 0), None)
    let it = bm.iterator()
    @Expect(bm.put(0, Int64.Min), Some(Int64.Min))
    @Expect(it.next().isSome(), true)
    try {
        let _ = bm.put(5, Int64.Min)
        @Fail("Expected IllegalStateException on value conflict")
    } catch (_: IllegalStateException) {}
    @Expect(bm.put(0, 42), Some(Int64.Min))
    @Expect(bm.getKey(Int64.Min), None)
    @Expect(bm.getKey(42), Some(0))
    try {
        let _ = it.next()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
    @Expect(bm.removeKey(0), Some(42))
    @Expect(bm.removeValue(0), Some(Int64.Max))
    @Expect(bm.isEmpty, true)
}

@Test
func int64MultiSetAndBiMapDifferential(): Unit {
    var rng: Int64 = 54321
    for (limit in [2, 8, 32, 64]) {
        let ms = Int64MultiSet(limit)
        let rms = HashMap<Int64, Int64>()
        let bm = Int64BiMap(limit)
        let rf = HashMap<Int64, Int64>()
        let rr = HashMap<Int64, Int64>()
        for (_ in 0..1300) {
            rng = stepRng(rng)
            let op = rng % 4
            rng = stepRng(rng)
            let k = if (rng % 11 == 0) { 0 } else { rng % (limit * 2 + 1) }
            let v = 10000 + (if (rng % 13 == 0) { 0 } else { (rng / 7) % (limit * 2 + 1) })
            if (op == 0) {
                let d = (rng % 4) + 1
                let cur = rms.get(k) ?? 0
                if (cur > 0 || rms.size < limit) {
                    @Expect(ms.add(k, delta: d), cur + d)
                    let _ = rms.add(k, cur + d)
                }
                if (let Some(ov) <- rf.get(k)) {
                    if (let Some(ok) <- rr.get(v)) {
                        if (ok == k) { @Expect(bm.put(k, v), Some(ov)) }
                    } else {
                        let _ = rr.remove(ov)
                        let _ = rf.add(k, v)
                        let _ = rr.add(v, k)
                        @Expect(bm.put(k, v), Some(ov))
                    }
                } else if (rf.size < limit && !rr.contains(v)) {
                    let _ = rf.add(k, v)
                    let _ = rr.add(v, k)
                    @Expect(bm.put(k, v), None)
                }
            } else if (op == 1) {
                let d = (rng % 5) + 1
                let cur = rms.get(k) ?? 0
                let rem = if (cur <= d) { cur } else { d }
                @Expect(ms.remove(k, delta: d), rem)
                if (cur <= d) { let _ = rms.remove(k) } else { let _ = rms.add(k, cur - d) }
                @Expect(bm.get(k), rf.get(k))
                @Expect(bm.getKey(v), rr.get(v))
            } else if (op == 2) {
                @Expect(ms.count(k), rms.get(k) ?? 0)
                if (let Some(ov) <- rf.remove(k)) {
                    let _ = rr.remove(ov)
                    @Expect(bm.removeKey(k), Some(ov))
                } else {
                    @Expect(bm.removeKey(k), None)
                }
            } else {
                @Expect(ms.distinctSize, rms.size)
                if (let Some(ok) <- rr.remove(v)) {
                    let _ = rf.remove(ok)
                    @Expect(bm.removeValue(v), Some(ok))
                } else {
                    @Expect(bm.removeValue(v), None)
                }
            }
        }
        @Expect(bm.size, rf.size)
    }
}

private func i64ExpectInvalidArg(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}
}

private func i64ExpectState(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalStateException")
    } catch (_: IllegalStateException) {}
}

private func i64ExpectOob(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IndexOutOfBoundsException")
    } catch (_: IndexOutOfBoundsException) {}
}

private func i64ExpectCme(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

private class Int64SingleShotIterable <: Iterable<Int64> {
    private let values: Array<Int64>
    private let hook: (Int64) -> Unit

    init(values: Array<Int64>, hook: (Int64) -> Unit) {
        this.values = values
        this.hook = hook
    }

    public func iterator(): Iterator<Int64> {
        Int64SingleShotIterator(values, hook)
    }
}

private class Int64SingleShotIterator <: Iterator<Int64> {
    private let values: Array<Int64>
    private let hook: (Int64) -> Unit
    private var idx: Int64 = 0

    init(values: Array<Int64>, hook: (Int64) -> Unit) {
        this.values = values
        this.hook = hook
    }

    public func next(): Option<Int64> {
        if (idx >= values.size) {
            return None
        }
        let v = values[idx]
        idx++
        hook(v)
        Some(v)
    }
}

@Test
func int64AllTypesLimitsAndZeroMax(): Unit {
    for (neg in [-1, Int64.Min]) {
        i64ExpectInvalidArg({ => let _ = Int64Vector(neg) })
        i64ExpectInvalidArg({ => let _ = Int64LinkedHashMap(neg) })
        i64ExpectInvalidArg({ => let _ = Int64LinkedHashSet(neg) })
        i64ExpectInvalidArg({ => let _ = Int64PriorityQueue(neg) })
        i64ExpectInvalidArg({ => let _ = Int64MultiMap(neg) })
        i64ExpectInvalidArg({ => let _ = Int64MultiSet(neg) })
        i64ExpectInvalidArg({ => let _ = Int64BiMap(neg) })
    }

    let zSet = Int64LinkedHashSet(0)
    @Expect(zSet.isEmpty, true)
    i64ExpectState({ => let _ = zSet.add(1) })
    let zMm = Int64MultiMap(0)
    @Expect(zMm.get(0).size, 0)
    @Expect(zMm.removeFirst(0), None)
    i64ExpectState({ => zMm.add(0, 1) })
    let zMs = Int64MultiSet(0)
    @Expect(zMs.count(0), 0)
    @Expect(zMs.remove(0), 0)
    @Expect(zMs.remove(0, delta: 0), 0)
    @Expect(zMs.add(0, delta: 0), 0)
    i64ExpectState({ => let _ = zMs.add(0) })
    let zBm = Int64BiMap(0)
    @Expect(zBm.get(0), None)
    @Expect(zBm.getKey(0), None)
    @Expect(zBm.removeKey(0), None)
    @Expect(zBm.removeValue(0), None)
    i64ExpectState({ => let _ = zBm.put(0, 1) })

    // maxSize == 1 and Int64.Max: no preallocation, no overflow.
    let v1 = Int64Vector(1)
    v1.add(7)
    i64ExpectState({ => v1.add(8) })
    let vh = Int64Vector(Int64.Max)
    @Expect(vh.capacity, 0)
    vh.add(Int64.Min)
    i64ExpectState({ => vh.reserve(Int64.Max) })

    let m1 = Int64LinkedHashMap(1)
    @Expect(m1.put(10, 20), None)
    @Expect(m1.put(10, 30), Some(20))
    i64ExpectState({ => let _ = m1.put(11, 40) })
    let mh = Int64LinkedHashMap(Int64.Max)
    @Expect(mh.put(Int64.Max, 1), None)

    let s1 = Int64LinkedHashSet(1)
    @Expect(s1.add(10), true)
    @Expect(s1.add(10), false)
    i64ExpectState({ => let _ = s1.add(11) })
    let sh = Int64LinkedHashSet(Int64.Max)
    @Expect(sh.add(Int64.Min), true)

    let pq1 = Int64PriorityQueue(1)
    pq1.push(5)
    i64ExpectState({ => pq1.push(6) })
    let pqh = Int64PriorityQueue(Int64.Max)
    pqh.push(42)

    let mm1 = Int64MultiMap(1)
    mm1.add(1, 2)
    i64ExpectState({ => mm1.add(1, 3) })
    let mmh = Int64MultiMap(Int64.Max)
    mmh.add(Int64.Max, Int64.Min)

    let ms1 = Int64MultiSet(1)
    @Expect(ms1.add(3, delta: 2), 2)
    @Expect(ms1.add(3, delta: 0), 2)
    @Expect(ms1.remove(3, delta: 0), 0)
    i64ExpectInvalidArg({ => let _ = ms1.remove(3, delta: -1) })
    i64ExpectState({ => let _ = ms1.add(4) })
    let msh = Int64MultiSet(Int64.Max)
    @Expect(msh.add(9, delta: 3), 3)

    let bm1 = Int64BiMap(1)
    @Expect(bm1.put(1, 2), None)
    @Expect(bm1.put(1, 2), Some(2))
    i64ExpectState({ => let _ = bm1.put(3, 4) })
    let bmh = Int64BiMap(Int64.Max)
    @Expect(bmh.put(Int64.Min, Int64.Max), None)
}

@Test
func int64VectorReentryOverlapAndPositionalBounds(): Unit {
    let vec = Int64Vector(12)
    for (i in 0..6) {
        vec.add(i)
    }
    // Overlapping insertAll shift where added (2) < count - at (5).
    @Expect(vec.insertAll(1, [90, 91]), 2)
    @Expect(vec.toArray(), [0, 90, 91, 1, 2, 3, 4, 5])

    // Read-only reentry succeeds and mutating reentry throws during insertAll staging.
    let probe: Array<Int64> = [-1, 0]
    let src = Int64SingleShotIterable([77]) { _ =>
        probe[0] = vec[0]
        @Expect(vec.toArray().size, 8)
        let innerIt = vec.iterator()
        @Expect(innerIt.next(), Some(0))
        try { vec.add(1) } catch (_: IllegalStateException) { probe[1]++ }
        try { vec.reserve(1) } catch (_: IllegalStateException) { probe[1]++ }
        try { let _ = vec.remove(0) } catch (_: IllegalStateException) { probe[1]++ }
        try { vec[0] = 5 } catch (_: IllegalStateException) { probe[1]++ }
        try { vec.clear() } catch (_: IllegalStateException) { probe[1]++ }
        try { let _ = vec.removeIf { _ => false } } catch (_: IllegalStateException) { probe[1]++ }
    }
    @Expect(vec.insertAll(2, src), 1)
    @Expect(probe[0], 0)
    @Expect(probe[1], 6)
    @Expect(vec[2], 77)

    // Source failure during insertAll leaves vec and live iterator intact.
    let itBefore = vec.iterator()
    let failing = Int64SingleShotIterable([100, 101]) { v =>
        if (v == 101) { throw Int64TestBoom("stage boom") }
    }
    try {
        let _ = vec.insertAll(0, failing)
        @Fail("Expected Int64TestBoom")
    } catch (_: Int64TestBoom) {}
    @Expect(vec.size, 9)
    @Expect(itBefore.next(), Some(0))

    // Positional bounds and CME on LinkedHashMap / LinkedHashSet.
    let m = Int64LinkedHashMap(4)
    let _ = m.put(1, 10)
    let _ = m.put(2, 20)
    for (bad in [-1, 2, Int64.Min, Int64.Max]) {
        i64ExpectOob({ => let _ = m.keyAt(bad) })
        i64ExpectOob({ => let _ = m.valueAt(bad) })
    }
    let mit = m.iterator()
    let _ = m.put(2, 200)
    i64ExpectCme({ => let _ = mit.next() })

    let s = Int64LinkedHashSet(4)
    let _ = s.add(1)
    let _ = s.add(2)
    for (bad in [-1, 2, Int64.Min, Int64.Max]) {
        i64ExpectOob({ => let _ = s.elementAt(bad) })
    }
    let sit = s.iterator()
    let _ = s.remove(1)
    i64ExpectCme({ => let _ = sit.next() })

    // MultiSet remove(delta: 0) and add(delta: 0) preserve live iterator.
    let ms = Int64MultiSet(2)
    let _ = ms.add(5, delta: 3)
    let msIt = ms.iterator()
    @Expect(ms.remove(5, delta: 0), 0)
    @Expect(ms.remove(99, delta: 0), 0)
    @Expect(ms.add(99, delta: 0), 0)
    match (msIt.next()) {
        case Some((k, c)) =>
            @Expect(k, 5)
            @Expect(c, 3)
        case None => @Fail("Expected Some((5, 3))")
    }
}

@Test
func int64MultiMapPromotionDeletionAndReuse(): Unit {
    let map = Int64MultiMap(512)
    for (i in 0..140) { map.add(i * 1024, i) }
    for (key in [0, 64 * 1024, 139 * 1024]) {
        for (i in 1..8) { map.add(key, i) }
        let snapshot = map.get(key)
        snapshot[0] = -1
        let it = map.iterator()
        map.add(key, 8)
        try {
            let _ = it.next()
            @Fail("Promotion must invalidate live iterators")
        } catch (_: ConcurrentModificationException) {}
        @Expect(map.removeAll(key), [key / 1024, 1, 2, 3, 4, 5, 6, 7, 8])
        map.add(key, -1)
        @Expect(map.get(key), [-1])
    }
    @Expect(map.keys()[137..140], [0, 64 * 1024, 139 * 1024])
    @Expect(map.get(138 * 1024), [138])
    map.clear()
    map.add(0, 123)
    let remaining = map.toArray()
    @Assert(remaining.size, 1)
    @Expect(remaining[0][0], 0)
    @Expect(remaining[0][1], 123)
}

@Test
func int64MultiMapWrappedRingGrowthAndDifferentials(): Unit {
    // Wrap ring buffer so head != 0, then grow past 8 and past 16 preserving FIFO order.
    let mmWrap = Int64MultiMap(64)
    for (i in 0..8) {
        mmWrap.add(7, i)
    }
    for (i in 0..5) {
        @Expect(mmWrap.removeFirst(7), Some(i))
    }
    for (i in 8..26) {
        mmWrap.add(7, i)
    }
    let expected = Array<Int64>(21, { i => i + 5 })
    @Expect(mmWrap.get(7), expected)
    @Expect(mmWrap.valueCount(7), 21)
    @Expect(mmWrap.removeFirst(7), Some(5))

    var rng: Int64 = 135791
    // Vector differential vs ArrayList<Int64>.
    for (limit in [1, 4, 16, 48]) {
        let v = Int64Vector(limit)
        let ref = ArrayList<Int64>()
        for (_ in 0..1250) {
            rng = stepRng(rng)
            let op = rng % 6
            rng = stepRng(rng)
            if (op == 0 && ref.size < limit) {
                v.add(rng)
                ref.add(rng)
            } else if (op == 1 && ref.size > 0) {
                let idx = rng % ref.size
                v[idx] = rng
                ref[idx] = rng
            } else if (op == 2 && ref.size > 0) {
                let idx = rng % ref.size
                @Expect(v.remove(idx), ref.remove(at: idx))
            } else if (op == 3 && ref.size < limit) {
                let room = limit - ref.size
                let batch = (rng % 3) + 1
                let take = if (batch <= room) { batch } else { room }
                let at = if (ref.size == 0) { 0 } else { rng % (ref.size + 1) }
                let baseVal = rng
                let arr = Array<Int64>(take, { j => baseVal + j })
                @Expect(v.insertAll(at, arr), take)
                for (j in 0..take) {
                    ref.add(arr[j], at: at + j)
                }
            } else if (op == 4) {
                let mod = (rng % 3) + 2
                let removed = v.removeIf { x => (x % mod) == 0 }
                let kept = ArrayList<Int64>()
                for (x in ref) {
                    if ((x % mod) != 0) { kept.add(x) }
                }
                @Expect(removed, ref.size - kept.size)
                ref.clear()
                for (x in kept) { ref.add(x) }
            } else if (op == 5) {
                if ((rng & 31) == 0) {
                    v.clear()
                    ref.clear()
                }
                @Expect(v.toArray(), ref.toArray())
            }
        }
        @Expect(v.size, ref.size)
    }

    // PriorityQueue differential vs sorted ArrayList<Int64>.
    for (limit in [1, 4, 16, 64]) {
        let pq = Int64PriorityQueue(limit)
        let ref = ArrayList<Int64>()
        for (_ in 0..1250) {
            rng = stepRng(rng)
            let op = rng % 4
            rng = stepRng(rng)
            if (op < 2 && ref.size < limit) {
                let val = (rng % (limit * 3 + 5)) - limit
                pq.push(val)
                var pos: Int64 = ref.size
                for (j in 0..ref.size) {
                    if (val < ref[j]) { pos = j; break }
                }
                ref.add(val, at: pos)
            } else if (op == 2) {
                let exp: Option<Int64> = if (ref.size == 0) { None } else { Some(ref.remove(at: 0)) }
                @Expect(pq.pop(), exp)
            } else {
                let exp: Option<Int64> = if (ref.size == 0) { None } else { Some(ref[0]) }
                @Expect(pq.peek(), exp)
                @Expect(pq.size, ref.size)
            }
        }
    }

    // MultiMap differential vs HashMap<Int64, ArrayList<Int64>> + insertion-order keys.
    for (limit in [1, 4, 16, 48]) {
        let mm = Int64MultiMap(limit)
        let ref = HashMap<Int64, ArrayList<Int64>>()
        let refKeys = ArrayList<Int64>()
        var refTotal: Int64 = 0
        for (_ in 0..1250) {
            rng = stepRng(rng)
            let op = rng % 5
            rng = stepRng(rng)
            let k = rng % (limit + 5)
            if (op < 2 && refTotal < limit) {
                mm.add(k, rng)
                match (ref.get(k)) {
                    case Some(list) => list.add(rng)
                    case None =>
                        let list = ArrayList<Int64>()
                        list.add(rng)
                        let _ = ref.add(k, list)
                        refKeys.add(k)
                }
                refTotal++
            } else if (op == 2) {
                match (ref.get(k)) {
                    case Some(list) =>
                        @Expect(mm.removeFirst(k), Some(list.remove(at: 0)))
                        refTotal--
                        if (list.isEmpty()) {
                            let _ = ref.remove(k)
                            for (j in 0..refKeys.size) {
                                if (refKeys[j] == k) { let _ = refKeys.remove(at: j); break }
                            }
                        }
                    case None => @Expect(mm.removeFirst(k), None)
                }
            } else if (op == 3) {
                match (ref.remove(k)) {
                    case Some(list) =>
                        @Expect(mm.removeAll(k), list.toArray())
                        refTotal -= list.size
                        for (j in 0..refKeys.size) {
                            if (refKeys[j] == k) { let _ = refKeys.remove(at: j); break }
                        }
                    case None => @Expect(mm.removeAll(k).size, 0)
                }
            } else {
                @Expect(mm.keys(), refKeys.toArray())
                @Expect(mm.size, refTotal)
                match (ref.get(k)) {
                    case Some(list) => @Expect(mm.get(k), list.toArray())
                    case None => @Expect(mm.get(k).size, 0)
                }
            }
        }
    }
}

private func i64VecOwner(exhausted: Bool): (Iterator<Int64>, WeakRef<Int64Vector>) {
    let c = Int64Vector(4)
    c.add(1)
    let wr = WeakRef(c, CleanupPolicy.EAGER)
    let it = c.iterator()
    if (exhausted) { let _ = it.next(); let _ = it.next() } else { c.add(2) }
    (it, wr)
}

private func i64LhmOwner(exhausted: Bool): (Iterator<(Int64, Int64)>, WeakRef<Int64LinkedHashMap>) {
    let c = Int64LinkedHashMap(4)
    let _ = c.put(1, 10)
    let wr = WeakRef(c, CleanupPolicy.EAGER)
    let it = c.iterator()
    if (exhausted) { let _ = it.next(); let _ = it.next() } else { let _ = c.put(2, 20) }
    (it, wr)
}

private func i64LhsOwner(exhausted: Bool): (Iterator<Int64>, WeakRef<Int64LinkedHashSet>) {
    let c = Int64LinkedHashSet(4)
    let _ = c.add(1)
    let wr = WeakRef(c, CleanupPolicy.EAGER)
    let it = c.iterator()
    if (exhausted) { let _ = it.next(); let _ = it.next() } else { let _ = c.add(2) }
    (it, wr)
}

private func i64PqOwner(exhausted: Bool): (Iterator<Int64>, WeakRef<Int64PriorityQueue>) {
    let c = Int64PriorityQueue(4)
    c.push(1)
    let wr = WeakRef(c, CleanupPolicy.EAGER)
    let it = c.iterator()
    if (exhausted) { let _ = it.next(); let _ = it.next() } else { c.push(2) }
    (it, wr)
}

private func i64MmOwner(exhausted: Bool): (Iterator<(Int64, Int64)>, WeakRef<Int64MultiMap>) {
    let c = Int64MultiMap(4)
    c.add(1, 10)
    let wr = WeakRef(c, CleanupPolicy.EAGER)
    let it = c.iterator()
    if (exhausted) { let _ = it.next(); let _ = it.next() } else { c.add(2, 20) }
    (it, wr)
}

private func i64MsOwner(exhausted: Bool): (Iterator<(Int64, Int64)>, WeakRef<Int64MultiSet>) {
    let c = Int64MultiSet(4)
    let _ = c.add(1)
    let wr = WeakRef(c, CleanupPolicy.EAGER)
    let it = c.iterator()
    if (exhausted) { let _ = it.next(); let _ = it.next() } else { let _ = c.add(2) }
    (it, wr)
}

private func i64BmOwner(exhausted: Bool): (Iterator<(Int64, Int64)>, WeakRef<Int64BiMap>) {
    let c = Int64BiMap(4)
    let _ = c.put(1, 10)
    let wr = WeakRef(c, CleanupPolicy.EAGER)
    let it = c.iterator()
    if (exhausted) { let _ = it.next(); let _ = it.next() } else { let _ = c.put(2, 20) }
    (it, wr)
}

private func i64AssertOwnerReleased<T, O>(
    label: String,
    exhausted: Bool,
    make: (Bool) -> (Iterator<T>, WeakRef<O>)
): Unit where O <: Object {
    let released = observeIteratorOwner({ => make(exhausted) }, { it =>
        if (exhausted) { @Expect(it.next().isNone()) } else { i64ExpectCme({ => let _ = it.next() }) }
    })
    @Expect(released, true)
    if (!released) {
        @Fail("WeakRef owner not released for ${label} (exhausted=${exhausted})")
    }
}

@Test
func packedIteratorsKeepGenericOwnersAlive(): Unit {
    let (vector, vectorRef) = spawn {
        let owner = Vector<Int64>(2)
        owner.add(41)
        (owner.iterator(), WeakRef(owner, CleanupPolicy.EAGER))
    }.get()
    let (map, mapRef) = spawn {
        let owner = LinkedHashMap<Int64, Int64>(2)
        let _ = owner.put(42, 43)
        (owner.iterator(), WeakRef(owner, CleanupPolicy.EAGER))
    }.get()
    forceCollectionGc((vector, map))
    @Assert(vectorRef.value.isSome())
    @Assert(mapRef.value.isSome())
    @Expect(vector.next(), Some(41))
    if (let Some(owner) <- mapRef.value) {
        let _ = owner.remove(42)
    }
    i64ExpectCme({ => let _ = map.next() })
    @Expect(vector.next().isNone())
}

@Test
func int64ContainersWeakRefReleaseOwner(): Unit {
    for (exhausted in [true, false]) {
        i64AssertOwnerReleased("Int64Vector", exhausted, i64VecOwner)
        i64AssertOwnerReleased("Int64LinkedHashMap", exhausted, i64LhmOwner)
        i64AssertOwnerReleased("Int64LinkedHashSet", exhausted, i64LhsOwner)
        i64AssertOwnerReleased("Int64PriorityQueue", exhausted, i64PqOwner)
        i64AssertOwnerReleased("Int64MultiMap", exhausted, i64MmOwner)
        i64AssertOwnerReleased("Int64MultiSet", exhausted, i64MsOwner)
        i64AssertOwnerReleased("Int64BiMap", exhausted, i64BmOwner)
    }
}
