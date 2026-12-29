package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}
import std.unittest.*
import std.unittest.testmacro.*

private func mmXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private class MmObj <: Hashable & Equatable<MmObj> {
    let id: Int64

    init(id: Int64) {
        this.id = id
    }

    public func hashCode(): Int64 { id.hashCode() }

    public operator func ==(other: MmObj): Bool { id == other.id }
}

private struct MmCollision <: Hashable & Equatable<MmCollision> {
    let id: Int64

    init(id: Int64) { this.id = id }

    public func hashCode(): Int64 { -1 }
    public operator func ==(other: MmCollision): Bool { id == other.id }
}

@Test
func multiMapCollisionsSurviveReuseGrowthAndBucketShrink(): Unit {
    let map = MultiMap<MmCollision, Int64>(256)
    for (i in 0..16) { map.add(MmCollision(i), i) }
    for (i in [0, 7, 15]) {
        let removed = map.removeAll(MmCollision(i))
        @Expect(removed[0], i)
        removed[0] = -1
    }
    for (i in 16..130) { map.add(MmCollision(i), i) }
    for (i in 1..130) {
        if (i != 7 && i != 15) { @Expect(map.get(MmCollision(i))[0], i) }
    }
    let keys = map.keys()
    @Expect(keys[0].id, 1)
    @Expect(keys[13].id, 16)
    let key = MmCollision(7)
    for (i in 0..40) { map.add(key, i) }
    let snapshot = map.get(key)
    for (i in 0..39) { @Expect(map.removeFirst(key), Some(i)) }
    @Expect(map.get(key)[0], 39)
    @Expect(snapshot[0], 0)
    @Expect(map.keys()[map.keyCount - 1].id, 7)
}

@Test
func multiMapIntegerSnapshotsSurvivePromotionAndRowReuse(): Unit {
    let map = MultiMap<Int32, UInt64>(160)
    for (i in 0..8) { map.add(1, UInt64(i)) }
    let full = map.get(1)
    full[0] = UInt64.Max
    @Expect(map.get(1)[0], 0u64)
    map.add(1, UInt64.Max)
    for (i in 2..40) { map.add(Int32(i), UInt64(i)) }
    for (i in 1..10) { map.add(39, UInt64(i)) }
    @Expect(map.removeFirst(1), Some(0u64))
    @Expect(map.valueCount(1), 8)
    @Expect(map.get(1)[7], UInt64.Max)
    let detached = map.removeAll(1)
    map.add(40, 77)
    @Expect(detached[0], 1u64)
    detached[0] = 88
    @Expect(map.get(40), [77u64])
    @Expect(map.removeFirst(39), Some(39u64))
    @Expect(map.removeFirst(39), Some(1u64))
    map.add(39, 10)
    @Expect(map.removeAll(39), [2u64, 3, 4, 5, 6, 7, 8, 9, 10])
    @Expect(map.keys()[map.keyCount - 1], 40i32)
    @Expect(map.size, 38)
}

@Test
func multiMapPartialIntegerGroupDetachesBeforeReuse(): Unit {
    let map = MultiMap<String, UInt32>(3)
    map.add("a", UInt32.Max)
    map.add("a", 0)
    let partial = map.removeAll("a")
    map.add("b", 1)
    map.add("b", 2)
    @Expect(partial, [UInt32.Max, 0u32])
    partial[1] = 99
    @Expect(map.get("b"), [1u32, 2u32])
    @Expect(map.removeFirst("b"), Some(1u32))
    @Expect(map.removeFirst("b"), Some(2u32))
    @Expect(map.isEmpty)
}

private class MmSpyState {
    var hashes: Int64 = 0
    var onHash: ?() -> Unit = None
    var onEqual: ?() -> Unit = None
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

