package oros.collection

import std.collection.{ConcurrentModificationException, HashMap}
import std.ref.{CleanupPolicy, WeakRef}
import std.unittest.*
import std.unittest.testmacro.*

private func bmXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private class BmObj <: Hashable & Equatable<BmObj> {
    let id: Int64
    let tag: String

    init(id: Int64, tag: String) {
        this.id = id
        this.tag = tag
    }

    public func hashCode(): Int64 { id.hashCode() }

    public operator func ==(other: BmObj): Bool { id == other.id }
}

private class BmSpyState {
    var hashes: Int64 = 0
    var failOnHash: Int64 = -1
    var onHash: ?() -> Unit = None
}

private class BmSpyVal <: Hashable & Equatable<BmSpyVal> {
    let id: Int64
    let state: BmSpyState

    init(id: Int64, state: BmSpyState) {
        this.id = id
        this.state = state
    }

    public func hashCode(): Int64 {
        state.hashes++
        if (state.failOnHash == state.hashes) {
            throw BmProbeException("hash boom")
        }
        if (let Some(hook) <- state.onHash) { hook() }
        id.hashCode()
    }

    public operator func ==(other: BmSpyVal): Bool { id == other.id }
}

private class BmProbeException <: Exception {
    init(message: String) { super(message) }
}

private func bmExpectArg(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}
}

private func bmExpectState(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalStateException")
    } catch (_: IllegalStateException) {}
}

