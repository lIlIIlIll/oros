package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}
import std.runtime.gc
import std.unittest.*
import std.unittest.testmacro.*

private func mmXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private func mmScrubStack(depth: Int64): Int64 {
    let a = depth * 3 + 1
    let b = depth * 5 + 2
    let c = depth * 7 + 3
    if (depth <= 0) { return a + b + c }
    mmScrubStack(depth - 1) ^ a ^ b ^ c
}

private func mmAllocNoise(): Int64 {
    var acc: Int64 = 0
    for (i in 0..512) {
        let arr = Array<Byte>(4096, repeat: UInt8(i & 0x7f))
        acc += Int64(arr[0])
    }
    acc
}

private func mmForceGc(): Unit {
    for (_ in 0..3) {
        let _ = mmScrubStack(64)
        gc(heavy: true)
        let _ = blackBox(mmAllocNoise())
    }
    let _ = mmScrubStack(64)
    gc(heavy: true)
}

private class MmObj <: Hashable & Equatable<MmObj> {
    let id: Int64

    init(id: Int64) {
        this.id = id
    }

    public func hashCode(): Int64 { id.hashCode() }

    public operator func ==(other: MmObj): Bool { id == other.id }
}

private class MmSpyState {
    var hashes: Int64 = 0
    var onHash: ?() -> Unit = None
}

private class MmSpyKey <: Hashable & Equatable<MmSpyKey> {
    let id: Int64
    let state: MmSpyState

    init(id: Int64, state: MmSpyState) {
        this.id = id
        this.state = state
    }

    public func hashCode(): Int64 {
        state.hashes++
        if (let Some(hook) <- state.onHash) { hook() }
        id.hashCode()
    }

    public operator func ==(other: MmSpyKey): Bool { id == other.id }
}

private func mmExpectArg(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}
}

private func mmExpectState(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalStateException")
    } catch (_: IllegalStateException) {}
}

