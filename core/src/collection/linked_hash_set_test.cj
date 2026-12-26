package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}
import std.runtime.gc
import std.unittest.*
import std.unittest.testmacro.*

private func lhsXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private func lhsScrubStack(depth: Int64): Int64 {
    let a = depth * 3 + 1
    let b = depth * 5 + 2
    let c = depth * 7 + 3
    if (depth <= 0) { return a + b + c }
    lhsScrubStack(depth - 1) ^ a ^ b ^ c
}

private func lhsAllocNoise(): Int64 {
    var acc: Int64 = 0
    for (i in 0..512) {
        let arr = Array<Byte>(4096, repeat: UInt8(i & 0x7f))
        acc += Int64(arr[0])
    }
    acc
}

private func lhsForceGc(): Unit {
    for (_ in 0..3) {
        let _ = lhsScrubStack(64)
        gc(heavy: true)
        let _ = blackBox(lhsAllocNoise())
    }
    let _ = lhsScrubStack(64)
    gc(heavy: true)
}

private class SetKey <: Hashable & Equatable<SetKey> {
    let id: Int64
    let tag: String

    init(id: Int64, tag: String) {
        this.id = id
        this.tag = tag
    }

    public func hashCode(): Int64 { id.hashCode() }

    public operator func ==(other: SetKey): Bool { id == other.id }
}

private class SetSpyState {
    var hashes: Int64 = 0
    var eqs: Int64 = 0
    var onHash: ?() -> Unit = None
}

private class SetSpyKey <: Hashable & Equatable<SetSpyKey> {
    let id: Int64
    let state: SetSpyState

    init(id: Int64, state: SetSpyState) {
        this.id = id
        this.state = state
    }

    public func hashCode(): Int64 {
        state.hashes++
        if (let Some(hook) <- state.onHash) { hook() }
        id.hashCode()
    }

    public operator func ==(other: SetSpyKey): Bool {
        state.eqs++
        id == other.id
    }
}

private class SetFlakyProbe {
    var flipFirst: Bool
    var hashes: Int64 = 0

    init(flipFirst: Bool) {
        this.flipFirst = flipFirst
    }
}

private class SetFlakyKey <: Hashable & Equatable<SetFlakyKey> {
    let id: Int64
    let probe: SetFlakyProbe

    init(id: Int64, probe: SetFlakyProbe) {
        this.id = id
        this.probe = probe
    }

    public func hashCode(): Int64 {
        probe.hashes++
        if (probe.flipFirst && probe.hashes == 1) { return 7 }
        id
    }

    public operator func ==(other: SetFlakyKey): Bool { id == other.id }
}

private func lhsExpectArg(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}
}

private func lhsExpectState(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalStateException")
    } catch (_: IllegalStateException) {}
}

private func lhsExpectBounds(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IndexOutOfBoundsException")
    } catch (_: IndexOutOfBoundsException) {}
}

