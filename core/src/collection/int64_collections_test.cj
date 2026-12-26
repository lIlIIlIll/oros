package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException, HashMap, HashSet}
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