private func bmExpectCme(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

@Test
func biMapBijectionConflictOptionAndRollback(): Unit {
    bmExpectArg({ => let _ = BiMap<String, Int64>(-1) })
    bmExpectArg({ => let _ = BiMap<String, Int64>(Int64.Min) })

    let vState = BmSpyState()
    let zero = BiMap<String, BmSpyVal>(0)
    let spyV = BmSpyVal(1, vState)
    @Expect(!zero.containsKey("a"))
    @Expect(!zero.containsValue(spyV))
    @Expect(zero.get("a").isNone())
    @Expect(zero.getKey(spyV).isNone())
    @Expect(zero.removeKey("a").isNone())
    @Expect(zero.removeValue(spyV).isNone())
    bmExpectState({ => let _ = zero.put("a", spyV) })
    @Expect(vState.hashes, 0)

    let bm = BiMap<BmObj, BmObj>(2)
    let k1 = BmObj(1, "k1")
    let k2 = BmObj(2, "k2")
    let v1 = BmObj(10, "v1")
    let v2 = BmObj(20, "v2")
    let v3 = BmObj(30, "v3")
    @Expect(bm.put(k1, v1).isNone())
    @Expect(bm.put(k2, v2).isNone())
    @Expect(bm.size, 2)

    // Same binding is a no-op and does not invalidate iterators.
    let it = bm.iterator()
    @Expect(bm.put(BmObj(1, "dup"), BmObj(10, "dup")).getOrThrow().tag, "v1")
    @Expect(it.next().isSome())

    // Value conflict on existing or new key throws without mutating.
    bmExpectState({ => let _ = bm.put(k1, v2) })
    bmExpectState({ => let _ = bm.put(BmObj(3, "k3"), v2) })
    @Expect(bm.get(k1).getOrThrow().tag, "v1")
    @Expect(bm.getKey(v2).getOrThrow().tag, "k2")

    // Replacing existing key's value on a full map preserves original key identity.
    @Expect(bm.put(BmObj(1, "k1-dup"), v3).getOrThrow().tag, "v1")
    bmExpectCme({ => let _ = it.next() })
    bmExpectCme({ => let _ = it.next() })
    @Expect(bm.getKey(v3).getOrThrow().tag, "k1")
    @Expect(bm.getKey(v1).isNone())
    @Expect(bm.get(k1).getOrThrow().tag, "v3")
    let bmSnap = bm.toArray()
    @Expect(bmSnap.size, 2)
    let bmSeen = HashMap<Int64, Int64>()
    for ((k, v) in bmSnap) { bmSeen.add(k.id, v.id) }
    @Expect(bmSeen.get(1), Some(30))
    @Expect(bmSeen.get(2), Some(20))
    bmSnap[0] = (BmObj(99, "tampered"), BmObj(99, "tampered"))
    @Expect(bm.get(k1).getOrThrow().tag, "v3")
    @Expect(bm.get(k2).getOrThrow().tag, "v2")
    let walkIt = bm.iterator()
    let walked = HashMap<Int64, Int64>()
    while (let Some((k, v)) <- walkIt.next()) { walked.add(k.id, v.id) }
    @Expect(walked.size, 2)
    @Expect(walked.get(1), Some(30))
    @Expect(walked.get(2), Some(20))
    @Expect(walkIt.next().isNone())
    @Expect(walkIt.next().isNone())
    let preClearIt = bm.iterator()
    bm.clear()
    @Expect(bm.isEmpty)
    @Expect(bm.toArray().size, 0)
    bmExpectCme({ => let _ = preClearIt.next() })
    let emptyIt = bm.iterator()
    bm.clear()
    @Expect(emptyIt.next().isNone())

    // Option<Int64> distinguishes stored None from absent None.
    let opt = BiMap<Option<Int64>, Option<Int64>>(2)
    @Expect(opt.put(None, None).isNone())
    @Expect(opt.containsKey(None))
    @Expect(opt.containsValue(None))
    @Expect(opt.get(None).getOrThrow().isNone())
    @Expect(opt.getKey(None).getOrThrow().isNone())
    @Expect(opt.get(Some(1)).isNone())
    @Expect(opt.removeValue(None).getOrThrow().isNone())
    @Expect(opt.isEmpty)

    // Both indexes must stay unchanged if checking the new value fails.
    let rbState = BmSpyState()
    let rb = BiMap<String, BmSpyVal>(4)
    let rv1 = BmSpyVal(1, rbState)
    let rv2 = BmSpyVal(2, rbState)
    @Expect(rb.put("a", rv1).isNone())
    let live = rb.iterator()
    rbState.failOnHash = rbState.hashes + 1
    try {
        let _ = rb.put("b", rv2)
        @Fail("Expected value hash failure before insertion")
    } catch (_: BmProbeException) {}
    rbState.failOnHash = -1
    @Expect(rb.accessStateForTest, 0)
    @Expect(rb.size, 1)
    @Expect(rb.get("b").isNone())
    @Expect(!rb.containsValue(rv2))
    @Expect(rb.get("a").getOrThrow().id, 1)
    @Expect(rb.getKey(rv1), Some("a"))

    // Replacement likewise validates the proposed value before touching the old row.
    let rv3 = BmSpyVal(3, rbState)
    rbState.failOnHash = rbState.hashes + 1
    try {
        let _ = rb.put("a", rv3)
        @Fail("Expected value hash failure before replacement")
    } catch (_: BmProbeException) {}
    rbState.failOnHash = -1
    @Expect(rb.accessStateForTest, 0)
    @Expect(rb.size, 1)
    @Expect(rb.get("a").getOrThrow().id, 1)
    @Expect(rb.getKey(rv1), Some("a"))
    @Expect(rb.getKey(rv3).isNone())
    @Expect(live.next().getOrThrow()[0], "a")
    @Expect(rb.put("a", rv3).getOrThrow().id, 1)
    bmExpectCme({ => let _ = live.next() })
    @Expect(rb.getKey(rv1).isNone())
    @Expect(rb.getKey(rv3), Some("a"))
}

@Test
func biMapReentryAndWeakRefRelease(): Unit {
    let state = BmSpyState()
    let bm = BiMap<String, BmSpyVal>(4)
    let v1 = BmSpyVal(1, state)
    @Expect(bm.put("a", v1).isNone())
    let it = bm.iterator()
    state.onHash = Some({ =>
        @Expect(bm.size, 1)
        @Expect(bm.maxSize, 4)
        @Expect(!bm.isEmpty)
        bmExpectState({ => let _ = bm.containsKey("a") })
        bmExpectState({ => let _ = bm.containsValue(v1) })
        bmExpectState({ => let _ = bm.get("a") })
        bmExpectState({ => let _ = bm.getKey(v1) })
        bmExpectState({ => let _ = bm.put("b", v1) })
        bmExpectState({ => let _ = bm.removeKey("a") })
        bmExpectState({ => let _ = bm.removeValue(v1) })
        bmExpectState({ => bm.clear() })
        bmExpectState({ => let _ = bm.toArray() })
        bmExpectState({ => let _ = bm.iterator() })
        bmExpectState({ => let _ = it.next() })
    })
    let _ = bm.removeValue(BmSpyVal(99, state))
    state.onHash = None
    @Expect(bm.accessStateForTest, 0)

    // Only observing None ends iteration; yielding the last pair still leaves a live iterator.
    let pending = bm.iterator()
    @Expect(refEq(it.next().getOrThrow()[1], v1))
    @Expect(refEq(pending.next().getOrThrow()[1], v1))
    @Expect(it.next().isNone())
    bm.clear()
    @Expect(it.next().isNone())
    bmExpectCme({ => let _ = pending.next() })
    bmExpectCme({ => let _ = pending.next() })

    // Replacing value releases old value while keeping original key live.
    let (repBm, repK, repOldV) = bmReplacedOnlyWeakRefs()
    forceCollectionGc(repBm)
    @Expect(repOldV.value.isNone())
    @Expect(repK.value.isSome())
    @Expect(repBm.size, 1)

    let (rkBm, rk, rv) = bmRemovedByKey()
    forceCollectionGc(rkBm)
    @Expect(rk.value.isNone())
    @Expect(rv.value.isNone())
    @Expect(rkBm.isEmpty)

    let (rvBm, rvk, rvv) = bmRemovedByValue()
    forceCollectionGc(rvBm)
    @Expect(rvk.value.isNone())
    @Expect(rvv.value.isNone())
    @Expect(rvBm.isEmpty)

    let (clrBm, clrK, clrV) = bmCleared()
    forceCollectionGc(clrBm)
    @Expect(clrK.value.isNone())
    @Expect(clrV.value.isNone())
    @Expect(clrBm.isEmpty)

    let (doneIt, doneK, doneV) = bmExhaustedIter()
    forceCollectionGc(doneIt)
    @Expect(doneK.value.isNone())
    @Expect(doneV.value.isNone())
    @Expect(doneIt.next().isNone())

    // Once a stale iterator observes CME, it drops `inner = None` and releases the old HashMap bucket array.
    let (staleIt, abK, abV) = bmAbandoned()
    bmExpectCme({ => let _ = staleIt.next() })
    bmExpectCme({ => let _ = staleIt.next() })
    forceCollectionGc(staleIt)
    @Expect(abK.value.isNone())
    @Expect(abV.value.isNone())
}

private func bmPutTracked(bm: BiMap<BmObj, BmObj>, kId: Int64, vId: Int64): (WeakRef<BmObj>, WeakRef<BmObj>) {
    let k = BmObj(kId, "k")
    let v = BmObj(vId, "v")
    let kr = WeakRef(k, CleanupPolicy.EAGER)
    let vr = WeakRef(v, CleanupPolicy.EAGER)
    let _ = bm.put(k, v)
    (kr, vr)
}

private func bmReplacedOnlyWeakRefs(): (BiMap<BmObj, BmObj>, WeakRef<BmObj>, WeakRef<BmObj>) {
    let bm = BiMap<BmObj, BmObj>(4)
    let (kr, vr) = bmPutTracked(bm, 1, 10)
    let _ = bm.put(BmObj(1, "k"), BmObj(20, "v2"))
    (bm, kr, vr)
}

private func bmRemovedByKey(): (BiMap<BmObj, BmObj>, WeakRef<BmObj>, WeakRef<BmObj>) {
    let bm = BiMap<BmObj, BmObj>(4)
    let (kr, vr) = bmPutTracked(bm, 1, 10)
    let _ = bm.removeKey(BmObj(1, "k"))
    (bm, kr, vr)
}

private func bmRemovedByValue(): (BiMap<BmObj, BmObj>, WeakRef<BmObj>, WeakRef<BmObj>) {
    let bm = BiMap<BmObj, BmObj>(4)
    let (kr, vr) = bmPutTracked(bm, 2, 20)
    let _ = bm.removeValue(BmObj(20, "v"))
    (bm, kr, vr)
}

private func bmCleared(): (BiMap<BmObj, BmObj>, WeakRef<BmObj>, WeakRef<BmObj>) {
    let bm = BiMap<BmObj, BmObj>(4)
    let (kr, vr) = bmPutTracked(bm, 3, 30)
    bm.clear()
    (bm, kr, vr)
}

private func bmExhaustedIter(): (Iterator<(BmObj, BmObj)>, WeakRef<BmObj>, WeakRef<BmObj>) {
    let bm = BiMap<BmObj, BmObj>(4)
    let (kr, vr) = bmPutTracked(bm, 4, 40)
    let it = bm.iterator()
    let _ = it.next()
    let _ = it.next()
    (it, kr, vr)
}

private func bmAbandoned(): (Iterator<(BmObj, BmObj)>, WeakRef<BmObj>, WeakRef<BmObj>) {
    let bm = BiMap<BmObj, BmObj>(4)
    let (kr, vr) = bmPutTracked(bm, 1, 10)
    let staleIt = bm.iterator()
    let _ = bmPutTracked(bm, 2, 20)
    (staleIt, kr, vr)
}

@Test
func biMapStringRowsStayPairedAcrossGrowthAndRemoval(): Unit {
    let map = BiMap<String, String>(301)
    let _ = map.put("", "零")
    for (i in 0..300) { let _ = map.put("键${i}", "v${i}") }
    let it = map.iterator()
    bmExpectState({ => let _ = map.put("键3", "v4") })
    bmExpectState({ => let _ = map.put("overflow", "new") })
    @Expect(map.put("", "零"), Some("零"))
    @Expect(it.next().isSome())
    @Expect(map.put("", ""), Some("零"))
    bmExpectCme({ => let _ = it.next() })
    @Expect(map.getKey("零"), None<String>)
    @Expect(map.getKey(""), Some(""))
    for (i in 0..300:3) {
        @Expect(map.removeKey("键${i}"), Some("v${i}"))
        @Expect(map.removeValue("v${i + 1}"), Some("键${i + 1}"))
    }
    @Expect(map.size, 101)
    let snapshot = map.toArray()
    for ((k, v) in map) {
        @Expect(map.getKey(v), Some(k))
        @Expect(map.get(k), Some(v))
    }
    for (i in 2..300:3) {
        @Expect(map.containsKey("键${i}"))
        @Expect(map.containsValue("v${i}"))
    }
    map.clear()
    @Expect(map.isEmpty)
    @Expect(snapshot.size, 101)
    @Expect(map.put("键1", "v1").isNone())
}

@Test
func biMapDifferentialMatchesDualHashMapModel(): Unit {
    let limits: Array<Int64> = [0, 1, 2, 5]
    var rng: UInt64 = 0xC4B1_0001_5EEDu64
    for (limit in limits) {
        let bm = BiMap<Int64, Int64>(limit)
        let fwd = HashMap<Int64, Int64>()
        let rev = HashMap<Int64, Int64>()
        for (_ in 0..1300) {
            rng = bmXorShift(rng)
            let op = Int64(rng % 4u64)
            let k = Int64((rng >> 8) % UInt64(limit + 3))
            let v = Int64((rng >> 16) % UInt64(limit + 3))
            if (op == 0) {
                match (fwd.get(k)) {
                    case Some(oldV) =>
                        if (let Some(otherK) <- rev.get(v)) {
                            if (otherK != k) {
                                bmExpectState({ => let _ = bm.put(k, v) })
                            } else {
                                @Expect(bm.put(k, v), Some(oldV))
                            }
                        } else {
                            @Expect(bm.put(k, v), Some(oldV))
                            let _ = rev.remove(oldV)
                            fwd.add(k, v)
                            rev.add(v, k)
                        }
                    case None =>
                        if (fwd.size == limit || rev.contains(v)) {
                            bmExpectState({ => let _ = bm.put(k, v) })
                        } else {
                            @Expect(bm.put(k, v).isNone())
                            fwd.add(k, v)
                            rev.add(v, k)
                        }
                }
            } else if (op == 1) {
                match (fwd.remove(k)) {
                    case Some(oldV) =>
                        let _ = rev.remove(oldV)
                        @Expect(bm.removeKey(k), Some(oldV))
                    case None => @Expect(bm.removeKey(k).isNone())
                }
            } else if (op == 2) {
                match (rev.remove(v)) {
                    case Some(oldK) =>
                        let _ = fwd.remove(oldK)
                        @Expect(bm.removeValue(v), Some(oldK))
                    case None => @Expect(bm.removeValue(v).isNone())
                }
            } else {
                @Expect(bm.get(k), fwd.get(k))
                @Expect(bm.getKey(v), rev.get(v))
            }
            @Expect(bm.size, fwd.size)
            @Expect(fwd.size, rev.size)
        }
    }
}