    public operator func ==(other: MmSpyKey): Bool {
        if (let Some(hook) <- state.onEqual) { hook() }
        id == other.id
    }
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
    @Expect(mm.get(MmSpyKey(2, state)).isEmpty())
    state.onHash = None
    let k2 = MmSpyKey(2, state)
    mm.add(k2, 20)
    state.onEqual = Some({ =>
        state.onEqual = None
        @Expect(mm.get(k1), [10])
    })
    @Expect(mm.get(k1), [10])
    @Expect(state.onEqual.isNone())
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

private func mmOverwriteDetached(size: Int64, drop: Int64): (Iterator<MmObj>, WeakRef<MmObj>) {
    let map = MultiMap<String, MmObj>(64)
    let item = MmObj(42)
    let weak = WeakRef(item, CleanupPolicy.EAGER)
    for (_ in 0..size) { map.add("k", item) }
    for (_ in 0..drop) { let _ = map.removeFirst("k") }
    let removed = map.removeAll("k")
    for (i in 0..removed.size) { removed[i] = MmObj(i) }
    (removed.iterator(), weak)
}

@Test
func multiMapDetachedArrayReleasesOverwrittenReferences(): Unit {
    // Keep the result alive, not the producer frame. Include full buckets and a 32-to-16 shrink.
    for ((size, drop) in [(1, 0), (7, 0), (8, 0), (9, 0), (16, 0), (17, 9)]) {
        let released = observeIteratorOwner({ => mmOverwriteDetached(size, drop) }, { it =>
            for (i in 0..(size - drop)) { @Expect(it.next().getOrThrow().id, i) }
            @Expect(it.next().isNone())
        })
        @Expect(released, true)
    }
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
    forceCollectionGc(mm)
    @Expect(r1.value.isNone())
    @Expect(r2.value.isSome())
    @Expect(r3.value.isSome())
    @Expect(mm.size, 2)

    let (raMm, ra1, ra2) = mmRemoveAllDropped()
    forceCollectionGc(raMm)
    @Expect(ra1.value.isNone())
    @Expect(ra2.value.isNone())
    @Expect(raMm.isEmpty)

    let (clearMm, rc1, rc2) = mmClearDropped()
    forceCollectionGc(clearMm)
    @Expect(rc1.value.isNone())
    @Expect(rc2.value.isNone())
    @Expect(clearMm.isEmpty)

    let (singleMm, kr, vr) = mmSingleRemoveFirstDropped()
    forceCollectionGc(singleMm)
    @Expect(kr.value.isNone())
    @Expect(vr.value.isNone())
    @Expect(singleMm.isEmpty)

    let (doneIt, doneRef) = mmExhaustedIter()
    forceCollectionGc(doneIt)
    @Expect(doneRef.value.isNone())
    @Expect(doneIt.next().isNone())

    let (staleIt, abRef) = mmAbandoned()
    forceCollectionGc(staleIt)
    @Expect(abRef.value.isNone())
    mmExpectCme({ => let _ = staleIt.next() })
}

@Test
func multiMapStringIndexDistinguishesCollidingLongKeys(): Unit {
    let index = StringIndex(32)
    // Inject a shared hash directly, including a missing key of the same byte length.
    let hash: Int64 = 17
    for (n in 0..20) {
        index.reserveRow()
        index.append("common-prefix-${100 + n}", hash)
    }
    @Expect(index.find("common-prefix-123", hash), -1)
    index.remove(index.find("common-prefix-103", hash))
    @Expect(index.find("common-prefix-103", hash), -1)
    for (n in 0..20) {
        if (n == 3) { continue }
        let key = "common-prefix-${100 + n}"
        let row = index.find(key, hash)
        @Expect(row >= 0)
        @Expect(index.keys[row], key)
    }
}

@Test
func multiMapStringPromotedBucketsAndPaddedKeys(): Unit {
    let map = MultiMap<String, String>(128)
    let keys = ["", "\u{0}", "a", "a\u{0}", "12345678", "12345678a", "12345678b", "中文文本"]
    for (key in keys) { map.add(key, key) }
    for (i in 0..40) { map.add("a", "v${i}") }
    @Expect(map.keys(), keys)
    @Expect(map.valueCount("a"), 41)
    @Expect(map.removeFirst("a"), Some("a"))
    let values = map.removeAll("a")
    @Expect(values, Array<String>(40, { i => "v${i}" }))
    map.add("a", "replacement")
    values[0] = "changed"
    @Expect(map.get("a"), ["replacement"])
    for (key in keys) {
        if (key != "a") { @Expect(map.get(key), [key]) }
    }
}

@Test
func multiMapStringHintSurvivesMovedRowsAndSharedPrefixes(): Unit {
    let map = MultiMap<String, String>(64)
    let empty = map.iterator()
    let keys = ["abcdefghX", "abcdefghY", "abcdefg\u{0}", "abcdefg\u{1}", "一二三", "一二四"]
    for (key in keys) { map.add(key, "0") }
    mmExpectCme({ => let _ = empty.next() })
    for (i in [0, 0, 1, 3, 2, 5, 4, 4]) { map.add(keys[i], "${i}") }
    @Expect(map.get(keys[0]), ["0", "0", "0"])
    @Expect(map.get(keys[1]), ["0", "1"])
    @Expect(map.get(keys[4]), ["0", "4", "4"])
    for (i in [4, 0, 5, 1, 2]) {
        let before = map.get(keys[i])
        @Expect(map.removeAll(keys[i]), before)
        @Expect(!map.containsKey(keys[i]))
    }
    @Expect(map.keys(), [keys[3]])
    @Expect(map.removeFirst(keys[3]), Some("0"))
    @Expect(map.removeFirst(keys[3]), Some("3"))
    @Expect(map.isEmpty)
    map.add("", "last")
    @Expect(map.keys(), [""])
    @Expect(map.iterator().next().getOrThrow()[1], "last")
}

@Test
func multiMapStringOrderSurvivesSwapRemoval(): Unit {
    let map = MultiMap<String, String>(302)
    for (i in 0..300) { map.add("键${i}", "值${i}") }
    map.add("", "")
    map.add("", "尾")
    let it = map.iterator()
    mmExpectState({ => map.add("", "overflow") })
    @Expect(map.removeFirst("absent").isNone())
    let (firstKey, firstValue) = it.next().getOrThrow()
    @Expect(firstKey, "键0")
    @Expect(firstValue, "值0")
    let copy = map.get("")
    copy[0] = "changed"
    @Expect(map.removeFirst(""), Some(""))
    mmExpectCme({ => let _ = it.next() })
    for (i in 0..300:2) { @Expect(map.removeAll("键${i}"), ["值${i}"]) }
    map.add("键0", "重插")
    @Expect(map.valueCount(""), 1)
    @Expect(map.containsKey("键0"))
    let keys = map.keys()
    let pairs = map.toArray()
    var cursor = 0
    for ((key, value) in map) {
        @Expect(key, keys[cursor])
        @Expect(pairs[cursor][0], key)
        @Expect(pairs[cursor][1], value)
        if (cursor < 150) { @Expect(key, "键${cursor * 2 + 1}") }
        cursor++
    }
    @Expect(cursor, 152)
    @Expect(pairs[150][0], "")
    @Expect(pairs[150][1], "尾")
    @Expect(pairs[151][0], "键0")
    @Expect(pairs[151][1], "重插")
    map.clear()
    @Expect(map.isEmpty)
    @Expect(map.keyCount, 0)
}

@Test
func multiMapRehashPreservesReusedRows(): Unit {
    let map = MultiMap<Int64, Int64>(300)
    for (key in 0..24) { map.add(key, key) }
    for (key in 0..12) { @Expect(map.removeFirst(key), Some(key)) }
    for (key in 24..212) { map.add(key, key) }
    @Expect(map.keys(), Array<Int64>(200, { i => i + 12 }))
    for (key in 12..212) { @Expect(map.get(key), [key]) }
    for (key in 12..212) { @Expect(map.removeAll(key), [key]) }
    @Expect(map.isEmpty)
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
