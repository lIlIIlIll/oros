package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}
import std.unittest.*
import std.unittest.testmacro.*

private func dqXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private class DqObj {
    let id: Int64

    init(id: Int64) {
        this.id = id
    }
}

private func dqExpectArg(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}
}

private func dqExpectState(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalStateException")
    } catch (_: IllegalStateException) {}
}

private func dqExpectCme(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

@Test
func boundedDequeCapacityWrapClearAndIterator(): Unit {
    dqExpectArg({ => let _ = BoundedDeque<Int64>(-1) })
    dqExpectArg({ => let _ = BoundedDeque<Int64>(Int64.Min) })

    let zero = BoundedDeque<Int64>(0)
    @Expect(zero.isEmpty)
    @Expect(zero.isFull)
    @Expect(zero.capacity, 0)
    @Expect(zero.peekFront().isNone())
    @Expect(zero.peekBack().isNone())
    @Expect(zero.popFront().isNone())
    @Expect(zero.popBack().isNone())
    dqExpectState({ => zero.pushFront(1) })
    dqExpectState({ => zero.pushBack(1) })

    let dq = BoundedDeque<Option<Int64>>(5)
    dq.pushBack(Some(1))
    dq.pushBack(None)
    dq.pushFront(Some(0))
    dq.pushBack(Some(2))
    @Expect(dq.capacity, 4)
    @Expect(dq.peekFront(), Some(Some(0)))
    @Expect(dq.peekBack(), Some(Some(2)))

    // Wrap head and tail repeatedly across capacity boundary.
    @Expect(dq.popFront(), Some(Some(0)))
    @Expect(dq.popFront(), Some(Some(1)))
    dq.pushBack(Some(3))
    dq.pushBack(Some(4))
    @Expect(dq.toArray().size, 4)
    @Expect(dq.toArray()[0].isNone())
    @Expect(dq.toArray()[3], Some(4))

    let it = dq.iterator()
    @Expect(dq.peekFront().getOrThrow().isNone())
    @Expect(dq.peekBack(), Some(Some(4)))
    @Expect(it.next().getOrThrow().isNone())
    dq.pushFront(Some(9))
    @Expect(dq.isFull)
    @Expect(dq.capacity, 5)
    dqExpectCme({ => let _ = it.next() })
    dqExpectCme({ => let _ = it.next() })
    dqExpectState({ => dq.pushBack(Some(10)) })
    dqExpectState({ => dq.pushFront(Some(10)) })

    let snap = dq.toArray()
    snap[0] = Some(999)
    @Expect(dq.peekFront(), Some(Some(9)))

    let capBefore = dq.capacity
    let staleIt = dq.iterator()
    dq.clear()
    @Expect(dq.isEmpty)
    @Expect(dq.capacity, capBefore)
    dqExpectCme({ => let _ = staleIt.next() })
    let emptyIt = dq.iterator()
    dq.clear()
    @Expect(emptyIt.next().isNone())
    // Empty pops must not invalidate; non-empty pops must invalidate; exhausted stays None.
    @Expect(dq.popFront().isNone())
    @Expect(dq.popBack().isNone())
    @Expect(emptyIt.next().isNone())
    dq.pushBack(Some(1))
    dq.pushBack(Some(2))
    let itPopF = dq.iterator()
    @Expect(dq.popFront(), Some(Some(1)))
    dqExpectCme({ => let _ = itPopF.next() })
    let itPopB = dq.iterator()
    @Expect(dq.popBack(), Some(Some(2)))
    dqExpectCme({ => let _ = itPopB.next() })
    dq.pushBack(Some(3))
    let itDone = dq.iterator()
    @Expect(itDone.next(), Some(Some(3)))
    @Expect(itDone.next().isNone())
    dq.pushBack(Some(4))
    @Expect(itDone.next().isNone())
}

private func dqPushTracked(dq: BoundedDeque<DqObj>, id: Int64, front: Bool): WeakRef<DqObj> {
    let obj = DqObj(id)
    let wr = WeakRef(obj, CleanupPolicy.EAGER)
    if (front) { dq.pushFront(obj) } else { dq.pushBack(obj) }
    wr
}

private func dqAbandoned(): (Iterator<DqObj>, WeakRef<DqObj>) {
    let dq = BoundedDeque<DqObj>(4)
    let wr = dqPushTracked(dq, 1, false)
    let staleIt = dq.iterator()
    let _ = dqPushTracked(dq, 2, true)
    (staleIt, wr)
}

private func dqClearDropped(): (BoundedDeque<DqObj>, WeakRef<DqObj>) {
    let clearDq = BoundedDeque<DqObj>(4)
    let rc1 = dqPushTracked(clearDq, 10, false)
    clearDq.clear()
    (clearDq, rc1)
}

private func dqGrowthAfterPop(): (BoundedDeque<DqObj>, WeakRef<DqObj>) {
    let dq = BoundedDeque<DqObj>(8)
    let rDrop = dqPushTracked(dq, 1, false)
    let _ = dqPushTracked(dq, 2, false)
    let _ = dqPushTracked(dq, 3, false)
    let _ = dqPushTracked(dq, 4, false)
    let _ = dq.popFront()
    let _ = dqPushTracked(dq, 5, false)
    let _ = dqPushTracked(dq, 6, false)
    (dq, rDrop)
}

private func dqExhaustedIter(): (Iterator<DqObj>, WeakRef<DqObj>) {
    let dq = BoundedDeque<DqObj>(4)
    let wr = dqPushTracked(dq, 7, false)
    let it = dq.iterator()
    let _ = it.next()
    let _ = it.next()
    (it, wr)
}

@Test
func boundedDequeWeakRefReleases(): Unit {
    let dq = BoundedDeque<DqObj>(6)
    let r1 = dqPushTracked(dq, 1, false)
    let r2 = dqPushTracked(dq, 2, false)
    let r3 = dqPushTracked(dq, 3, true)
    let _ = dq.popFront()
    let _ = dq.popBack()
    forceCollectionGc(dq)
    @Expect(r3.value.isNone())
    @Expect(r2.value.isNone())
    @Expect(r1.value.isSome())
    @Expect(dq.size, 1)

    let (clearDq, rc1) = dqClearDropped()
    forceCollectionGc(clearDq)
    @Expect(rc1.value.isNone())
    @Expect(clearDq.isEmpty)

    let (grownDq, rDrop) = dqGrowthAfterPop()
    forceCollectionGc(grownDq)
    @Expect(rDrop.value.isNone())
    @Expect(grownDq.capacity > 4)

    let (doneIt, doneRef) = dqExhaustedIter()
    forceCollectionGc(doneIt)
    @Expect(doneRef.value.isNone())
    @Expect(doneIt.next().isNone())

    let (staleIt, abRef) = dqAbandoned()
    forceCollectionGc(staleIt)
    @Expect(abRef.value.isNone())
    dqExpectCme({ => let _ = staleIt.next() })
}

@Test
func boundedDequeDifferentialMatchesListModel(): Unit {
    let limits: Array<Int64> = [0, 1, 2, 4, 13]
    var rng: UInt64 = 0xC3D1_0001_5EEDu64
    for (limit in limits) {
        let dq = BoundedDeque<Int64>(limit)
        let model = ArrayList<Int64>()
        for (step in 0..1000) {
            rng = dqXorShift(rng)
            let op = Int64(rng % 6u64)
            if (op == 0) {
                if (model.size == limit) {
                    dqExpectState({ => dq.pushFront(step) })
                } else {
                    dq.pushFront(step)
                    model.add(step, at: 0)
                }
            } else if (op == 1) {
                if (model.size == limit) {
                    dqExpectState({ => dq.pushBack(step) })
                } else {
                    dq.pushBack(step)
                    model.add(step)
                }
            } else if (op == 2) {
                if (model.size == 0) {
                    @Expect(dq.popFront().isNone())
                } else {
                    @Expect(dq.popFront(), Some(model.remove(at: 0)))
                }
            } else if (op == 3) {
                if (model.size == 0) {
                    @Expect(dq.popBack().isNone())
                } else {
                    @Expect(dq.popBack(), Some(model.remove(at: model.size - 1)))
                }
            } else if (op == 4) {
                let expF = if (model.size == 0) { None<Int64> } else { Some(model[0]) }
                let expB = if (model.size == 0) { None<Int64> } else { Some(model[model.size - 1]) }
                @Expect(dq.peekFront(), expF)
                @Expect(dq.peekBack(), expB)
            } else {
                dq.clear()
                model.clear()
            }
            if (dq.size != model.size || dq.capacity > limit || dq.isFull != (model.size == limit)) {
                @Fail("boundedDeque diff mismatch seed=${0xC3D1_0001_5EEDu64} limit=${limit} step=${step}")
            }
            @Expect(dq.toArray(), model.toArray())
            if (step % 30 == 0) {
                let iterOut = ArrayList<Int64>()
                for (item in dq) { iterOut.add(item) }
                @Expect(iterOut.toArray(), model.toArray())
            }
        }
    }
}

@Test
func boundedDequeWrappedGrowAndIterator(): Unit {
    let dq = BoundedDeque<Int64>(16)
    for (i in 0..4) { dq.pushBack(i) }
    @Expect(dq.popFront(), Some(0))
    @Expect(dq.popFront(), Some(1))
    dq.pushBack(4)
    dq.pushBack(5)
    // Ring is now wrapped: head=2, elements [2, 3, 4, 5]. Grow on both ends.
    dq.pushFront(1)
    @Expect(dq.toArray(), [1, 2, 3, 4, 5])
    let it = dq.iterator()
    dq.pushBack(6)
    dqExpectCme({ => let _ = it.next() })
    let out = ArrayList<Int64>()
    for (v in dq) { out.add(v) }
    @Expect(out.toArray(), [1, 2, 3, 4, 5, 6])
}
