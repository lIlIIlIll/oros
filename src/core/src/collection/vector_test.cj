package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}
import std.runtime.gc
import std.unittest.*
import std.unittest.testmacro.*

private func vecXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private func vecScrubStack(depth: Int64): Int64 {
    let a = depth * 3 + 1
    let b = depth * 5 + 2
    let c = depth * 7 + 3
    if (depth <= 0) { return a + b + c }
    vecScrubStack(depth - 1) ^ a ^ b ^ c
}

private func vecAllocNoise(): Int64 {
    var acc: Int64 = 0
    for (i in 0..512) {
        let arr = Array<Byte>(4096, repeat: UInt8(i & 0x7f))
        acc += Int64(arr[0])
    }
    acc
}

private func vecForceGc(): Unit {
    for (_ in 0..3) {
        let _ = vecScrubStack(64)
        gc(heavy: true)
        let _ = blackBox(vecAllocNoise())
    }
    let _ = vecScrubStack(64)
    gc(heavy: true)
}

private class VecObj {
    let id: Int64

    init(id: Int64) {
        this.id = id
    }
}

private class VecProbeException <: Exception {
    init(message: String) { super(message) }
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
    vecForceGc()
    @Expect(r0.value.isNone())
    @Expect(r1.value.isNone())
    @Expect(r2.value.isNone())
    @Expect(r1New.value.isSome())
    @Expect(r3.value.isSome())
    // Keep live container rooted across GC so retained slots are actually checked.
    @Expect(v.size, 2)

    let (clearVec, rc1, rc2) = vecClearDropped()
    vecForceGc()
    @Expect(rc1.value.isNone())
    @Expect(rc2.value.isNone())
    @Expect(clearVec.isEmpty)

    let (tailVec, rTail) = vecTailRemoved()
    vecForceGc()
    @Expect(rTail.value.isNone())
    @Expect(tailVec.size, 1)

    let (grownVec, rDrop) = vecGrowthAfterRemove()
    vecForceGc()
    @Expect(rDrop.value.isNone())
    @Expect(grownVec.capacity > 4)

    let (doneIt, doneRef) = vecExhaustedIter()
    vecForceGc()
    @Expect(doneRef.value.isNone())
    @Expect(doneIt.next().isNone())

    let (staleIt, abRef) = vecAbandoned()
    vecForceGc()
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