private func mmExpectCme(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

@Test
func multiMapOrderDuplicatesOptionAndPrune(): Unit {
    mmExpectArg({ => let _ = MultiMap<String, Int64>(-1) })
    mmExpectArg({ => let _ = MultiMap<String, Int64>(Int64.Min) })

    let spyState = MmSpyState()
    let spy = MmSpyKey(1, spyState)
    let zero = MultiMap<MmSpyKey, Int64>(0)
    @Expect(!zero.containsKey(spy))
    @Expect(zero.valueCount(spy), 0)
    @Expect(zero.get(spy).size, 0)
    @Expect(zero.removeFirst(spy).isNone())
    @Expect(zero.removeAll(spy).size, 0)
    mmExpectState({ => zero.add(spy, 1) })
    @Expect(spyState.hashes, 0)

    let mm = MultiMap<String, Option<Int64>>(4)
    mm.add("b", Some(1))
    mm.add("a", None)
    mm.add("b", Some(1))
    mm.add("b", Some(2))
    @Expect(mm.size, 4)
    @Expect(mm.keyCount, 2)
    @Expect(mm.keys(), ["b", "a"])
    @Expect(mm.containsKey("b"))
    @Expect(mm.containsKey("a"))
    @Expect(!mm.containsKey("miss"))
    @Expect(mm.valueCount("b"), 3)
    let allSnap = mm.toArray()
    @Expect(allSnap.size, 4)
    @Expect(allSnap[0][0], "b")
    @Expect(allSnap[0][1], Some(1))
    @Expect(allSnap[1][0], "b")
    @Expect(allSnap[1][1], Some(1))
    @Expect(allSnap[2][0], "b")
    @Expect(allSnap[2][1], Some(2))
    @Expect(allSnap[3][0], "a")
    @Expect(allSnap[3][1].isNone())
    allSnap[0] = ("tampered", Some(99))
    @Expect(mm.get("b")[0], Some(1))
    let walked = ArrayList<String>()
    let walkIt = mm.iterator()
    while (let Some((k, _)) <- walkIt.next()) { walked.add(k) }
    @Expect(walked.toArray(), ["b", "b", "b", "a"])
    @Expect(walkIt.next().isNone())
    mmExpectState({ => mm.add("c", Some(9)) })

    let snap = mm.get("b")
    snap[0] = Some(999)
    @Expect(mm.get("b"), [Some(1), Some(1), Some(2)])
    @Expect(mm.get("a").size, 1)
    @Expect(mm.get("a")[0].isNone())
    @Expect(mm.get("miss").size, 0)

    let it = mm.iterator()
    @Expect(mm.removeFirst("miss").isNone())
    @Expect(mm.removeAll("miss").size, 0)
    @Expect(it.next().getOrThrow()[0], "b")
    @Expect(mm.removeFirst("a").getOrThrow().isNone())
    @Expect(mm.keyCount, 1)
    @Expect(mm.keys(), ["b"])
    mmExpectCme({ => let _ = it.next() })
    mmExpectCme({ => let _ = it.next() })

    mm.add("a", Some(7))
    @Expect(mm.keys(), ["b", "a"])
    @Expect(mm.removeAll("b"), [Some(1), Some(1), Some(2)])
    @Expect(mm.size, 1)
    @Expect(mm.keyCount, 1)
}

@Test
func multiMapReentryClearAndIterator(): Unit {
    let state = MmSpyState()
    let mm = MultiMap<MmSpyKey, Int64>(4)
    let k1 = MmSpyKey(1, state)
    mm.add(k1, 10)
    let it = mm.iterator()
    state.onHash = Some({ =>
        @Expect(mm.size, 1)
        @Expect(mm.keyCount, 1)
        @Expect(mm.maxEntries, 4)
        @Expect(!mm.isEmpty)
        mmExpectState({ => let _ = mm.containsKey(k1) })
        mmExpectState({ => let _ = mm.valueCount(k1) })
        mmExpectState({ => let _ = mm.get(k1) })
        mmExpectState({ => mm.add(k1, 20) })
        mmExpectState({ => let _ = mm.removeFirst(k1) })
        mmExpectState({ => let _ = mm.removeAll(k1) })
        mmExpectState({ => mm.clear() })
        mmExpectState({ => let _ = mm.keys() })
        mmExpectState({ => let _ = mm.toArray() })
        mmExpectState({ => let _ = mm.iterator() })
        mmExpectState({ => let _ = it.next() })
    })
    let _ = mm.removeFirst(MmSpyKey(99, state))
    state.onHash = None
    @Expect(mm.accessStateForTest, 0)

    state.onHash = Some({ =>
        mmExpectState({ => let _ = mm.removeFirst(k1) })
        mmExpectState({ => mm.add(k1, 30) })
    })
    @Expect(mm.get(k1), [10])
    state.onHash = None
    @Expect(mm.accessStateForTest, 0)

    let preClearIt = mm.iterator()
    mm.clear()
    @Expect(mm.isEmpty)
    @Expect(mm.keyCount, 0)
    @Expect(mm.toArray().size, 0)
    mmExpectCme({ => let _ = preClearIt.next() })
    let emptyIt = mm.iterator()
    mm.clear()
    @Expect(emptyIt.next().isNone())
}

private func mmAddTracked(mm: MultiMap<String, MmObj>, key: String, id: Int64): WeakRef<MmObj> {
    let obj = MmObj(id)
    let wr = WeakRef(obj, CleanupPolicy.EAGER)
    mm.add(key, obj)
    wr
}

private func mmRemoveAllDropped(): (MultiMap<String, MmObj>, WeakRef<MmObj>, WeakRef<MmObj>) {
    let mm = MultiMap<String, MmObj>(4)
    let ra1 = mmAddTracked(mm, "k", 11)
    let ra2 = mmAddTracked(mm, "k", 12)
    let _ = mm.removeAll("k")
    (mm, ra1, ra2)
}

private func mmClearDropped(): (MultiMap<String, MmObj>, WeakRef<MmObj>, WeakRef<MmObj>) {
    let mm = MultiMap<String, MmObj>(4)
    let rc1 = mmAddTracked(mm, "k", 21)
    let rc2 = mmAddTracked(mm, "k", 22)
    mm.clear()
    (mm, rc1, rc2)
}

private func mmSingleRemoveFirstDropped(): (MultiMap<MmObj, MmObj>, WeakRef<MmObj>, WeakRef<MmObj>) {
    let mm = MultiMap<MmObj, MmObj>(4)
    let key = MmObj(7)
    let val = MmObj(8)
    let kr = WeakRef(key, CleanupPolicy.EAGER)
    let vr = WeakRef(val, CleanupPolicy.EAGER)
    mm.add(key, val)
    let _ = mm.removeFirst(MmObj(7))
    (mm, kr, vr)
}

private func mmAbandoned(): (Iterator<(String, MmObj)>, WeakRef<MmObj>) {
    let mm = MultiMap<String, MmObj>(4)
    let wr = mmAddTracked(mm, "k", 1)
    let staleIt = mm.iterator()
    let _ = mmAddTracked(mm, "k", 2)
    (staleIt, wr)
}

private func mmExhaustedIter(): (Iterator<(String, MmObj)>, WeakRef<MmObj>) {
    let mm = MultiMap<String, MmObj>(4)
    let wr = mmAddTracked(mm, "k", 31)
    let it = mm.iterator()
    let _ = it.next()
    let _ = it.next()
    (it, wr)
}

@Test
func multiMapWeakRefReleasesIncludingMultiValueRemoveFirst(): Unit {
    let mm = MultiMap<String, MmObj>(8)
    let r1 = mmAddTracked(mm, "k", 1)
    let r2 = mmAddTracked(mm, "k", 2)
    let r3 = mmAddTracked(mm, "k", 3)
    // Multi-value removeFirst (m >= 2) must release popped head object.
    let _ = mm.removeFirst("k")
    mmForceGc()
    @Expect(r1.value.isNone())
    @Expect(r2.value.isSome())
    @Expect(r3.value.isSome())
    @Expect(mm.size, 2)

    let (raMm, ra1, ra2) = mmRemoveAllDropped()
    mmForceGc()
    @Expect(ra1.value.isNone())
    @Expect(ra2.value.isNone())
    @Expect(raMm.isEmpty)

    let (clearMm, rc1, rc2) = mmClearDropped()
    mmForceGc()
    @Expect(rc1.value.isNone())
    @Expect(rc2.value.isNone())
    @Expect(clearMm.isEmpty)

    let (singleMm, kr, vr) = mmSingleRemoveFirstDropped()
    mmForceGc()
    @Expect(kr.value.isNone())
    @Expect(vr.value.isNone())
    @Expect(singleMm.isEmpty)

    let (doneIt, doneRef) = mmExhaustedIter()
    mmForceGc()
    @Expect(doneRef.value.isNone())
    @Expect(doneIt.next().isNone())

    let (staleIt, abRef) = mmAbandoned()
    mmForceGc()
    @Expect(abRef.value.isNone())
    mmExpectCme({ => let _ = staleIt.next() })
}

@Test
func multiMapDifferentialMatchesNaiveModel(): Unit {
    let limits: Array<Int64> = [0, 1, 3, 12]
    var rng: UInt64 = 0xC4A1_0001_5EEDu64
    for (limit in limits) {
        let mm = MultiMap<Int64, Int64>(limit)
        let modelKeys = ArrayList<Int64>()
        let modelVals = ArrayList<ArrayList<Int64>>()
        var modelTotal: Int64 = 0
        for (step in 0..1300) {
            rng = mmXorShift(rng)
            let op = Int64(rng % 4u64)
            let k = Int64((rng >> 8) % 5u64)
            var idx: Int64 = -1
            for (i in 0..modelKeys.size) {
                if (modelKeys[i] == k) { idx = i; break }
            }
            if (op <= 1) {
                if (modelTotal == limit) {
                    mmExpectState({ => mm.add(k, step) })
                } else {
                    mm.add(k, step)
                    if (idx >= 0) {
                        modelVals[idx].add(step)
                    } else {
                        modelKeys.add(k)
                        let b = ArrayList<Int64>()
                        b.add(step)
                        modelVals.add(b)
                    }
                    modelTotal++
                }
            } else if (op == 2) {
                if (idx < 0) {
                    @Expect(mm.removeFirst(k).isNone())
                } else {
                    let exp = modelVals[idx].remove(at: 0)
                    if (modelVals[idx].isEmpty()) {
                        let _ = modelKeys.remove(at: idx)
                        let _ = modelVals.remove(at: idx)
                    }
                    modelTotal--
                    @Expect(mm.removeFirst(k), Some(exp))
                }
            } else {
                if (idx < 0) {
                    @Expect(mm.removeAll(k).size, 0)
                } else {
                    let exp = modelVals[idx].toArray()
                    let _ = modelKeys.remove(at: idx)
                    let _ = modelVals.remove(at: idx)
                    modelTotal -= exp.size
                    @Expect(mm.removeAll(k), exp)
                }
            }
            if (step % 150 == 149) {
                mm.clear()
                modelKeys.clear()
                modelVals.clear()
                modelTotal = 0
            }
            if (mm.size != modelTotal || mm.keyCount != modelKeys.size) {
                @Fail("multiMap diff mismatch seed=${0xC4A1_0001_5EEDu64} limit=${limit} step=${step}")
            }
            @Expect(mm.keys(), modelKeys.toArray())
            if (step % 30 == 0) {
                var curIdx: Int64 = -1
                for (i in 0..modelKeys.size) {
                    if (modelKeys[i] == k) { curIdx = i; break }
                }
                let expVals = if (curIdx >= 0) { modelVals[curIdx].toArray() } else { Array<Int64>() }
                @Expect(mm.get(k), expVals)
                let iterPairs = ArrayList<(Int64, Int64)>()
                for (pair in mm) { iterPairs.add(pair) }
                let snap = mm.toArray()
                @Expect(iterPairs.size, snap.size)
                for (i in 0..snap.size) {
                    @Expect(iterPairs[i][0], snap[i][0])
                    @Expect(iterPairs[i][1], snap[i][1])
                }
            }
        }
    }
}
