package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}
import std.runtime.gc
import std.unittest.*
import std.unittest.testmacro.*

private func pqXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private func pqScrubStack(depth: Int64): Int64 {
    let a = depth * 3 + 1
    let b = depth * 5 + 2
    let c = depth * 7 + 3
    if (depth <= 0) { return a + b + c }
    pqScrubStack(depth - 1) ^ a ^ b ^ c
}

private func pqAllocNoise(): Int64 {
    var acc: Int64 = 0
    for (i in 0..512) {
        let arr = Array<Byte>(4096, repeat: UInt8(i & 0x7f))
        acc += Int64(arr[0])
    }
    acc
}

private func pqForceGc(): Unit {
    for (_ in 0..3) {
        let _ = pqScrubStack(64)
        gc(heavy: true)
        let _ = blackBox(pqAllocNoise())
    }
    let _ = pqScrubStack(64)
    gc(heavy: true)
}

private class PqObj {
    let prio: Int64

    init(prio: Int64) {
        this.prio = prio
    }
}

private class PqProbeException <: Exception {
    init(message: String) { super(message) }
}

private class PqCmpState {
    var calls: Int64 = 0
    var failOnCall: Int64 = -1
    var hook: ?() -> Unit = None
}

private func pqExpectArg(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}
}

private func pqExpectState(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalStateException")
    } catch (_: IllegalStateException) {}
}

