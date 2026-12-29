package oros.collection

import std.collection.{ConcurrentModificationException, HashMap}
import std.ref.{CleanupPolicy, WeakRef}
import std.unittest.*
import std.unittest.testmacro.*

private func msXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private class MsObj <: Hashable & Equatable<MsObj> {
    let id: Int64

    init(id: Int64) {
        this.id = id
    }

    public func hashCode(): Int64 { id.hashCode() }

    public operator func ==(other: MsObj): Bool { id == other.id }
}

private class MsSpyState {
    var hashes: Int64 = 0
    var onHash: ?() -> Unit = None
}

private class MsSpyKey <: Hashable & Equatable<MsSpyKey> {
    let id: Int64
    let state: MsSpyState

    init(id: Int64, state: MsSpyState) {
        this.id = id
        this.state = state
    }

    public func hashCode(): Int64 {
        state.hashes++
        if (let Some(hook) <- state.onHash) { hook() }
        id.hashCode()
    }

    public operator func ==(other: MsSpyKey): Bool { id == other.id }
}

private func msExpectArg(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}
}

private func msExpectState(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalStateException")
    } catch (_: IllegalStateException) {}
}

private func msExpectOverflow(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected OverflowException")
    } catch (_: OverflowException) {}
}

private func msExpectCme(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

@Test
func multiSetBoundsOverflowDeltaAndPrune(): Unit {
    msExpectArg({ => let _ = MultiSet<String>(-1) })
    msExpectArg({ => let _ = MultiSet<String>(Int64.Min) })

    let spyState = MsSpyState()
    let spy = MsSpyKey(1, spyState)
    let zero = MultiSet<MsSpyKey>(0)
    @Expect(!zero.contains(spy))
    @Expect(zero.count(spy), 0)
    @Expect(zero.add(spy, delta: 0), 0)
    @Expect(zero.remove(spy, delta: 0), 0)
    @Expect(zero.remove(spy), 0)
    @Expect(zero.removeAll(spy), 0)
    msExpectState({ => let _ = zero.add(spy) })
    @Expect(spyState.hashes, 0)

    let ms = MultiSet<String>(2)
    msExpectArg({ => let _ = ms.add("a", delta: -1) })
    msExpectArg({ => let _ = ms.remove("a", delta: -1) })
    @Expect(ms.add("a", delta: 3), 3)
    @Expect(ms.add("b", delta: 1), 1)
    let msSnap = ms.toArray()
    @Expect(msSnap.size, 2)
    let msSeen = HashMap<String, Int64>()
    for ((item, c) in msSnap) { msSeen.add(item, c) }
    @Expect(msSeen.get("a"), Some(3))
    @Expect(msSeen.get("b"), Some(1))
    msSnap[0] = ("tampered", 999)
    @Expect(ms.count("a"), 3)
    @Expect(ms.count("b"), 1)
    let walkIt = ms.iterator()
    let walked = HashMap<String, Int64>()
    while (let Some((item, c)) <- walkIt.next()) { walked.add(item, c) }
    @Expect(walked.size, 2)
    @Expect(walked.get("a"), Some(3))
    @Expect(walked.get("b"), Some(1))
    @Expect(walkIt.next().isNone())
    @Expect(walkIt.next().isNone())
    let it = ms.iterator()
    @Expect(ms.add("a", delta: 0), 3)
    @Expect(ms.add("c", delta: 0), 0)
    @Expect(ms.remove("a", delta: 0), 0)
    msExpectState({ => let _ = ms.add("c") })
    @Expect(it.next().isSome())
    @Expect(ms.remove("a", delta: 2), 2)
    msExpectCme({ => let _ = it.next() })
    msExpectCme({ => let _ = it.next() })
    @Expect(ms.count("a"), 1)
    @Expect(ms.totalCount, 2)
    @Expect(ms.remove("a", delta: 5), 1)
    @Expect(ms.distinctSize, 1)
    @Expect(!ms.contains("a"))
    @Expect(ms.add("c", delta: 4), 4)
    @Expect(ms.removeAll("c"), 4)
    @Expect(ms.removeAll("c"), 0)

    let preClearIt = ms.iterator()
    ms.clear()
    @Expect(ms.isEmpty)
    @Expect(ms.distinctSize, 0)
    @Expect(ms.totalCount, 0)
    @Expect(ms.toArray().size, 0)
    msExpectCme({ => let _ = preClearIt.next() })
    let emptyIt = ms.iterator()
    ms.clear()
    @Expect(emptyIt.next().isNone())

    // OverflowException must trigger before maxDistinct and key callback.
    let ov = MultiSet<MsSpyKey>(1)
    let ovState = MsSpyState()
    let k1 = MsSpyKey(1, ovState)
    let k2 = MsSpyKey(2, ovState)
    @Expect(ov.add(k1, delta: Int64.Max - 1), Int64.Max - 1)
    let hBefore = ovState.hashes
    msExpectOverflow({ => let _ = ov.add(k2, delta: 2) })
    @Expect(ovState.hashes, hBefore)
    @Expect(ov.totalCount, Int64.Max - 1)
    @Expect(ov.add(k1, delta: 1), Int64.Max)
    msExpectOverflow({ => let _ = ov.add(k1, delta: 1) })
}

@Test
func multiSetSequentialReadsFollowMovedAndReusedRows(): Unit {
    let bag = MultiSet<Int32>(4)
    for (i in 1..5) { @Expect(bag.add(Int32(i), delta: i), i) }
    let it = bag.iterator()
    @Expect(bag.count(1), 1)
    @Expect(bag.count(2), 2)
    @Expect(bag.count(3), 3)
    @Expect(it.next().isSome())
    @Expect(bag.removeAll(2), 2)
    @Expect(bag.count(4), 4)
    @Expect(bag.count(2), 0)
    @Expect(bag.add(5, delta: 7), 7)
    @Expect(bag.count(5), 7)
    @Expect(bag.count(3), 3)
    @Expect(bag.totalCount, 15)
}

@Test
func multiSetReentryAndWeakRefRelease(): Unit {
    let state = MsSpyState()
    let ms = MultiSet<MsSpyKey>(4)
    let k1 = MsSpyKey(1, state)
    @Expect(ms.add(k1), 1)
    let it = ms.iterator()
    state.onHash = Some({ =>
        @Expect(ms.distinctSize, 1)
        @Expect(ms.totalCount, 1)
        @Expect(ms.maxDistinct, 4)
        @Expect(!ms.isEmpty)
        msExpectState({ => let _ = ms.contains(k1) })
        msExpectState({ => let _ = ms.count(k1) })
        msExpectState({ => let _ = ms.add(k1, delta: 0) })
        msExpectState({ => let _ = ms.remove(k1) })
        msExpectState({ => let _ = ms.removeAll(k1) })
        msExpectState({ => ms.clear() })
        msExpectState({ => let _ = ms.toArray() })
        msExpectState({ => let _ = ms.iterator() })
        msExpectState({ => let _ = it.next() })
    })
    let _ = ms.remove(MsSpyKey(99, state))
    state.onHash = None
    @Expect(ms.accessStateForTest, 0)

    let pending = ms.iterator()
    @Expect(refEq(it.next().getOrThrow()[0], k1))
    @Expect(refEq(pending.next().getOrThrow()[0], k1))
    @Expect(it.next().isNone())
    @Expect(ms.add(k1), 2)
    @Expect(it.next().isNone())
    msExpectCme({ => let _ = pending.next() })
    msExpectCme({ => let _ = pending.next() })

    let (prunedMs, prRef) = msPrunedByRemove()
    forceCollectionGc(prunedMs)
    @Expect(prRef.value.isNone())
    @Expect(prunedMs.isEmpty)

    let (raMs, raRef) = msRemovedAll()
    forceCollectionGc(raMs)
    @Expect(raRef.value.isNone())
    @Expect(raMs.isEmpty)

    let (clearMs, clrRef) = msCleared()
    forceCollectionGc(clearMs)
    @Expect(clrRef.value.isNone())
    @Expect(clearMs.isEmpty)

    let (doneIt, doneRef) = msExhaustedIter()
    forceCollectionGc(doneIt)
    @Expect(doneRef.value.isNone())
    @Expect(doneIt.next().isNone())

    // Once a stale iterator observes CME, it drops `inner = None` and releases the old HashMap bucket array.
    let (staleIt, abRef) = msAbandoned()
    msExpectCme({ => let _ = staleIt.next() })
    msExpectCme({ => let _ = staleIt.next() })
    forceCollectionGc(staleIt)
    @Expect(abRef.value.isNone())
}

private func msAddTracked(ms: MultiSet<MsObj>, id: Int64): WeakRef<MsObj> {
    let obj = MsObj(id)
    let wr = WeakRef(obj, CleanupPolicy.EAGER)
    let _ = ms.add(obj)
    wr
}

private func msPrunedByRemove(): (MultiSet<MsObj>, WeakRef<MsObj>) {
    let ms = MultiSet<MsObj>(4)
    let wr = msAddTracked(ms, 10)
    let _ = ms.remove(MsObj(10))
    (ms, wr)
}

private func msRemovedAll(): (MultiSet<MsObj>, WeakRef<MsObj>) {
    let ms = MultiSet<MsObj>(4)
    let wr = msAddTracked(ms, 11)
    let _ = ms.removeAll(MsObj(11))
    (ms, wr)
}

private func msCleared(): (MultiSet<MsObj>, WeakRef<MsObj>) {
    let ms = MultiSet<MsObj>(4)
    let wr = msAddTracked(ms, 12)
    ms.clear()
    (ms, wr)
}

private func msExhaustedIter(): (Iterator<(MsObj, Int64)>, WeakRef<MsObj>) {
    let ms = MultiSet<MsObj>(4)
    let wr = msAddTracked(ms, 13)
    let it = ms.iterator()
    let _ = it.next()
    let _ = it.next()
    (it, wr)
}

private func msAbandoned(): (Iterator<(MsObj, Int64)>, WeakRef<MsObj>) {
    let ms = MultiSet<MsObj>(4)
    let wr = msAddTracked(ms, 1)
    let staleIt = ms.iterator()
    let _ = msAddTracked(ms, 2)
    (staleIt, wr)
}

@Test
func multiSetStringGrowthOverflowAndPruning(): Unit {
    let bag = MultiSet<String>(301)
    for (i in 0..300) { let _ = bag.add("键${i}", delta: i + 1) }
    let remaining = Int64.Max - bag.totalCount
    @Expect(bag.add("", delta: remaining), remaining)
    let it = bag.iterator()
    msExpectOverflow({ => let _ = bag.add("overflow") })
    @Expect(bag.add("", delta: 0), remaining)
    @Expect(it.next().isSome())
    @Expect(bag.removeAll(""), remaining)
    msExpectCme({ => let _ = it.next() })
    for (i in 0..300:2) { @Expect(bag.removeAll("键${i}"), i + 1) }
    @Expect(bag.distinctSize, 150)
    for (i in 1..300:2) { @Expect(bag.count("键${i}"), i + 1) }
    bag.clear()
    @Expect(bag.totalCount, 0)
    @Expect(bag.add(""), 1)
}

@Test
func multiSetDifferentialMatchesHashMapModel(): Unit {
    let limits: Array<Int64> = [0, 1, 3, 12]
    var rng: UInt64 = 0xC4A2_0001_5EEDu64
    for (limit in limits) {
        let ms = MultiSet<Int64>(limit)
        let model = HashMap<Int64, Int64>()
        var modelTotal: Int64 = 0
        for (_ in 0..1300) {
            rng = msXorShift(rng)
            let op = Int64(rng % 4u64)
            let k = Int64((rng >> 8) % UInt64(limit + 3))
            let delta = Int64((rng >> 16) % 4u64)
            if (op == 0) {
                if (delta > 0 && !model.contains(k) && model.size == limit) {
                    msExpectState({ => let _ = ms.add(k, delta: delta) })
                } else {
                    let prev = match (model.get(k)) { case Some(c) => c; case None => 0 }
                    let exp = prev + delta
                    @Expect(ms.add(k, delta: delta), exp)
                    if (delta > 0) {
                        model.add(k, exp)
                        modelTotal += delta
                    }
                }
            } else if (op == 1) {
                match (model.get(k)) {
                    case None => @Expect(ms.remove(k, delta: delta), 0)
                    case Some(prev) =>
                        if (delta == 0) {
                            @Expect(ms.remove(k, delta: 0), 0)
                        } else if (prev <= delta) {
                            @Expect(ms.remove(k, delta: delta), prev)
                            let _ = model.remove(k)
                            modelTotal -= prev
                        } else {
                            @Expect(ms.remove(k, delta: delta), delta)
                            model.add(k, prev - delta)
                            modelTotal -= delta
                        }
                }
            } else if (op == 2) {
                match (model.remove(k)) {
                    case Some(prev) =>
                        @Expect(ms.removeAll(k), prev)
                        modelTotal -= prev
                    case None => @Expect(ms.removeAll(k), 0)
                }
            } else {
                let exp = match (model.get(k)) { case Some(c) => c; case None => 0 }
                @Expect(ms.count(k), exp)
            }
            @Expect(ms.distinctSize, model.size)
            @Expect(ms.totalCount, modelTotal)
        }
    }
}
