package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}
import std.unittest.*
import std.unittest.testmacro.*

private func vecXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private class VecObj {
    let id: Int64

    init(id: Int64) {
        this.id = id
    }
}

private class VecProbeException <: Exception {
    init(message: String) {
        super(message)
    }
}

private class VecCounter {
    var value: Int64 = 0
}

private class OnceIterable<T> <: Iterable<T> {
    private let data: Array<T>
    var iteratorCalls: Int64 = 0

    init(data: Array<T>) {
        this.data = data
    }

    public func iterator(): Iterator<T> {
        iteratorCalls++
        data.iterator()
    }
}

private class HookIterable<T> <: Iterable<T> {
    private let data: Array<T>
    private let onStep: (Int64) -> Unit

    init(data: Array<T>, onStep: (Int64) -> Unit) {
        this.data = data
        this.onStep = onStep
    }

    public func iterator(): Iterator<T> {
        HookIterator<T>(data, onStep)
    }
}

private class HookIterator<T> <: Iterator<T> {
    private let data: Array<T>
    private let onStep: (Int64) -> Unit
    private var idx: Int64 = 0

    init(data: Array<T>, onStep: (Int64) -> Unit) {
        this.data = data
        this.onStep = onStep
    }

    public func next(): Option<T> {
        onStep(idx)
        if (idx >= data.size) { return None }
        let value = data[idx]
        idx++
        Some(value)
    }
}

private func vecExpectArg(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}
}

private func vecExpectState(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalStateException")
    } catch (_: IllegalStateException) {}
}

private func vecExpectBounds(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IndexOutOfBoundsException")
    } catch (_: IndexOutOfBoundsException) {}
}