private func lhsExpectCme(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

@Test
func linkedHashSetCapacityOrderAndIdentity(): Unit {
    lhsExpectArg({ => let _ = LinkedHashSet<String>(-1) })
    lhsExpectArg({ => let _ = LinkedHashSet<String>(Int64.Min) })

    let zero = LinkedHashSet<SetSpyKey>(0)
    let spyState = SetSpyState()
    let spy = SetSpyKey(1, spyState)
    @Expect(zero.maxSize, 0)
    @Expect(zero.orderCapacityForTest, 0)
    @Expect(!zero.contains(spy))
    @Expect(!zero.remove(spy))
    lhsExpectState({ => let _ = zero.add(spy) })
    @Expect(spyState.hashes, 0)
    @Expect(spyState.eqs, 0)

    let set = LinkedHashSet<SetKey>(2)
    @Expect(set.add(SetKey(2, "first")))
    @Expect(set.add(SetKey(1, "second")))
    @Expect(set.orderCapacityForTest, 2)
    let itFull = set.iterator()
    @Expect(!set.add(SetKey(2, "dup")))
    @Expect(itFull.next().getOrThrow().tag, "first")
    lhsExpectState({ => let _ = set.add(SetKey(3, "overflow")) })
    @Expect(set.size, 2)
    @Expect(set.elementAt(0).tag, "first")
    @Expect(set.elementAt(1).tag, "second")
    @Expect(itFull.next().getOrThrow().tag, "second")
    @Expect(itFull.next().isNone())

    @Expect(set.remove(SetKey(2, "probe")))
    @Expect(set.add(SetKey(2, "reinserted")))
    @Expect(set.elementAt(0).tag, "second")
    @Expect(set.elementAt(1).tag, "reinserted")
    let snap = set.toArray()
    snap[0] = SetKey(99, "tampered")
    @Expect(set.elementAt(0).tag, "second")

    lhsExpectBounds({ => let _ = set.elementAt(-1) })
    lhsExpectBounds({ => let _ = set.elementAt(2) })

    let optSet = LinkedHashSet<Option<Int64>>(2)
    @Expect(optSet.add(None))
    @Expect(!optSet.add(None))
    @Expect(optSet.contains(None))
    @Expect(optSet.elementAt(0).isNone())
    @Expect(optSet.add(Some(1)))
    @Expect(optSet.size, 2)
}

@Test
func linkedHashSetReentryClearAndFlakyGuard(): Unit {
    let state = SetSpyState()
    let set = LinkedHashSet<SetSpyKey>(4)
    let k1 = SetSpyKey(1, state)
    @Expect(set.add(k1))
    @Expect(state.hashes, 1)

    let it = set.iterator()
    state.onHash = Some({ =>
        @Expect(set.size, 1)
        @Expect(set.maxSize, 4)
        @Expect(!set.isEmpty)
        lhsExpectState({ => let _ = set.contains(k1) })
        lhsExpectState({ => let _ = set.add(k1) })
        lhsExpectState({ => let _ = set.remove(k1) })
        lhsExpectState({ => set.clear() })
        lhsExpectState({ => let _ = set.elementAt(0) })
        lhsExpectState({ => let _ = set.toArray() })
        lhsExpectState({ => let _ = set.iterator() })
        lhsExpectState({ => let _ = it.next() })
    })
    @Expect(!set.add(k1))
    state.onHash = None
    @Expect(set.accessStateForTest, 0)
    @Expect(it.next().getOrThrow().id, 1)
    @Expect(it.next().isNone())

    let stale = set.iterator()
    let capBefore = set.orderCapacityForTest
    set.clear()
    @Expect(set.isEmpty)
    @Expect(set.orderCapacityForTest, capBefore)
    lhsExpectCme({ => let _ = stale.next() })
    lhsExpectCme({ => let _ = stale.next() })

    let emptyIt = set.iterator()
    set.clear()
    @Expect(emptyIt.next().isNone())

    // Empty-after-clear add uses a single lookup.
    let s2 = SetSpyState()
    let freshKey = SetSpyKey(10, s2)
    @Expect(set.add(freshKey))
    @Expect(s2.hashes, 1)

    // Remove compaction does not rehash suffix keys.
    let k2 = SetSpyKey(20, s2)
    let k3 = SetSpyKey(30, s2)
    @Expect(set.add(k2))
    @Expect(set.add(k3))
    let hashesBefore = s2.hashes
    @Expect(set.remove(freshKey))
    @Expect(s2.hashes - hashesBefore, 1)

    // Boundary growth path (count == order.size < limit) runs contains then addIfAbsent,
    // so a flaky key hash that flips between calls triggers the duplicate guard without corruption.
    let flakySet = LinkedHashSet<SetFlakyKey>(8)
    for (id in 1..5) {
        @Expect(flakySet.add(SetFlakyKey(id, SetFlakyProbe(false))))
    }
    @Expect(flakySet.orderCapacityForTest, 4)
    let beforeIt = flakySet.iterator()
    // Duplicate add at count == order.size < limit must not grow or invalidate.
    @Expect(!flakySet.add(SetFlakyKey(1, SetFlakyProbe(false))))
    @Expect(flakySet.orderCapacityForTest, 4)
    // Removing an absent key from a non-empty set must not invalidate live iterators.
    @Expect(!flakySet.remove(SetFlakyKey(999, SetFlakyProbe(false))))
    lhsExpectState({ => let _ = flakySet.add(SetFlakyKey(1, SetFlakyProbe(true))) })
    @Expect(flakySet.size, 4)
    @Expect(beforeIt.next().getOrThrow().id, 1)
}

private func lhsAddTracked(set: LinkedHashSet<SetKey>, id: Int64, tag: String): WeakRef<SetKey> {
    let key = SetKey(id, tag)
    let wr = WeakRef(key, CleanupPolicy.EAGER)
    let _ = set.add(key)
    wr
}

private func lhsAbandoned(): (Iterator<SetKey>, WeakRef<SetKey>) {
    let set = LinkedHashSet<SetKey>(8)
    let wr = lhsAddTracked(set, 1, "a")
    let staleIt = set.iterator()
    let _ = lhsAddTracked(set, 2, "b")
    (staleIt, wr)
}

private func lhsClearDropped(): (LinkedHashSet<SetKey>, WeakRef<SetKey>, WeakRef<SetKey>) {
    let clearSet = LinkedHashSet<SetKey>(4)
    let rc1 = lhsAddTracked(clearSet, 10, "c1")
    let rc2 = lhsAddTracked(clearSet, 11, "c2")
    clearSet.clear()
    (clearSet, rc1, rc2)
}

private func lhsExhaustedIter(): (Iterator<SetKey>, WeakRef<SetKey>) {
    let set = LinkedHashSet<SetKey>(4)
    let wr = lhsAddTracked(set, 5, "done")
    let it = set.iterator()
    let _ = it.next()
    let _ = it.next()
    (it, wr)
}

@Test
func linkedHashSetWeakRefReleases(): Unit {
    let set = LinkedHashSet<SetKey>(16)
    let r1 = lhsAddTracked(set, 1, "orig")
    let rDup = lhsAddTracked(set, 1, "dup")
    let r2 = lhsAddTracked(set, 2, "two")
    let _ = set.remove(SetKey(2, "probe"))
    for (i in 3..8) {
        let _ = lhsAddTracked(set, i, "g")
    }
    lhsForceGc()
    @Expect(r1.value.isSome())
    @Expect(rDup.value.isNone())
    @Expect(r2.value.isNone())
    @Expect(set.size, 6)

    let (clearSet, rc1, rc2) = lhsClearDropped()
    lhsForceGc()
    @Expect(rc1.value.isNone())
    @Expect(rc2.value.isNone())
    @Expect(clearSet.isEmpty)

    let (doneIt, doneRef) = lhsExhaustedIter()
    lhsForceGc()
    @Expect(doneRef.value.isNone())
    @Expect(doneIt.next().isNone())

    let (staleIt, abRef) = lhsAbandoned()
    lhsForceGc()
    @Expect(abRef.value.isNone())
    lhsExpectCme({ => let _ = staleIt.next() })
}

@Test
func linkedHashSetDifferentialMatchesReferenceModel(): Unit {
    let limits: Array<Int64> = [0, 1, 2, 4, 17]
    var rng: UInt64 = 0xC2_0002_5EEDu64
    for (limit in limits) {
        let set = LinkedHashSet<Int64>(limit)
        let model = ArrayList<Int64>()
        for (step in 0..1000) {
            rng = lhsXorShift(rng)
            let op = Int64(rng % 4u64)
            let key = Int64((rng >> 8) % UInt64(limit + 3))
            var pos: Int64 = -1
            for (i in 0..model.size) {
                if (model[i] == key) { pos = i; break }
            }
            if (op <= 1) {
                if (pos >= 0) {
                    @Expect(!set.add(key))
                } else if (model.size == limit) {
                    lhsExpectState({ => let _ = set.add(key) })
                } else {
                    @Expect(set.add(key))
                    model.add(key)
                }
            } else if (op == 2) {
                if (pos >= 0) {
                    @Expect(set.remove(key))
                    let _ = model.remove(at: pos)
                } else {
                    @Expect(!set.remove(key))
                }
            } else {
                @Expect(set.contains(key), pos >= 0)
            }
            if (step % 150 == 149) {
                set.clear()
                model.clear()
            }
            if (set.size != model.size || set.orderCapacityForTest > limit) {
                @Fail("linkedHashSet diff mismatch seed=${0xC2_0002_5EEDu64} limit=${limit} step=${step}")
            }
            @Expect(set.toArray(), model.toArray())
            if (step % 30 == 0) {
                let actual = ArrayList<Int64>()
                for (item in set) { actual.add(item) }
                @Expect(actual.toArray(), model.toArray())
            }
        }
    }
}
