package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}
import std.unittest.*
import std.unittest.testmacro.*

private func pqXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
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
func priorityQueueNaturalAndExplicitOrder(): Unit {
    pqExpectArg({ => let _ = PriorityQueue<Int64>.natural(-1) })
    let words = PriorityQueue<String>.natural(4)
    for (word in ["z", "b", "b", "a"]) {
        words.push(word)
    }
    for (word in ["a", "b", "b", "z"]) {
        @Expect(words.pop(), Some(word))
    }
    @Expect(words.pop().isNone())
    let queue = PriorityQueue<Int64>.natural(3)
    let descending = PriorityQueue<Int64>(3, { a, b => intCmp(b, a) })
    for (value in [Int64.Max, 0, Int64.Min]) {
        queue.push(value)
        descending.push(value)
    }
    let it = queue.iterator()
    pqExpectState({ => queue.push(1) })
    @Expect(it.next(), Some(Int64.Min))
    @Expect(queue.peek(), Some(Int64.Min))
    @Expect(queue.pop(), Some(Int64.Min))
    pqExpectCme({ => let _ = it.next() })
    @Expect(descending.pop(), Some(Int64.Max))
    @Expect(queue.pop(), Some(0))
    @Expect(queue.pop(), Some(Int64.Max))
    @Expect(queue.pop().isNone())
    queue.push(1)
    queue.clear()
    @Expect(queue.isEmpty)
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
func priorityQueueGrowthFailureKeepsCustomOrder(): Unit {
    let state = PqCmpState()
    let pq = PriorityQueue<Int64>(9, { a, b =>
        state.calls++
        if (state.calls == state.failOnCall) { throw PqProbeException("growth") }
        intCmp(b, a)
    })
    for (v in [3, 8, 7, 2]) { pq.push(v) }
    let before = pq.toArray()
    let it = pq.iterator()
    state.failOnCall = state.calls + 1
    try {
        pq.push(10)
        @Fail("Expected comparison failure during growth")
    } catch (_: PqProbeException) {}
    @Expect(pq.heapCapacityForTest, 4)
    @Expect(pq.toArray(), before)
    @Expect(it.next(), Some(8))
    before[0] = -1
    @Expect(pq.peek(), Some(8))
    pq.push(10)
    for (v in [10, 8, 7, 3, 2]) { @Expect(pq.pop(), Some(v)) }
    @Expect(pq.pop().isNone())
}

@Test
func priorityQueueObjectComparatorRollback(): Unit {
    let state = PqCmpState()
    let pq = PriorityQueue<PqObj>(1025, { a, b =>
        state.calls++
        if (let Some(hook) <- state.hook) { hook() }
        if (state.calls == state.failOnCall) { throw PqProbeException("object comparison") }
        intCmp(a.prio, b.prio)
    })
    for (v in 1..=4) { pq.push(PqObj(v)) }
    let before = pq.toArray()
    let it = pq.iterator()
    state.hook = Some({ =>
        pqExpectState({ => pq.clear() })
        pqExpectState({ => let _ = pq.peek() })
        pqExpectState({ => let _ = it.next() })
    })
    state.failOnCall = state.calls + 2
    try {
        pq.push(PqObj(0))
        @Fail("Expected comparison failure after preparing growth")
    } catch (_: PqProbeException) {}
    @Expect(pq.heapCapacityForTest, 4)
    @Expect(pq.size, 4)
    @Expect(refEq(it.next().getOrThrow(), before[0]))
    state.failOnCall = state.calls + 2
    try {
        let _ = pq.pop()
        @Fail("Expected comparison failure before committing descent")
    } catch (_: PqProbeException) {}
    state.hook = None
    let after = pq.toArray()
    @Expect(after.size, before.size)
    for (i in 0..before.size) { @Expect(refEq(after[i], before[i])) }
    @Expect(refEq(it.next().getOrThrow(), before[1]))
    @Expect(refEq(pq.pop().getOrThrow(), before[0]))
    pqExpectCme({ => let _ = it.next() })
}

@Test
func priorityQueueComparatorFailureAfterDescent(): Unit {
    let calls = ArrayList<Int64>()
    let pq = PriorityQueue<Int64>(7, { a, b =>
        calls.add(a)
        calls.add(b)
        if (calls.size == 8 && a == 4 && b == 7) { throw PqProbeException("second level") }
        intCmp(a, b)
    })
    for (v in 1..=7) { pq.push(v) }
    calls.clear()
    let it = pq.iterator()
    try {
        let _ = pq.pop()
        @Fail("Expected second-level comparison failure")
    } catch (_: PqProbeException) {}
    @Expect(calls.toArray(), [3, 2, 2, 7, 5, 4, 4, 7])
    @Expect(pq.toArray(), [1, 2, 3, 4, 5, 6, 7])
    @Expect(it.next(), Some(1))
    @Expect(pq.pop(), Some(1))
    @Expect(pq.toArray(), [2, 4, 3, 7, 5, 6])
    pqExpectCme({ => let _ = it.next() })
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
    forceCollectionGc(pq)
    @Expect(r1.value.isNone())
    @Expect(r2.value.isSome())
    @Expect(r3.value.isSome())
    @Expect(pq.size, 2)

    let (clearPq, rc1, rc2) = pqClearDropped()
    forceCollectionGc(clearPq)
    @Expect(rc1.value.isNone())
    @Expect(rc2.value.isNone())
    @Expect(clearPq.isEmpty)

    let (grownPq, rDrop) = pqGrowthAfterPop()
    forceCollectionGc(grownPq)
    @Expect(rDrop.value.isNone())
    @Expect(grownPq.heapCapacityForTest > 4)

    let (doneIt, doneRef) = pqExhaustedIter()
    forceCollectionGc(doneIt)
    @Expect(doneRef.value.isNone())
    @Expect(doneIt.next().isNone())

    let (staleIt, abRef) = pqAbandoned()
    forceCollectionGc(staleIt)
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

private func strNaturalCmp(a: String, b: String): Int64 {
    if (a < b) { -1 } else if (b < a) { 1 } else { 0 }
}

@Test
func priorityQueueStringNaturalUtf8AndHeapOrderParity(): Unit {
    pqExpectArg({ => let _ = PriorityQueue<String>.natural(-1) })
    let zero = PriorityQueue<String>.natural(0)
    @Expect(zero.maxSize, 0)
    @Expect(zero.isEmpty)
    @Expect(zero.peek().isNone())
    @Expect(zero.pop().isNone())
    pqExpectState({ => zero.push("a") })
    zero.clear()

    let longPrefix = String(Array<Rune>(32, repeat: r'p'))
    let corpus: Array<String> = [
        "", "\u{0}", "a", "a", "aa", "ab", "b", "z",
        "α", "β", "中", "文", "\u{1f600}", "\u{1f601}", "\u{1f600}a", "\u{7f}", "\u{80}", "\u{7ff}", "\u{800}", "\u{ffff}", "\u{10000}", "\u{10ffff}",
        longPrefix + "a", longPrefix + "a", longPrefix + "b", longPrefix + "c"
    ]
    let nat = PriorityQueue<String>.natural(32)
    let exp = PriorityQueue<String>(1025, strNaturalCmp)
    var rng: UInt64 = 0x57B1_0002_CAFEu64
    for (step in 0..400) {
        rng = pqXorShift(rng)
        let op = Int64(rng % 3u64)
        if (op <= 1 && nat.size < 32) {
            let s = corpus[Int64((rng >> 8) % UInt64(corpus.size))]
            nat.push(s)
            exp.push(s)
        } else {
            @Expect(nat.pop(), exp.pop())
        }
        if (step % 25 == 0) {
            @Expect(nat.peek(), exp.peek())
            @Expect(nat.toArray(), exp.toArray())
            let iterOut = ArrayList<String>()
            for (item in nat) { iterOut.add(item) }
            @Expect(iterOut.toArray(), nat.toArray())
        }
        if (step % 120 == 119) {
            let wasNonEmpty = !nat.isEmpty
            let it = nat.iterator()
            nat.clear()
            exp.clear()
            if (wasNonEmpty) {
                pqExpectCme({ => let _ = it.next() })
            } else {
                @Expect(it.next().isNone())
            }
        }
    }
    while (let Some(v) <- nat.pop()) {
        @Expect(Some(v), exp.pop())
    }
    @Expect(exp.pop().isNone())
    @Expect(nat.isEmpty)

    // Non-empty clear invalidates iterator; empty clear does not.
    nat.push("x")
    let liveIt = nat.iterator()
    nat.clear()
    pqExpectCme({ => let _ = liveIt.next() })
    let emptyIt = nat.iterator()
    nat.clear()
    @Expect(emptyIt.next().isNone())
    @Expect(nat.heapCapacityForTest <= 32)
}

@Test
func priorityQueueStringRankedCustomOrderAndLimit(): Unit {
    let state = PqCmpState()
    let pq = PriorityQueue<String>(1024, { a, b =>
        state.calls++
        if (a > b) { -1 } else if (a < b) { 1 } else { 0 }
    })
    for (i in 0..1024) { pq.push("common-prefix-${1000 + (i * 37) % 1024}") }
    let calls = state.calls
    pqExpectState({ => pq.push("overflow") })
    let snapshot = pq.toArray()
    var pos: Int64 = 0
    for (value in pq) {
        @Expect(value, "common-prefix-${2023 - pos}")
        @Expect(snapshot[pos], value)
        pos++
    }
    @Expect(pos, 1024)
    snapshot[0] = "independent"
    @Expect(pq.peek(), Some("common-prefix-2023"))
    for (i in 0..1024) { @Expect(pq.pop(), Some("common-prefix-${2023 - i}")) }
    @Expect(pq.pop().isNone())
    @Expect(state.calls, calls)
    for (v in ["\u{0}", "", "z", "z", "a\u{0}", "a"]) { pq.push(v) }
    @Expect(pq.toArray(), ["z", "z", "a\u{0}", "a", "\u{0}", ""])
    let it = pq.iterator()
    pq.clear()
    pqExpectCme({ => let _ = it.next() })
    pq.push("reuse")
    @Expect(pq.pop(), Some("reuse"))
}

@Test
func priorityQueueStringRankedFallbackFailure(): Unit {
    let state = PqCmpState()
    let pq = PriorityQueue<String>(16, { a, b =>
        state.calls++
        if (state.calls == state.failOnCall) { throw PqProbeException("fallback") }
        strNaturalCmp(a, b)
    })
    for (v in ["d", "c", "b", "a"]) { pq.push("abcdefgh${v}") }
    let it = pq.iterator()
    state.failOnCall = state.calls + 2
    try {
        pq.push("abcdefgh0")
        @Fail("Expected comparator failure inside fallback search")
    } catch (_: PqProbeException) {}
    @Expect(pq.heapCapacityForTest, 4)
    @Expect(pq.toArray(), ["abcdefgha", "abcdefghb", "abcdefghc", "abcdefghd"])
    @Expect(it.next(), Some("abcdefgha"))
    pq.push("abcdefgh0")
    pqExpectCme({ => let _ = it.next() })
    @Expect(pq.pop(), Some("abcdefgh0"))
}

@Test
func priorityQueueStringExplicitOrderAtomicityAndReentry(): Unit {
    // Non-natural comparator: longest first, then reverse lexicographical.
    let byLenDesc = PriorityQueue<String>(6, { a, b =>
        if (a.size != b.size) {
            if (a.size > b.size) { -1 } else { 1 }
        } else if (a > b) {
            -1
        } else if (a < b) {
            1
        } else {
            0
        }
    })
    for (s in ["a", "bb", "ab", "ccc", "z", "cc"]) {
        byLenDesc.push(s)
    }
    @Expect(byLenDesc.toArray(), ["ccc", "cc", "bb", "ab", "z", "a"])
    for (expected in ["ccc", "cc", "bb", "ab", "z", "a"]) {
        @Expect(byLenDesc.pop(), Some(expected))
    }
    @Expect(byLenDesc.pop().isNone())

    // Fail during the read-only rebound after choosing both children.
    let calls = ArrayList<String>()
    let tracePq = PriorityQueue<String>(1025, { a, b =>
        calls.add(a)
        calls.add(b)
        if (calls.size == 6 && a == "g" && b == "d") {
            throw PqProbeException("string second level")
        }
        strNaturalCmp(a, b)
    })
    for (s in ["a", "b", "c", "d", "e", "f", "g"]) { tracePq.push(s) }
    calls.clear()
    let traceIt = tracePq.iterator()
    try {
        let _ = tracePq.pop()
        @Fail("Expected second-level string comparison failure")
    } catch (_: PqProbeException) {}
    @Expect(calls.toArray(), ["c", "b", "e", "d", "g", "d"])
    @Expect(tracePq.toArray(), ["a", "b", "c", "d", "e", "f", "g"])
    @Expect(traceIt.next(), Some("a"))
    @Expect(tracePq.pop(), Some("a"))
    @Expect(tracePq.toArray(), ["b", "d", "c", "g", "e", "f"])
    pqExpectCme({ => let _ = traceIt.next() })

    // Growth failure atomicity and reentry checks.
    let state = PqCmpState()
    let pq = PriorityQueue<String>(9, { a, b =>
        state.calls++
        if (let Some(hook) <- state.hook) { hook() }
        if (state.calls == state.failOnCall) { throw PqProbeException("string cmp") }
        strNaturalCmp(a, b)
    })
    for (s in ["d", "b", "c", "e"]) { pq.push(s) }
    let before = pq.toArray()
    let it = pq.iterator()
    state.failOnCall = state.calls + 1
    try {
        pq.push("a")
        @Fail("Expected string growth failure")
    } catch (_: PqProbeException) {}
    @Expect(pq.accessStateForTest, 0)
    @Expect(pq.heapCapacityForTest, 4)
    @Expect(pq.toArray(), before)
    @Expect(it.next(), Some("b"))

    state.failOnCall = -1
    state.hook = Some({ =>
        @Expect(pq.size, 4)
        @Expect(pq.maxSize, 9)
        @Expect(!pq.isEmpty)
        pqExpectState({ => let _ = pq.peek() })
        pqExpectState({ => pq.push("z") })
        pqExpectState({ => let _ = pq.pop() })
        pqExpectState({ => pq.clear() })
        pqExpectState({ => let _ = pq.toArray() })
        pqExpectState({ => let _ = pq.iterator() })
        pqExpectState({ => let _ = it.next() })
    })
    pq.push("a")
    state.hook = None
    @Expect(pq.accessStateForTest, 0)
    pqExpectCme({ => let _ = it.next() })
    @Expect(pq.pop(), Some("a"))
    @Expect(pq.pop(), Some("b"))
    pq.clear()
    @Expect(pq.isEmpty)
}

private struct PqPairValue <: Comparable<PqPairValue> & Equatable<PqPairValue> {
    let major: Int64
    let minor: Int64

    init(major: Int64, minor: Int64) {
        this.major = major
        this.minor = minor
    }

    public func compare(other: PqPairValue): Ordering {
        if (major == other.major) {
            minor.compare(other.minor)
        } else {
            major.compare(other.major)
        }
    }

    public operator func ==(other: PqPairValue): Bool {
        major == other.major && minor == other.minor
    }

    public operator func !=(other: PqPairValue): Bool {
        !(this == other)
    }
}

@Test
func priorityQueuePackedInsertionAtEveryGap(): Unit {
    for (length in 0..34) {
        for (gap in 0..=length) {
            let pq = PriorityQueue<UInt32>(length + 1, { a, b => if (a > b) { -1 } else { 0 } })
            for (i in 0..length) { pq.push(UInt32(2 * i + 1)) }
            pq.push(UInt32(2 * gap))
            let expected = Array<UInt32>(length + 1, { i =>
                let rank = length - i
                if (rank == gap) {
                    UInt32(2 * gap)
                } else if (rank > gap) {
                    UInt32(2 * rank - 1)
                } else {
                    UInt32(2 * rank + 1)
                }
            })
            @Expect(pq.toArray(), expected)
            for (v in expected) { @Expect(pq.pop(), Some(v)) }
            @Expect(pq.pop().isNone())
        }
    }
}

@Test
func priorityQueuePackedSecondProbeFailureKeepsGrowthPrivate(): Unit {
    let state = PqCmpState()
    let pq = PriorityQueue<UInt64>(8, { a, b =>
        state.calls++
        if (state.calls == state.failOnCall) { throw PqProbeException("second comparison") }
        if (a < b) { -1 } else { 0 }
    })
    for (v in [0u64, 2u64, 4u64, UInt64.Max]) { pq.push(v) }
    let it = pq.iterator()
    state.calls = 0
    state.failOnCall = 2
    try {
        pq.push(3)
        @Fail("Expected comparator failure")
    } catch (_: PqProbeException) {}
    @Expect(pq.heapCapacityForTest, 4)
    @Expect(pq.toArray(), [0u64, 2u64, 4u64, UInt64.Max])
    @Expect(it.next(), Some(0u64))
    state.failOnCall = -1
    pq.push(3)
    pqExpectCme({ => let _ = it.next() })
    @Expect(pq.toArray(), [0u64, 2u64, 3u64, 4u64, UInt64.Max])
    pq.clear()
    pq.push(UInt64.Max)
    @Expect(pq.pop(), Some(UInt64.Max))
    @Expect(pq.isEmpty)
}

@Test
func priorityQueueOrderedListPreservesNoneAndReusesClearedCapacity(): Unit {
    let pq = PriorityQueue<Option<Int32>>(32, { a, b =>
        intCmp(Int64(a ?? -1i32), Int64(b ?? -1i32))
    })
    for (i in 0..16) { pq.push(Some(Int32(i))) }
    pq.push(None)
    @Expect(pq.peek().getOrThrow().isNone())
    @Expect(pq.pop().getOrThrow().isNone())
    @Expect(pq.pop().getOrThrow(), Some(0i32))
    let it = pq.iterator()
    pq.clear()
    pqExpectCme({ => let _ = it.next() })
    pq.push(Some(2))
    pq.push(None)
    pq.push(Some(1))
    @Expect(pq.pop().getOrThrow().isNone())
    @Expect(pq.pop().getOrThrow(), Some(1i32))
    @Expect(pq.pop().getOrThrow(), Some(2i32))
    @Expect(pq.pop().isNone())
}

@Test
func priorityQueueSmallGenericExplicitOrderAndNoPopCompare(): Unit {
    // Non-natural comparator on value struct: sort by minor ascending, then major descending.
    let state = PqCmpState()
    let pq = PriorityQueue<PqPairValue>(16, { a, b =>
        state.calls++
        if (a.minor != b.minor) {
            intCmp(a.minor, b.minor)
        } else {
            intCmp(b.major, a.major)
        }
    })
    let inputs = [
        PqPairValue(1, 3), PqPairValue(5, 1), PqPairValue(2, 2),
        PqPairValue(9, 1), PqPairValue(4, 3), PqPairValue(7, 2)
    ]
    for (v in inputs) { pq.push(v) }
    let expected: Array<PqPairValue> = [
        PqPairValue(9, 1), PqPairValue(5, 1),
        PqPairValue(7, 2), PqPairValue(2, 2),
        PqPairValue(4, 3), PqPairValue(1, 3)
    ]
    let callsAfterPush = state.calls
    // Small generic queue exposes dequeue order in both toArray() and iterator().
    @Expect(pq.toArray(), expected)
    let iterOut = ArrayList<PqPairValue>()
    for (v in pq) { iterOut.add(v) }
    @Expect(iterOut.toArray(), expected)
    @Expect(state.calls, callsAfterPush)
    // Pop must be O(1) with zero comparator calls.
    for (v in expected) { @Expect(pq.pop(), Some(v)) }
    @Expect(pq.pop().isNone())
    @Expect(state.calls, callsAfterPush)
}

@Test
func priorityQueueSmallGenericReentryAndAtomicity(): Unit {
    let state = PqCmpState()
    let pq = PriorityQueue<PqObj>(8, { a, b =>
        state.calls++
        if (let Some(hook) <- state.hook) { hook() }
        if (state.calls == state.failOnCall) { throw PqProbeException("small generic") }
        intCmp(a.prio, b.prio)
    })
    for (v in [40, 10, 30, 20]) { pq.push(PqObj(v)) }
    let before = pq.toArray()
    @Expect(before.size, 4)
    @Expect(before[0].prio, 10)
    @Expect(before[3].prio, 40)
    let it = pq.iterator()

    // Throw during growth comparison leaves capacity, order, and iterator intact.
    state.failOnCall = state.calls + 1
    try {
        pq.push(PqObj(5))
        @Fail("Expected comparison failure during small generic growth")
    } catch (_: PqProbeException) {}
    @Expect(pq.accessStateForTest, 0)
    @Expect(pq.heapCapacityForTest, 4)
    @Expect(pq.size, 4)
    @Expect(refEq(it.next().getOrThrow(), before[0]))

    // Reentry during push rejects all reads/mutations/iterator advances.
    state.failOnCall = -1
    state.hook = Some({ =>
        @Expect(pq.size, 4)
        @Expect(pq.maxSize, 8)
        @Expect(!pq.isEmpty)
        pqExpectState({ => let _ = pq.peek() })
        pqExpectState({ => pq.push(PqObj(99)) })
        pqExpectState({ => let _ = pq.pop() })
        pqExpectState({ => pq.clear() })
        pqExpectState({ => let _ = pq.toArray() })
        pqExpectState({ => let _ = pq.iterator() })
        pqExpectState({ => let _ = it.next() })
    })
    pq.push(PqObj(5))
    state.hook = None
    @Expect(pq.accessStateForTest, 0)
    pqExpectCme({ => let _ = it.next() })
    @Expect(pq.pop().getOrThrow().prio, 5)
    @Expect(pq.pop().getOrThrow().prio, 10)
}

@Test
func priorityQueueSmallVsLargeNaturalAndExplicitMixedMode(): Unit {
    let smallNat = PriorityQueue<PqPairValue>.natural(16)
    let largeNat = PriorityQueue<PqPairValue>.natural(1025)
    let smallExp = PriorityQueue<Int32>(16, { a, b => if (a < b) { -1 } else if (b < a) { 1 } else { 0 } })
    let largeExp = PriorityQueue<Int32>(1025, { a, b => if (a < b) { -1 } else if (b < a) { 1 } else { 0 } })

    let vals = [12, 3, 19, 1, 7, 15, 5, 11, 2, 17]
    for (v in vals) {
        let pair = PqPairValue(v / 4, v % 4)
        smallNat.push(pair)
        largeNat.push(pair)
        smallExp.push(Int32(v))
        largeExp.push(Int32(v))
    }

    // Small queues expose sorted dequeue order in snapshots.
    let snSnap = smallNat.toArray()
    let seSnap = smallExp.toArray()
    for (i in 1..snSnap.size) {
        @Expect(snSnap[i - 1].compare(snSnap[i]) != Ordering.GT)
        @Expect(seSnap[i - 1] <= seSnap[i])
    }

    // Small and large queues yield identical dequeue sequences.
    while (let Some(v) <- smallNat.pop()) {
        @Expect(Some(v), largeNat.pop())
    }
    @Expect(largeNat.pop().isNone())

    while (let Some(v) <- smallExp.pop()) {
        @Expect(Some(v), largeExp.pop())
    }
    @Expect(largeExp.pop().isNone())

    // Boundary maxSize=1024 uses sorted order without pop comparisons; maxSize=1025 remains a heap.
    let boundary = PriorityQueue<UInt64>.natural(1024)
    for (i in 0..1024) { boundary.push(UInt64((i * 37) & 1023)) }
    let bSnap = boundary.toArray()
    for (i in 1..bSnap.size) { @Expect(bSnap[i - 1] <= bSnap[i]) }
    @Expect(boundary.pop(), Some(0u64))
    @Expect(boundary.size, 1023)
}