private func pqExpectCme(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

private func intCmp(a: Int64, b: Int64): Int64 {
    if (a < b) { -1 } else if (a > b) { 1 } else { 0 }
}

@Test
func priorityQueueCapacityOrderAndOption(): Unit {
    pqExpectArg({ => let _ = PriorityQueue<Int64>(-1, intCmp) })
    pqExpectArg({ => let _ = PriorityQueue<Int64>(Int64.Min, intCmp) })

    let zero = PriorityQueue<Int64>(0, intCmp)
    @Expect(zero.maxSize, 0)
    @Expect(zero.isEmpty)
    @Expect(zero.peek().isNone())
    @Expect(zero.pop().isNone())
    pqExpectState({ => zero.push(1) })

    // Nested Option<Int64>: stored None vs empty None.
    let optPq = PriorityQueue<Option<Int64>>(2, { a, b =>
        match ((a, b)) {
            case (None, None) => 0
            case (None, Some(_)) => -1
            case (Some(_), None) => 1
            case (Some(x), Some(y)) => intCmp(x, y)
        }
    })
    optPq.push(Some(5))
    optPq.push(None)
    @Expect(optPq.peek().isSome())
    @Expect(optPq.peek().getOrThrow().isNone())
    @Expect(optPq.pop().getOrThrow().isNone())
    @Expect(optPq.pop(), Some(Some(5)))
    @Expect(optPq.pop().isNone())

    // size<=2 pop and toArray must skip comparator.
    let cmpState = PqCmpState()
    let two = PriorityQueue<Int64>(2, { a, b =>
        cmpState.calls++
        intCmp(a, b)
    })
    two.push(10)
    two.push(2)
    let beforeSnap = cmpState.calls
    @Expect(two.toArray().size, 2)
    @Expect(cmpState.calls, beforeSnap)
    @Expect(two.pop(), Some(2))
    @Expect(cmpState.calls, beforeSnap)
    @Expect(two.pop(), Some(10))
    @Expect(cmpState.calls, beforeSnap)
    @Expect(two.pop().isNone())
}

@Test
func priorityQueueAtomicThrowReentryAndClear(): Unit {
    let state = PqCmpState()
    let pq = PriorityQueue<Int64>(16, { a, b =>
        state.calls++
        if (let Some(hook) <- state.hook) { hook() }
        if (state.failOnCall == state.calls) {
            throw PqProbeException("cmp failed")
        }
        intCmp(a, b)
    })
    for (v in [10, 4, 15, 20, 7, 1, 9, 12, 3, 8]) {
        pq.push(v)
    }
    let beforeSnap = pq.toArray()
    let itValid = pq.iterator()

    state.failOnCall = state.calls + 1
    try {
        pq.push(0)
        @Fail("Expected PqProbeException on push")
    } catch (_: PqProbeException) {}
    @Expect(pq.accessStateForTest, 0)
    @Expect(pq.toArray(), beforeSnap)
    @Expect(itValid.next().isSome())

    state.failOnCall = state.calls + 2
    try {
        let _ = pq.pop()
        @Fail("Expected PqProbeException on pop")
    } catch (_: PqProbeException) {}
    @Expect(pq.accessStateForTest, 0)
    @Expect(pq.toArray(), beforeSnap)
    @Expect(itValid.next().isSome())

    state.failOnCall = -1
    state.hook = Some({ =>
        @Expect(pq.size, 10)
        @Expect(pq.maxSize, 16)
        @Expect(!pq.isEmpty)
        pqExpectState({ => let _ = pq.peek() })
        pqExpectState({ => pq.push(99) })
        pqExpectState({ => let _ = pq.pop() })
        pqExpectState({ => pq.clear() })
        pqExpectState({ => let _ = pq.toArray() })
        pqExpectState({ => let _ = pq.iterator() })
        pqExpectState({ => let _ = itValid.next() })
    })
    pq.push(0)
    state.hook = None
    @Expect(pq.accessStateForTest, 0)
    pqExpectCme({ => let _ = itValid.next() })
    pqExpectCme({ => let _ = itValid.next() })

    // Reentry hook must also reject all ops during pop.
    let popIt = pq.iterator()
    state.hook = Some({ =>
        @Expect(pq.size, 11)
        pqExpectState({ => let _ = pq.peek() })
        pqExpectState({ => pq.push(99) })
        pqExpectState({ => let _ = pq.pop() })
        pqExpectState({ => pq.clear() })
        pqExpectState({ => let _ = pq.toArray() })
        pqExpectState({ => let _ = pq.iterator() })
        pqExpectState({ => let _ = popIt.next() })
    })
    @Expect(pq.pop(), Some(0))
    state.hook = None
    @Expect(pq.accessStateForTest, 0)
    pqExpectCme({ => let _ = popIt.next() })

    let capBefore = pq.heapCapacityForTest
    pq.clear()
    @Expect(pq.isEmpty)
    @Expect(pq.heapCapacityForTest, capBefore)
    let emptyIt = pq.iterator()
    pq.clear()
    @Expect(emptyIt.next().isNone())
}

private func pqPushTracked(pq: PriorityQueue<PqObj>, prio: Int64): WeakRef<PqObj> {
    let obj = PqObj(prio)
    let wr = WeakRef(obj, CleanupPolicy.EAGER)
    pq.push(obj)
    wr
}

private func pqAbandoned(): (Iterator<PqObj>, WeakRef<PqObj>) {
    let pq = PriorityQueue<PqObj>(4, { a, b => intCmp(a.prio, b.prio) })
    let wr = pqPushTracked(pq, 2)
    let staleIt = pq.iterator()
    let _ = pqPushTracked(pq, 1)
    (staleIt, wr)
}

private func pqClearDropped(): (PriorityQueue<PqObj>, WeakRef<PqObj>, WeakRef<PqObj>) {
    let clearPq = PriorityQueue<PqObj>(4, { a, b => intCmp(a.prio, b.prio) })
    let rc1 = pqPushTracked(clearPq, 10)
    let rc2 = pqPushTracked(clearPq, 20)
    clearPq.clear()
    (clearPq, rc1, rc2)
}

private func pqGrowthAfterPop(): (PriorityQueue<PqObj>, WeakRef<PqObj>) {
    let pq = PriorityQueue<PqObj>(8, { a, b => intCmp(a.prio, b.prio) })
    let rDrop = pqPushTracked(pq, 1)
    let _ = pqPushTracked(pq, 2)
    let _ = pqPushTracked(pq, 3)
    let _ = pqPushTracked(pq, 4)
    let _ = pq.pop()
    let _ = pqPushTracked(pq, 5)
    let _ = pqPushTracked(pq, 6)
    (pq, rDrop)
}

private func pqExhaustedIter(): (Iterator<PqObj>, WeakRef<PqObj>) {
    let pq = PriorityQueue<PqObj>(4, { a, b => intCmp(a.prio, b.prio) })
    let wr = pqPushTracked(pq, 7)
    let it = pq.iterator()
    let _ = it.next()
    let _ = it.next()
    (it, wr)
}

@Test
func priorityQueueWeakRefReleases(): Unit {
    let pq = PriorityQueue<PqObj>(8, { a, b => intCmp(a.prio, b.prio) })
    let r1 = pqPushTracked(pq, 1)
    let r2 = pqPushTracked(pq, 5)
    let r3 = pqPushTracked(pq, 3)
    let _ = pq.pop()
    pqForceGc()
    @Expect(r1.value.isNone())
    @Expect(r2.value.isSome())
    @Expect(r3.value.isSome())
    @Expect(pq.size, 2)

    let (clearPq, rc1, rc2) = pqClearDropped()
    pqForceGc()
    @Expect(rc1.value.isNone())
    @Expect(rc2.value.isNone())
    @Expect(clearPq.isEmpty)

    let (grownPq, rDrop) = pqGrowthAfterPop()
    pqForceGc()
    @Expect(rDrop.value.isNone())
    @Expect(grownPq.heapCapacityForTest > 4)

    let (doneIt, doneRef) = pqExhaustedIter()
    pqForceGc()
    @Expect(doneRef.value.isNone())
    @Expect(doneIt.next().isNone())

    let (staleIt, abRef) = pqAbandoned()
    pqForceGc()
    @Expect(abRef.value.isNone())
    pqExpectCme({ => let _ = staleIt.next() })
}

@Test
func priorityQueueDifferentialMatchesSortedModel(): Unit {
    let limits: Array<Int64> = [0, 1, 2, 3, 4, 33]
    var rng: UInt64 = 0xC3A2_0001_5EEDu64
    for (limit in limits) {
        let pq = PriorityQueue<Int64>(limit, intCmp)
        let model = ArrayList<Int64>()
        for (step in 0..900) {
            rng = pqXorShift(rng)
            let op = Int64(rng % 4u64)
            if (op <= 1) {
                let x = Int64((rng >> 8) % 25u64)
                if (model.size == limit) {
                    pqExpectState({ => pq.push(x) })
                } else {
                    pq.push(x)
                    model.add(x)
                }
            } else if (op == 2) {
                if (model.size == 0) {
                    @Expect(pq.pop().isNone())
                } else {
                    var minIdx: Int64 = 0
                    for (i in 1..model.size) {
                        if (model[i] < model[minIdx]) { minIdx = i }
                    }
                    let expected = model.remove(at: minIdx)
                    @Expect(pq.pop(), Some(expected))
                }
            } else {
                if (model.size == 0) {
                    @Expect(pq.peek().isNone())
                } else {
                    var minVal = model[0]
                    for (i in 1..model.size) {
                        if (model[i] < minVal) { minVal = model[i] }
                    }
                    @Expect(pq.peek(), Some(minVal))
                }
            }
            if (step % 150 == 149) {
                pq.clear()
                model.clear()
            }
            if (pq.size != model.size || pq.heapCapacityForTest > limit) {
                @Fail("priorityQueue diff mismatch seed=${0xC3A2_0001_5EEDu64} limit=${limit} step=${step}")
            }
            if (step % 30 == 0) {
                let iterOut = ArrayList<Int64>()
                for (item in pq) { iterOut.add(item) }
                @Expect(iterOut.toArray(), pq.toArray())
            }
        }
    }
}