private func vecExpectCme(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

@Test
func vectorCapacityReserveAndIndex(): Unit {
    vecExpectArg({ => let _ = Vector<Int64>(-1) })
    vecExpectArg({ => let _ = Vector<Int64>(Int64.Min) })

    let zero = Vector<Int64>(0)
    @Expect(zero.size, 0)
    @Expect(zero.maxSize, 0)
    @Expect(zero.capacity, 0)
    @Expect(zero.isEmpty)
    zero.reserve(0)
    @Expect(zero.capacity, 0)
    vecExpectState({ => zero.reserve(1) })
    vecExpectState({ => zero.add(1) })
    vecExpectArg({ => zero.reserve(-1) })
    vecExpectBounds({ => let _ = zero[0] })
    vecExpectBounds({ => zero[0] = 1 })
    @Expect(zero.insertAll(0, Array<Int64>()), 0)

    let huge = Vector<Int64>(Int64.Max)
    @Expect(huge.capacity, 0)
    @Expect(huge.insertAll(0, Array<Int64>()), 0)
    huge.add(42)
    vecExpectState({ => huge.reserve(Int64.Max) })
    @Expect(huge.size, 1)
    @Expect(huge[0], 42)

    let v = Vector<Option<Int64>>(5)
    let itBeforeReserve = v.iterator()
    v.reserve(2)
    @Expect(v.capacity, 4)
    @Expect(v.size, 0)
    @Expect(itBeforeReserve.next().isNone())

    v.add(None)
    v.add(Some(7))
    @Expect(v[0].isNone())
    @Expect(v[1], Some(7))
    let itBeforeNoopReserve = v.iterator()
    v.reserve(2)
    @Expect(v.capacity, 4)
    @Expect(itBeforeNoopReserve.next().getOrThrow().isNone())
    v.reserve(3)
    @Expect(v.capacity, 5)
    vecExpectState({ => v.reserve(4) })

    let itEqWrite = v.iterator()
    v[1] = Some(7)
    vecExpectCme({ => let _ = itEqWrite.next() })
    vecExpectCme({ => let _ = itEqWrite.next() })

    vecExpectBounds({ => let _ = v[-1] })
    vecExpectBounds({ => let _ = v[2] })
    vecExpectBounds({ => v[2] = None })
    vecExpectBounds({ => let _ = v.remove(2) })
}

@Test
func vectorInsertAllSelfAndBoundaries(): Unit {
    let v = Vector<Int64>(6)
    v.add(1)
    v.add(2)
    v.add(3)

    let once = OnceIterable<Int64>([10, 20])
    vecExpectBounds({ => let _ = v.insertAll(-1, once) })
    vecExpectBounds({ => let _ = v.insertAll(4, once) })
    @Expect(once.iteratorCalls, 0)

    @Expect(v.insertAll(1, v), 3)
    @Expect(v.toArray(), [1, 1, 2, 3, 2, 3])
    @Expect(v.size, 6)
    @Expect(v.capacity, 6)
    @Expect(v.insertAll(3, Array<Int64>()), 0)
    vecExpectState({ => let _ = v.insertAll(0, [9]) })
    @Expect(v.toArray(), [1, 1, 2, 3, 2, 3])

    let overflow = Vector<Int64>(3)
    overflow.add(1)
    let it = overflow.iterator()
    vecExpectState({ => let _ = overflow.insertAll(1, [2, 3, 4]) })
    @Expect(overflow.toArray(), [1])
    @Expect(overflow.accessStateForTest, 0)
    @Expect(it.next(), Some(1))
    @Expect(it.next().isNone())

    let reent = Vector<Int64>(4)
    reent.add(1)
    let hooked = HookIterable<Int64>([2], { step =>
        if (step == 0) {
            @Expect(reent.size, 1)
            @Expect(reent.capacity, 4)
            @Expect(reent[0], 1)
            @Expect(reent.toArray(), [1])
            vecExpectState({ => reent.add(9) })
            vecExpectState({ => reent.reserve(1) })
            vecExpectState({ => reent[0] = 8 })
            vecExpectState({ => let _ = reent.remove(0) })
            vecExpectState({ => reent.clear() })
            vecExpectState({ => let _ = reent.removeIf({ _ => true }) })
            vecExpectState({ => let _ = reent.insertAll(0, Array<Int64>()) })
        }
    })
    @Expect(reent.insertAll(1, hooked), 1)
    @Expect(reent.toArray(), [1, 2])
    @Expect(reent.accessStateForTest, 0)

    // Mid-source throw leaves Vector and live iterators untouched.
    let mid = Vector<Int64>(6)
    mid.add(10)
    mid.add(20)
    let midIt = mid.iterator()
    let failing = HookIterable<Int64>([1, 2, 3], { step =>
        if (step == 2) { throw VecProbeException("mid-source") }
    })
    try {
        let _ = mid.insertAll(1, failing)
        @Fail("Expected VecProbeException")
    } catch (_: VecProbeException) {}
    @Expect(mid.accessStateForTest, 0)
    @Expect(mid.toArray(), [10, 20])
    @Expect(midIt.next(), Some(10))
    @Expect(midIt.next(), Some(20))
    @Expect(midIt.next().isNone())
}

@Test
func vectorRemoveIfAtomicAndMultiWord(): Unit {
    let v = Vector<Int64>(140)
    for (i in 0..135) {
        v.add(i)
    }
    let itValid = v.iterator()
    let calls = VecCounter()
    try {
        let _ = v.removeIf({ x =>
            calls.value++
            if (x == 65) { throw VecProbeException("boom") }
            x % 2 == 0
        })
        @Fail("Expected VecProbeException")
    } catch (_: VecProbeException) {}
    @Expect(calls.value, 66)
    @Expect(v.accessStateForTest, 0)
    @Expect(v.size, 135)
    @Expect(itValid.next(), Some(0))

    @Expect(v.removeIf({ x => x < 0 }), 0)
    @Expect(itValid.next(), Some(1))

    // Predicate catches inner write rejection and continues cleanly.
    let caught = v.removeIf({ x =>
        if (x == 0) {
            vecExpectState({ => v.add(999) })
        }
        x == 0 || x == 63 || x == 64 || x == 134
    })
    @Expect(caught, 4)
    vecExpectCme({ => let _ = itValid.next() })
    @Expect(v.size, 131)
    @Expect(v[0], 1)
    @Expect(v[61], 62)
    @Expect(v[62], 65)
    @Expect(v[130], 133)

    let empty = Vector<Int64>(2)
    let emptyIt = empty.iterator()
    @Expect(empty.removeIf({ _ => throw VecProbeException("should not run") }), 0)
    empty.clear()
    @Expect(emptyIt.next().isNone())
}

@Test
func vectorGenericSpareCapacityStillGuardsWrites(): Unit {
    let v = Vector<Int32>(64)
    v.reserve(48)
    for (i in 0..8) { v.add(Int32(i)) }
    let it = v.iterator()
    @Expect(v.removeIf({ _ =>
        vecExpectState({ => v.add(99) })
        false
    }), 0)
    @Expect(it.next(), Some(0i32))
    v.add(8)
    vecExpectCme({ => let _ = it.next() })
    @Expect(v.removeIf({ x => x >= 1 && x <= 7 }), 7)
    @Expect(v.toArray(), [0i32, 8i32])
    @Expect(v.removeIf({ _ => true }), 2)
    @Expect(v.isEmpty)
    @Expect(v.capacity, 48)
}

@Test
func vectorGenericCallbacksGuardReentryAndRecover(): Unit {
    // insertAll stays atomic on source failure; packed removeIf uses single-pass basic exception safety.
    let v = Vector<Int32>(8)
    v.add(1)
    v.add(2)
    let it = v.iterator()
    let source = HookIterable<Int32>([3, 4], { step =>
        if (step == 1) { throw VecProbeException("source") }
    })
    try {
        let _ = v.insertAll(1, source)
        @Fail("Expected source failure")
    } catch (_: VecProbeException) {}
    @Expect(v.toArray(), [Int32(1), Int32(2)])
    @Expect(it.next(), Some(Int32(1)))

    try {
        let _ = v.removeIf({ x =>
            if (x == 2) { throw VecProbeException("predicate") }
            vecExpectState({ => v[0] = 3 })
            true
        })
        @Fail("Expected predicate failure")
    } catch (_: VecProbeException) {}
    // Single-pass packed removeIf commits matched prefix on predicate failure and preserves untouched tail.
    @Expect(v.toArray(), [Int32(2)])
    vecExpectCme({ => let _ = it.next() })
    let it2 = v.iterator()
    @Expect(v.insertAll(1, v), 1)
    vecExpectCme({ => let _ = it2.next() })
    @Expect(v.removeIf({ x => x == 1 }), 0)
    @Expect(v.toArray(), [Int32(2), Int32(2)])
}

@Test
func vectorClearIteratorAndSnapshot(): Unit {
    let v = Vector<Int64>(8)
    v.add(10)
    v.add(20)
    v.add(30)
    let snap = v.toArray()
    snap[0] = 999
    @Expect(v[0], 10)

    let it1 = v.iterator()
    let it2 = v.iterator()
    @Expect(it1.next(), Some(10))
    @Expect(it1.next(), Some(20))
    @Expect(it1.next(), Some(30))
    @Expect(it1.next().isNone())
    @Expect(v.remove(1), 20)
    @Expect(it1.next().isNone())
    vecExpectCme({ => let _ = it2.next() })
    vecExpectCme({ => let _ = it2.next() })

    let capBefore = v.capacity
    v.clear()
    @Expect(v.isEmpty)
    @Expect(v.capacity, capBefore)
    let emptyIt = v.iterator()
    v.clear()
    @Expect(emptyIt.next().isNone())
}

private func vecAddTracked(v: Vector<VecObj>, id: Int64): WeakRef<VecObj> {
    let obj = VecObj(id)
    let wr = WeakRef(obj, CleanupPolicy.EAGER)
    v.add(obj)
    wr
}

private func vecReplaceTracked(v: Vector<VecObj>, at: Int64, id: Int64): WeakRef<VecObj> {
    let obj = VecObj(id)
    let wr = WeakRef(obj, CleanupPolicy.EAGER)
    v[at] = obj
    wr
}

private func vecAbandoned(): (Iterator<VecObj>, WeakRef<VecObj>) {
    let v = Vector<VecObj>(4)
    let wr = vecAddTracked(v, 1)
    let staleIt = v.iterator()
    let _ = vecAddTracked(v, 2)
    (staleIt, wr)
}

private func vecClearDropped(): (Vector<VecObj>, WeakRef<VecObj>, WeakRef<VecObj>) {
    let clearVec = Vector<VecObj>(4)
    let rc1 = vecAddTracked(clearVec, 11)
    let rc2 = vecAddTracked(clearVec, 12)
    clearVec.clear()
    (clearVec, rc1, rc2)
}

private func vecTailRemoved(): (Vector<VecObj>, WeakRef<VecObj>) {
    let v = Vector<VecObj>(4)
    let _ = vecAddTracked(v, 1)
    let rTail = vecAddTracked(v, 2)
    let _ = v.remove(v.size - 1)
    (v, rTail)
}

private func vecGrowthAfterRemove(): (Vector<VecObj>, WeakRef<VecObj>) {
    let v = Vector<VecObj>(8)
    let _ = vecAddTracked(v, 1)
    let _ = vecAddTracked(v, 2)
    let _ = vecAddTracked(v, 3)
    let rDrop = vecAddTracked(v, 4)
    let _ = v.remove(3)
    let _ = vecAddTracked(v, 5)
    let _ = vecAddTracked(v, 6)
    (v, rDrop)
}

private func vecExhaustedIter(): (Iterator<VecObj>, WeakRef<VecObj>) {
    let v = Vector<VecObj>(4)
    let wr = vecAddTracked(v, 7)
    let it = v.iterator()
    let _ = it.next()
    let _ = it.next()
    (it, wr)
}

@Test
func vectorWeakRefReleases(): Unit {
    let v = Vector<VecObj>(8)
    let r0 = vecAddTracked(v, 0)
    let r1 = vecAddTracked(v, 1)
    let r2 = vecAddTracked(v, 2)
    let r3 = vecAddTracked(v, 3)

    let _ = v.remove(0)
    let r1New = vecReplaceTracked(v, 0, 10)
    let _ = v.removeIf({ o => o.id == 2 })
    forceCollectionGc(v)
    @Expect(r0.value.isNone())
    @Expect(r1.value.isNone())
    @Expect(r2.value.isNone())
    @Expect(r1New.value.isSome())
    @Expect(r3.value.isSome())
    // Keep live container rooted across GC so retained slots are actually checked.
    @Expect(v.size, 2)

    let (clearVec, rc1, rc2) = vecClearDropped()
    forceCollectionGc(clearVec)
    @Expect(rc1.value.isNone())
    @Expect(rc2.value.isNone())
    @Expect(clearVec.isEmpty)

    let (tailVec, rTail) = vecTailRemoved()
    forceCollectionGc(tailVec)
    @Expect(rTail.value.isNone())
    @Expect(tailVec.size, 1)

    let (grownVec, rDrop) = vecGrowthAfterRemove()
    forceCollectionGc(grownVec)
    @Expect(rDrop.value.isNone())
    @Expect(grownVec.capacity > 4)

    let (doneIt, doneRef) = vecExhaustedIter()
    forceCollectionGc(doneIt)
    @Expect(doneRef.value.isNone())
    @Expect(doneIt.next().isNone())

    let (staleIt, abRef) = vecAbandoned()
    forceCollectionGc(staleIt)
    @Expect(abRef.value.isNone())
    vecExpectCme({ => let _ = staleIt.next() })
}

@Test
func vectorDifferentialMatchesReferenceModel(): Unit {
    let limits: Array<Int64> = [0, 1, 2, 4, 17, 65]
    var rng: UInt64 = 0xC1_0001_5EEDu64
    for (limit in limits) {
        let vec = Vector<Int64>(limit)
        let model = ArrayList<Int64>()
        for (step in 0..900) {
            rng = vecXorShift(rng)
            let op = Int64(rng % 6u64)
            if (op == 0) {
                let x = step
                if (model.size == limit) {
                    vecExpectState({ => vec.add(x) })
                } else {
                    vec.add(x)
                    model.add(x)
                }
            } else if (op == 1 && model.size > 0) {
                let idx = Int64((rng >> 8) % UInt64(model.size))
                vec[idx] = step
                model[idx] = step
            } else if (op == 2 && model.size > 0) {
                let idx = Int64((rng >> 8) % UInt64(model.size))
                @Expect(vec.remove(idx), model.remove(at: idx))
            } else if (op == 3) {
                let idx = if (model.size == 0) { 0 } else { Int64((rng >> 8) % UInt64(model.size + 1)) }
                let len = Int64((rng >> 16) % 5u64)
                let src = Array<Int64>(len, { i => step * 10 + i })
                if (model.size + len > limit) {
                    vecExpectState({ => let _ = vec.insertAll(idx, src) })
                } else {
                    @Expect(vec.insertAll(idx, src), len)
                    for (i in 0..len) {
                        model.add(src[i], at: idx + i)
                    }
                }
            } else if (op == 4) {
                let modBase = Int64(((rng >> 8) % 5u64) + 2u64)
                var expectedRemoved: Int64 = 0
                let kept = ArrayList<Int64>()
                for (x in model) {
                    if (x % modBase == 0) {
                        expectedRemoved++
                    } else {
                        kept.add(x)
                    }
                }
                @Expect(vec.removeIf({ x => x % modBase == 0 }), expectedRemoved)
                model.clear()
                for (x in kept) { model.add(x) }
            } else if (op == 5) {
                let add = Int64((rng >> 8) % 6u64)
                if (add > limit - model.size) {
                    vecExpectState({ => vec.reserve(add) })
                } else {
                    vec.reserve(add)
                }
            }
            if (step % 150 == 149) {
                vec.clear()
                model.clear()
            }
            if (vec.size != model.size || vec.capacity > limit || vec.capacity < vec.size) {
                @Fail("vector diff mismatch seed=${0xC1_0001_5EEDu64} limit=${limit} step=${step}")
            }
            @Expect(vec.toArray(), model.toArray())
            if (step % 30 == 0) {
                let actual = ArrayList<Int64>()
                for (item in vec) { actual.add(item) }
                @Expect(actual.toArray(), model.toArray())
            }
        }
    }
}

@Test
func vectorStringCapacityMatchesPackedGrowth(): Unit {
    let vec = Vector<String>(2050)
    @Expect(vec.capacity, 0)
    for (i in 0..2050) {
        vec.add("v${i}")
        if (i == 0) { @Expect(vec.capacity, 4) }
        if (i == 4) { @Expect(vec.capacity, 32) }
        if (i == 32) { @Expect(vec.capacity, 256) }
        if (i == 256) { @Expect(vec.capacity, 2048) }
    }
    @Expect(vec.capacity, 2050)
    @Expect(vec[0], "v0")
    @Expect(vec[2049], "v2049")
}

@Test
func vectorStringFastPathAndEdgeCases(): Unit {
    vecExpectArg({ => let _ = Vector<String>(-1) })
    let zero = Vector<String>(0)
    @Expect(zero.size, 0)
    @Expect(zero.capacity, 0)
    @Expect(zero.isEmpty)
    zero.reserve(0)
    vecExpectState({ => zero.reserve(1) })
    vecExpectState({ => zero.add("x") })
    @Expect(zero.insertAll(0, Array<String>()), 0)
    vecExpectBounds({ => let _ = zero[0] })
    vecExpectBounds({ => zero[0] = "x" })

    let v = Vector<String>(8)
    let itEmpty = v.iterator()
    v.clear()
    @Expect(v.insertAll(0, Array<String>()), 0)
    @Expect(itEmpty.next().isNone())

    // Non-ASCII UTF-8, empty string, and embedded NUL must round-trip verbatim.
    let utf8 = ["", "你好", "a\0b", "\u{1f680}\u{2728}"]
    for (s in utf8) { v.add(s) }
    @Expect(v.size, 4)
    @Expect(v.toArray(), utf8)
    @Expect(v[1], "你好")
    @Expect(v[2], "a\0b")

    let snap = v.toArray()
    snap[0] = "mutated"
    @Expect(v[0], "")

    let itReserve = v.iterator()
    v.reserve(4)
    @Expect(v.capacity, 8)
    @Expect(itReserve.next(), Some(""))
    @Expect(itReserve.next(), Some("你好"))
    @Expect(itReserve.next(), Some("a\0b"))
    @Expect(itReserve.next(), Some("\u{1f680}\u{2728}"))
    @Expect(itReserve.next().isNone())

    // Equal-value replacement still invalidates live iterators.
    let itEq = v.iterator()
    v[1] = "你好"
    vecExpectCme({ => let _ = itEq.next() })
    vecExpectCme({ => let _ = itEq.next() })

    // Exhausted iterator stays None after subsequent mutation.
    @Expect(v.remove(1), "你好")
    @Expect(itReserve.next().isNone())
    @Expect(v.toArray(), ["", "a\0b", "\u{1f680}\u{2728}"])

    // Array fast path: aliasing copy independence, in-place overlapping shift, and overflow atomicity.
    let patch = ["p0", "p1"]
    @Expect(v.insertAll(1, patch), 2)
    patch[0] = "changed"
    @Expect(v.toArray(), ["", "p0", "p1", "a\0b", "\u{1f680}\u{2728}"])
    let itOverflow = v.iterator()
    vecExpectState({ => let _ = v.insertAll(2, ["x", "y", "z", "w"]) })
    @Expect(v.size, 5)
    @Expect(itOverflow.next(), Some(""))
    @Expect(itOverflow.next(), Some("p0"))
    vecExpectBounds({ => let _ = v.insertAll(-1, patch) })
    vecExpectBounds({ => let _ = v.insertAll(6, patch) })

    // Self-insertion uses read-only snapshot under reentry protection.
    let selfVec = Vector<String>(6)
    selfVec.add("a")
    selfVec.add("b")
    selfVec.add("c")
    @Expect(selfVec.insertAll(1, selfVec), 3)
    @Expect(selfVec.toArray(), ["a", "a", "b", "c", "b", "c"])
    @Expect(selfVec.accessStateForTest, 0)

    // Mid-source throw leaves vector, accessState, and live iterators unchanged.
    let mid = Vector<String>(6)
    mid.add("h")
    mid.add("t")
    let midIt = mid.iterator()
    let failing = HookIterable<String>(["1", "2", "3"], { step =>
        if (step == 0) {
            vecExpectState({ => mid.add("bad") })
            @Expect(mid[0], "h")
        }
        if (step == 2) { throw VecProbeException("string-mid-source") }
    })
    try {
        let _ = mid.insertAll(1, failing)
        @Fail("Expected VecProbeException")
    } catch (_: VecProbeException) {}
    @Expect(mid.accessStateForTest, 0)
    @Expect(mid.toArray(), ["h", "t"])
    @Expect(midIt.next(), Some("h"))
    @Expect(midIt.next(), Some("t"))
    @Expect(midIt.next().isNone())
}

@Test
func vectorStringRemoveIfAndDifferential(): Unit {
    let v = Vector<String>(140)
    for (i in 0..135) {
        v.add("s${i}")
    }
    let itValid = v.iterator()
    let calls = VecCounter()
    try {
        let _ = v.removeIf({ s =>
            calls.value++
            if (s == "s65") { throw VecProbeException("string-boom") }
            s.endsWith("0")
        })
        @Fail("Expected VecProbeException")
    } catch (_: VecProbeException) {}
    @Expect(calls.value, 66)
    @Expect(v.accessStateForTest, 0)
    @Expect(v.size, 135)
    @Expect(itValid.next(), Some("s0"))

    // No-match removeIf preserves live iterators.
    @Expect(v.removeIf({ s => s == "nope" }), 0)
    @Expect(itValid.next(), Some("s1"))

    let removed = v.removeIf({ s =>
        if (s == "s0") {
            vecExpectState({ => v.add("reentry") })
        }
        s == "s0" || s == "s63" || s == "s64" || s == "s134"
    })
    @Expect(removed, 4)
    vecExpectCme({ => let _ = itValid.next() })
    @Expect(v.size, 131)
    @Expect(v[0], "s1")
    @Expect(v[61], "s62")
    @Expect(v[62], "s65")
    @Expect(v[130], "s133")

    let capBefore = v.capacity
    v.clear()
    @Expect(v.isEmpty)
    @Expect(v.capacity, capBefore)

    // Differential check against ArrayList<String>.
    let limits: Array<Int64> = [0, 1, 2, 4, 17, 65]
    var rng: UInt64 = 0x57_0001_5EEDu64
    for (limit in limits) {
        let vec = Vector<String>(limit)
        let model = ArrayList<String>()
        for (step in 0..400) {
            rng = vecXorShift(rng)
            let op = Int64(rng % 6u64)
            if (op == 0) {
                let x = "k${step}"
                if (model.size == limit) {
                    vecExpectState({ => vec.add(x) })
                } else {
                    vec.add(x)
                    model.add(x)
                }
            } else if (op == 1 && model.size > 0) {
                let idx = Int64((rng >> 8) % UInt64(model.size))
                let x = "u${step}"
                vec[idx] = x
                model[idx] = x
            } else if (op == 2 && model.size > 0) {
                let idx = Int64((rng >> 8) % UInt64(model.size))
                @Expect(vec.remove(idx), model.remove(at: idx))
            } else if (op == 3) {
                let idx = if (model.size == 0) { 0 } else { Int64((rng >> 8) % UInt64(model.size + 1)) }
                let len = Int64((rng >> 16) % 5u64)
                let src = Array<String>(len, { i => "p${step}_${i}" })
                if (model.size + len > limit) {
                    vecExpectState({ => let _ = vec.insertAll(idx, src) })
                } else {
                    @Expect(vec.insertAll(idx, src), len)
                    for (i in 0..len) {
                        model.add(src[i], at: idx + i)
                    }
                }
            } else if (op == 4) {
                let suffix = if ((rng & 1u64) == 0u64) { "0" } else { "5" }
                var expectedRemoved: Int64 = 0
                let kept = ArrayList<String>()
                for (x in model) {
                    if (x.endsWith(suffix)) {
                        expectedRemoved++
                    } else {
                        kept.add(x)
                    }
                }
                @Expect(vec.removeIf({ x => x.endsWith(suffix) }), expectedRemoved)
                model.clear()
                for (x in kept) { model.add(x) }
            } else if (op == 5) {
                let add = Int64((rng >> 8) % 6u64)
                if (add > limit - model.size) {
                    vecExpectState({ => vec.reserve(add) })
                } else {
                    vec.reserve(add)
                }
            }
            if (step % 100 == 99) {
                vec.clear()
                model.clear()
            }
            if (vec.size != model.size || vec.capacity > limit || vec.capacity < vec.size) {
                @Fail("vector string diff mismatch limit=${limit} step=${step}")
            }
            @Expect(vec.toArray(), model.toArray())
        }
    }
}

@Test
func vectorUnsignedGrowthAndRemovalPreserveAllBits(): Unit {
    let small = Vector<UInt32>(5)
    small.reserve(1)
    small.add(UInt32.Max)
    small.add(0)
    @Expect(small.insertAll(1, small), 2)
    let iter = small.iterator()
    small.reserve(1)
    vecExpectBounds({ => small[-1] = 3 })
    vecExpectBounds({ => small[small.size] = 3 })
    vecExpectBounds({ => let _ = small.remove(Int64.Max) })
    @Expect(small.capacity, 5)
    @Expect(iter.next(), Some(UInt32.Max))
    @Expect(small.remove(1), UInt32.Max)
    vecExpectCme({ => let _ = iter.next() })
    @Expect(small.removeIf({ x => x == 0 }), 2)
    @Expect(small.toArray(), [UInt32.Max])
    small.clear()
    @Expect(small.capacity, 5)
    @Expect(small.toArray().size, 0)

    let wide = Vector<UInt64>(6)
    @Expect(wide.insertAll(0, [UInt64.Max, 0u64, 1u64, 2u64]), 4)
    @Expect(wide.insertAll(1, [3u64, 4u64]), 2)
    wide[5] = UInt64.Max
    @Expect(wide.removeIf({ x => x < 3 }), 2)
    @Expect(wide.toArray(), [UInt64.Max, 3u64, 4u64, UInt64.Max])
    let snapshot = wide.toArray()
    wide.clear()
    wide.add(11)
    @Expect(snapshot[0], UInt64.Max)
    @Expect(wide[0], 11u64)
}

@Test
func vectorOptionalFilterKeepsUnvisitedTail(): Unit {
    let v = Vector<Option<Int32>>(8)
    v.add(None)
    v.add(Some(2))
    let it = v.iterator()
    try {
        let _ = v.removeIf({ item =>
            if (item.isSome()) { throw VecProbeException("stop") }
            true
        })
        @Fail("Expected predicate failure")
    } catch (_: VecProbeException) {}
    vecExpectCme({ => let _ = it.next() })
    @Expect(v.size, 1)
    @Expect(v[0], Some(2i32))
    v.add(None)
    @Expect(v.removeIf({ item => item.isNone() }), 1)
    @Expect(v[0], Some(2i32))
}

@Test
func vectorFilterFailureAfterMovingReferences(): Unit {
    let v = Vector<VecObj>(8)
    let items = Array<VecObj>(6, { i => VecObj(i) })
    for (item in items) { v.add(item) }
    let it = v.iterator()
    let failure = VecProbeException("predicate")
    try {
        let _ = v.removeIf { item =>
            if (item.id == 4) { throw failure }
            item.id % 2 == 0
        }
        @Fail("Expected predicate failure")
    } catch (e: VecProbeException) {
        @Expect(refEq(e, failure))
    }
    @Expect(v.size, 4)
    let expected = [1, 3, 4, 5]
    for (i in 0..expected.size) {
        @Expect(refEq(v[i], items[expected[i]]))
    }
    vecExpectCme({ => let _ = it.next() })
    v.add(items[0])
    let live = v.iterator()
    @Expect(v.removeIf({ _ => false }), 0)
    @Expect(refEq(live.next().getOrThrow(), items[1]))
}

@Test
func vectorInt32InsertShiftsOverlappingSuffixInPlace(): Unit {
    let vec = Vector<Int32>(8)
    vec.reserve(5)
    for (i in 1..5) { vec.add(Int32(i)) }
    let capacity = vec.capacity
    // Moving [1, 4) to [2, 5) must not overwrite unread elements.
    @Expect(vec.insertAll(1, [9i32]), 1)
    @Expect(vec.toArray(), [1i32, 9, 2, 3, 4])
    @Expect(vec.capacity, capacity)
}

@Test
func vectorGenericCapacityAndFastPaths(): Unit {
    let vec = Vector<Int32>(2050)
    @Expect(vec.capacity, 0)
    for (i in 0..2050) {
        vec.add(Int32(i))
        if (i == 0) { @Expect(vec.capacity, 4) }
        if (i == 4) { @Expect(vec.capacity, 32) }
        if (i == 32) { @Expect(vec.capacity, 256) }
        if (i == 256) { @Expect(vec.capacity, 2048) }
    }
    @Expect(vec.capacity, 2050)

    // The three-element shift moves the suffix to an adjacent range.
    let bulk = Vector<Int32>(20)
    bulk.reserve(10)
    bulk.add(1)
    bulk.add(2)
    bulk.add(3)
    bulk.add(4)
    @Expect(bulk.insertAll(1, [10i32, 11i32, 12i32]), 3)
    @Expect(bulk.toArray(), [1i32, 10i32, 11i32, 12i32, 2i32, 3i32, 4i32])
    @Expect(bulk.insertAll(2, Array<Int32>()), 0)
    vecExpectState({ => let _ = bulk.insertAll(0, Array<Int32>(14, repeat: 9i32)) })
    @Expect(bulk.size, 7)

    // Reentry-preserving single-pass removeIf with basic exception guarantee on packed Vector.
    let kept = Vector<Int32>(8)
    for (i in 0..6) { kept.add(Int32(i)) }
    let it = kept.iterator()
    try {
        let _ = kept.removeIf { v =>
            @Expect(kept.size, 6)
            vecExpectState({ => kept.add(99i32) })
            vecExpectState({ => kept[0] = 99i32 })
            if (v == 3i32) { throw VecProbeException("boom") }
            v == 1i32
        }
        @Fail("Expected VecProbeException")
    } catch (_: VecProbeException) {}
    @Expect(kept.accessStateForTest, 0)
    @Expect(kept.toArray(), [0i32, 2i32, 3i32, 4i32, 5i32])
    vecExpectCme({ => let _ = it.next() })
    let itAfter = kept.iterator()
    @Expect(kept.removeIf { v => (v & 1i32) == 0i32 }, 3)
    @Expect(kept.toArray(), [3i32, 5i32])
    vecExpectCme({ => let _ = itAfter.next() })

    // Error thrown from packed removeIf predicate must also recover tail and preserve Error identity.
    let expectedOom: OutOfMemoryError = try {
        let n = Array<Byte>(Int64.Max, repeat: 0).size
        throw IllegalStateException("Expected OutOfMemoryError; allocated ${n}")
    } catch (e: OutOfMemoryError) { e }
    let errVec = Vector<Int32>(8)
    for (i in 0..5) { errVec.add(Int32(i)) }
    let errIt = errVec.iterator()
    var sawSameError = false
    try {
        let _ = errVec.removeIf { v =>
            if (v == 3i32) { throw expectedOom }
            v == 1i32
        }
    } catch (e: OutOfMemoryError) {
        sawSameError = refEq(e, expectedOom)
    }
    @Expect(sawSameError)
    @Expect(errVec.accessStateForTest, 0)
    @Expect(errVec.toArray(), [0i32, 2i32, 3i32, 4i32])
    vecExpectCme({ => let _ = errIt.next() })

    let refs = Vector<VecObj>(6)
    for (i in 0..5) { refs.add(VecObj(i)) }
    let refIt = refs.iterator()
    try {
        let _ = refs.removeIf { item =>
            if (item.id == 3) { throw expectedOom }
            item.id == 1
        }
        @Fail("Expected OutOfMemoryError")
    } catch (e: OutOfMemoryError) {
        @Expect(refEq(e, expectedOom))
    }
    @Expect(refs.size, 4)
    @Expect(refs[1].id, 2)
    @Expect(refs[2].id, 3)
    @Expect(refs[3].id, 4)
    vecExpectCme({ => let _ = refIt.next() })
    refs.clear()

    // Invalidating iterator via hot set and clear on object vector.
    let objs = Vector<VecObj>(4)
    objs.add(VecObj(1))
    objs.add(VecObj(2))
    let objIt = objs.iterator()
    objs[0] = VecObj(3)
    vecExpectCme({ => let _ = objIt.next() })
    let objIt2 = objs.iterator()
    objs.clear()
    @Expect(objs.isEmpty)
    vecExpectCme({ => let _ = objIt2.next() })
}
