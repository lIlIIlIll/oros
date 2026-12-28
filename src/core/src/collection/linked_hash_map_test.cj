package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}
import std.unittest.*
import std.unittest.testmacro.*

private func nextXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private class KeyBox <: Hashable & Equatable<KeyBox> {
    let id: Int64
    let tag: String

    init(id: Int64, tag: String) {
        this.id = id
        this.tag = tag
    }

    public func hashCode(): Int64 { id.hashCode() }

    public operator func ==(other: KeyBox): Bool { id == other.id }
}

private class CollideKey <: Hashable & Equatable<CollideKey> {
    let id: Int64

    init(id: Int64) {
        this.id = id
    }

    public func hashCode(): Int64 { 42 }

    public operator func ==(other: CollideKey): Bool { id == other.id }
}

private func captureRealOomError(): OutOfMemoryError {
    try {
        let bytes = blackBox(Array<Byte>(Int64.Max, repeat: 0)).size
        throw IllegalStateException("Expected OutOfMemoryError; allocated ${bytes}")
    } catch (error: OutOfMemoryError) {
        error
    }
}

private class BoolBox {
    var flag: Bool = false
}

private class IntBox {
    var count: Int64 = 0
}

private class ProbeException <: Exception {
    init(message: String) { super(message) }
}

private class CallbackState {
    var hashCalls: Int64 = 0
    var eqCalls: Int64 = 0
    var onHash: ?() -> Unit = None
}

private class SpyKey <: Hashable & Equatable<SpyKey> {
    let id: Int64
    let state: CallbackState

    init(id: Int64, state: CallbackState) {
        this.id = id
        this.state = state
    }

    public func hashCode(): Int64 {
        state.hashCalls++
        if (let Some(hook) <- state.onHash) {
            hook()
        }
        id.hashCode()
    }

    public operator func ==(other: SpyKey): Bool {
        state.eqCalls++
        id == other.id
    }
}

private class FlakyProbe {
    var flipAfterFirstHash: Bool
    var hashes: Int64 = 0

    init(flipAfterFirstHash: Bool) {
        this.flipAfterFirstHash = flipAfterFirstHash
    }
}

private class FlakyKey <: Hashable & Equatable<FlakyKey> {
    let id: Int64
    let probe: FlakyProbe

    init(id: Int64, probe: FlakyProbe) {
        this.id = id
        this.probe = probe
    }

    public func hashCode(): Int64 {
        probe.hashes++
        if (probe.flipAfterFirstHash && probe.hashes == 1) {
            return 7
        }
        id
    }

    public operator func ==(other: FlakyKey): Bool {
        id == other.id
    }
}

private class TrackedObj <: Hashable & Equatable<TrackedObj> {
    let id: Int64

    init(id: Int64) {
        this.id = id
    }

    public func hashCode(): Int64 { id.hashCode() }

    public operator func ==(other: TrackedObj): Bool { id == other.id }
}

private func expectIllegalArgument(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}
}

private func expectIllegalState(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalStateException")
    } catch (_: IllegalStateException) {}
}

private func expectIndexOutOfBounds(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IndexOutOfBoundsException")
    } catch (_: IndexOutOfBoundsException) {}
}

@Test
func linkedHashMapStringOrderAndReplacement(): Unit {
    let map = LinkedHashMap<String, String>(300)
    for (i in 0..300) { let _ = map.put("键${i}", "值${i}") }
    let it = map.iterator()
    expectIllegalState({ => let _ = map.put("", "full") })
    @Expect(map.remove("").isNone())
    @Expect(it.next().getOrThrow()[0], "键0")
    @Expect(map.put("键0", "值0"), Some("值0"))
    expectConcurrentModification({ => let _ = it.next() })
    for (i in 0..300:2) { @Expect(map.remove("键${i}"), Some("值${i}")) }
    let _ = map.put("键0", "")
    let pairs = map.toArray()
    let keys = map.keys()
    var cursor = 0
    for ((key, value) in map) {
        @Expect(key, keys[cursor])
        @Expect(key, pairs[cursor][0])
        @Expect(value, pairs[cursor][1])
        @Expect(map.get(key), Some(value))
        if (cursor < 150) { @Expect(key, "键${cursor * 2 + 1}") }
        cursor++
    }
    @Expect(cursor, 151)
    @Expect(map.keyAt(150), "键0")
    @Expect(map.valueAt(150), "")
    expectIndexOutOfBounds({ => let _ = map.keyAt(-1) })
    expectIndexOutOfBounds({ => let _ = map.valueAt(151) })
    let capacity = map.orderCapacityForTest
    map.clear()
    @Expect(map.isEmpty)
    @Expect(map.orderCapacityForTest, capacity)
    for (i in 0..300) { let _ = map.put("键${i}", "again") }
    @Expect(map.contains("键298"))
    @Expect(map.valueAt(299), "again")
}

private func expectConcurrentModification(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

private func drainValues<K, V>(map: LinkedHashMap<K, V>): Array<(K, V)> where K <: Hashable & Equatable<K> {
    let out = ArrayList<(K, V)>()
    for (entry in map) {
        out.add(entry)
    }
    out.toArray()
}

@Test
func capacityBoundsAndGrowthArithmetic(): Unit {
    expectIllegalArgument({ => let _ = LinkedHashMap<String, Int64>(-1) })
    expectIllegalArgument({ => let _ = LinkedHashMap<String, Int64>(Int64.Min) })

    let zeroMap = LinkedHashMap<SpyKey, Int64>(0)
    @Expect(zeroMap.maxSize, 0)
    @Expect(zeroMap.size, 0)
    @Expect(zeroMap.isEmpty)
    @Expect(zeroMap.orderCapacityForTest, 0)
    let spyState = CallbackState()
    let spy = SpyKey(1, spyState)
    @Expect(!zeroMap.contains(spy))
    @Expect(zeroMap.get(spy).isNone())
    @Expect(zeroMap.remove(spy).isNone())
    expectIndexOutOfBounds({ => let _ = zeroMap.keyAt(0) })
    expectIndexOutOfBounds({ => let _ = zeroMap.valueAt(0) })
    expectIllegalState({ => let _ = zeroMap.put(spy, 10) })
    @Expect(spyState.hashCalls, 0)
    @Expect(spyState.eqCalls, 0)
    @Expect(zeroMap.size, 0)
    @Expect(zeroMap.orderCapacityForTest, 0)
    @Expect(zeroMap.accessStateForTest, 0)

    let unbounded = LinkedHashMap<String, Int64>(Int64.Max)
    @Expect(unbounded.maxSize, Int64.Max)
    @Expect(unbounded.size, 0)
    @Expect(unbounded.isEmpty)
    @Expect(unbounded.orderCapacityForTest, 0)

    let small = LinkedHashMap<String, Int64>(2)
    @Expect(small.put("b", 1).isNone())
    @Expect(small.put("a", 2).isNone())
    @Expect(small.orderCapacityForTest, 2)
    expectIllegalState({ => let _ = small.put("c", 3) })
    @Expect(small.size, 2)
    @Expect(small.keyAt(0), "b")
    @Expect(small.keyAt(1), "a")
    @Expect(small.put("b", 3), Some(1))
    @Expect(small.valueAt(0), 3)

    // Package-internal growth arithmetic boundary checks around small limits and Int64.Max.
    @Expect(nextOrderCapacity(0, 0), 0)
    @Expect(nextOrderCapacity(0, 1), 1)
    @Expect(nextOrderCapacity(0, 2), 2)
    @Expect(nextOrderCapacity(0, 3), 3)
    @Expect(nextOrderCapacity(0, 4), 4)
    @Expect(nextOrderCapacity(0, 5), 4)
    @Expect(nextOrderCapacity(4, 5), 5)
    @Expect(nextOrderCapacity(5, 5), 5)
    @Expect(nextOrderCapacity(Int64.Max - 1, Int64.Max), Int64.Max)
    let mid = Int64.Max / 2 + 1
    @Expect(nextOrderCapacity(mid, Int64.Max), mid + (mid >> 1))
    let high = (Int64.Max / 3) * 2 + 2
    @Expect(nextOrderCapacity(high, Int64.Max), Int64.Max)
}

@Test
func insertionOrderIdentityAndPositionalBounds(): Unit {
    let map = LinkedHashMap<KeyBox, Int64>(4)
    @Expect(map.put(KeyBox(2, "b1"), 1).isNone())
    @Expect(map.put(KeyBox(1, "a1"), 2).isNone())
    @Expect(map.put(KeyBox(3, "c1"), 3).isNone())
    @Expect(map.put(KeyBox(2, "b2"), 30), Some(1))

    @Expect(map.size, 3)
    @Expect(map.keyAt(0).tag, "b1")
    @Expect(map.valueAt(0), 30)
    @Expect(map.get(KeyBox(2, "probe")), Some(30))
    @Expect(map.keyAt(1).tag, "a1")
    @Expect(map.keyAt(2).tag, "c1")

    @Expect(map.remove(KeyBox(1, "probe")), Some(2))
    @Expect(map.size, 2)
    @Expect(map.keyAt(0).tag, "b1")
    @Expect(map.valueAt(0), 30)
    @Expect(map.keyAt(1).tag, "c1")
    @Expect(map.valueAt(1), 3)

    @Expect(map.put(KeyBox(1, "a2"), 4).isNone())
    @Expect(map.size, 3)
    @Expect(map.keyAt(0).tag, "b1")
    @Expect(map.keyAt(1).tag, "c1")
    @Expect(map.keyAt(2).tag, "a2")
    @Expect(map.valueAt(2), 4)

    let pairs = drainValues(map)
    @Expect(pairs.size, 3)
    @Expect(pairs[0][0].tag, "b1")
    @Expect(pairs[1][0].tag, "c1")
    @Expect(pairs[2][0].tag, "a2")

    expectIndexOutOfBounds({ => let _ = map.keyAt(-1) })
    expectIndexOutOfBounds({ => let _ = map.keyAt(3) })
    expectIndexOutOfBounds({ => let _ = map.keyAt(Int64.Min) })
    expectIndexOutOfBounds({ => let _ = map.keyAt(Int64.Max) })
    expectIndexOutOfBounds({ => let _ = map.valueAt(-1) })
    expectIndexOutOfBounds({ => let _ = map.valueAt(3) })
    expectIndexOutOfBounds({ => let _ = map.valueAt(Int64.Min) })
    expectIndexOutOfBounds({ => let _ = map.valueAt(Int64.Max) })
}

@Test
func optionValuesRemainDistinctFromAbsentKeys(): Unit {
    let map = LinkedHashMap<String, Option<Int64>>(4)
    @Expect(map.put("k", None).isNone())
    @Expect(map.contains("k"))
    @Expect(map.get("k"), Some(None<Int64>))
    @Expect(map.get("missing").isNone())
    @Expect(map.valueAt(0).isNone())

    let array = map.toArray()
    @Expect(array.size, 1)
    @Expect(array[0][0], "k")
    @Expect(array[0][1].isNone())

    let it = map.iterator()
    let first = it.next()
    @Expect(first.isSome())
    @Expect(first.getOrThrow()[0], "k")
    @Expect(first.getOrThrow()[1].isNone())
    @Expect(it.next().isNone())

    @Expect(map.put("k", Some(7)), Some(None<Int64>))
    @Expect(map.remove("k"), Some(Some(7)))
    @Expect(map.put("n", None).isNone())
    @Expect(map.remove("n"), Some(None<Int64>))
    @Expect(map.remove("missing").isNone())
}

@Test
func hashCollisionsReadsAndEmptyNoCallback(): Unit {
    let empty = LinkedHashMap<SpyKey, Int64>(4)
    let spyState = CallbackState()
    let probe = SpyKey(1, spyState)
    @Expect(!empty.contains(probe))
    @Expect(empty.get(probe).isNone())
    @Expect(empty.remove(probe).isNone())
    @Expect(spyState.hashCalls, 0)
    @Expect(spyState.eqCalls, 0)

    let map = LinkedHashMap<CollideKey, Int64>(4)
    let k1 = CollideKey(1)
    let k2 = CollideKey(2)
    @Expect(map.put(k1, 10).isNone())
    @Expect(map.put(k2, 20).isNone())
    @Expect(map.contains(k1) && map.contains(k2))
    @Expect(map.get(k1), Some(10))
    @Expect(map.get(k2), Some(20))
    @Expect(map.put(k1, 11), Some(10))

    let it = map.iterator()
    @Expect(map.get(k2), Some(20))
    @Expect(map.contains(k1))
    @Expect(map.keyAt(0).id, 1)
    @Expect(map.valueAt(1), 20)
    @Expect(map.keys().size, 2)
    @Expect(map.toArray().size, 2)
    @Expect(it.next().getOrThrow()[1], 11)
    @Expect(it.next().getOrThrow()[1], 20)
    @Expect(it.next().isNone())

    @Expect(map.remove(k1), Some(11))
    @Expect(map.get(k1).isNone())
    @Expect(map.get(k2), Some(20))
    @Expect(map.remove(k2), Some(20))
    @Expect(map.isEmpty)
}

@Test
func removeDoesNotRehashOrCompareSuffixKeys(): Unit {
    let states = Array<CallbackState>(4, { _ => CallbackState() })
    let keys = Array<SpyKey>(4, { i => SpyKey(i, states[i]) })
    let map = LinkedHashMap<SpyKey, Int64>(4)
    for (i in 0..4) {
        @Expect(map.put(keys[i], i * 10).isNone())
    }
    let beforeHash = [states[1].hashCalls, states[2].hashCalls, states[3].hashCalls]
    let beforeEq = [states[1].eqCalls, states[2].eqCalls, states[3].eqCalls]

    @Expect(map.remove(keys[0]), Some(0))
    for (j in 0..3) {
        @Expect(states[j + 1].hashCalls, beforeHash[j])
        @Expect(states[j + 1].eqCalls, beforeEq[j])
    }
    @Expect(map.keyAt(0).id, 1)
    @Expect(map.keyAt(1).id, 2)
    @Expect(map.keyAt(2).id, 3)

    let it = map.iterator()
    @Expect(map.remove(SpyKey(99, CallbackState())).isNone())
    @Expect(it.next().getOrThrow()[0].id, 1)

    @Expect(map.remove(keys[2]), Some(20))
    @Expect(map.remove(keys[3]), Some(30))
    @Expect(map.remove(keys[1]), Some(10))
    @Expect(map.isEmpty)
}

@Test
func clearRetainsOrderCapacityAndEmptyClearPreservesTokens(): Unit {
    let map = LinkedHashMap<String, Int64>(8)
    for (i in 0..5) {
        map.put("k${i}", i)
    }
    let capBefore = map.orderCapacityForTest
    @Expect(capBefore, 6)
    let itBefore = map.iterator()
    map.clear()
    @Expect(map.size, 0)
    @Expect(map.isEmpty)
    @Expect(map.orderCapacityForTest, capBefore)
    expectIndexOutOfBounds({ => let _ = map.keyAt(0) })
    expectConcurrentModification({ => let _ = itBefore.next() })

    let it1 = map.iterator()
    let it2 = map.iterator()
    map.clear()
    @Expect(it1.next().isNone())
    map.put("x", 1)
    expectConcurrentModification({ => let _ = it2.next() })
    @Expect(it1.next().isNone())
    @Expect(map.keyAt(0), "x")
}

@Test
func sharedModTokenAllBoundaryCases(): Unit {
    // Partially consumed iterator invalidates on add, same-value overwrite, real remove, non-empty clear.
    for (mode in 0..4) {
        let map = LinkedHashMap<String, Int64>(4)
        map.put("a", 1)
        map.put("b", 2)
        let it = map.iterator()
        @Expect(it.next().getOrThrow()[0], "a")
        if (mode == 0) {
            map.put("c", 3)
        } else if (mode == 1) {
            map.put("a", 1)
        } else if (mode == 2) {
            map.remove("b")
        } else {
            map.clear()
        }
        expectConcurrentModification({ => let _ = it.next() })
        expectConcurrentModification({ => let _ = it.next() })
    }

    // Empty map unstepped iterator must throw CME after subsequent insert.
    let empty = LinkedHashMap<String, Int64>(4)
    let emptyIt = empty.iterator()
    empty.put("a", 1)
    expectConcurrentModification({ => let _ = emptyIt.next() })
    expectConcurrentModification({ => let _ = emptyIt.next() })

    // Last element consumed, None not yet observed -> mutation invalidates third next().
    let tailMap = LinkedHashMap<String, Int64>(4)
    tailMap.put("a", 1)
    tailMap.put("b", 2)
    let tailIt = tailMap.iterator()
    @Expect(tailIt.next().getOrThrow()[0], "a")
    @Expect(tailIt.next().getOrThrow()[0], "b")
    tailMap.remove("a")
    expectConcurrentModification({ => let _ = tailIt.next() })
    expectConcurrentModification({ => let _ = tailIt.next() })

    // Shared token: exhausting it1 does not disturb it2 before mutation; after mutation it1 stays None, it2 throws.
    let shared = LinkedHashMap<String, Int64>(4)
    shared.put("a", 1)
    let it1 = shared.iterator()
    let it2 = shared.iterator()
    @Expect(it1.next().getOrThrow()[0], "a")
    @Expect(it1.next().isNone())
    @Expect(it2.next().getOrThrow()[0], "a")
    shared.put("b", 2)
    @Expect(it1.next().isNone())
    expectConcurrentModification({ => let _ = it2.next() })
    let it3 = shared.iterator()
    @Expect(it3.next().getOrThrow()[0], "a")
    @Expect(it3.next().getOrThrow()[0], "b")
    @Expect(it3.next().isNone())
}

@Test
func snapshotsAreIndependentAndMatchLinearModel(): Unit {
    let map = LinkedHashMap<String, Int64>(4)
    map.put("a", 1)
    map.put("b", 2)
    let snapKeys = map.keys()
    let snapPairs = map.toArray()
    snapKeys[0] = "mutated"
    snapPairs[1] = ("mutated", 99)
    @Expect(map.keyAt(0), "a")
    @Expect(map.keyAt(1), "b")
    @Expect(map.valueAt(1), 2)

    var seed: UInt64 = 0x9e3779b97f4a7c15
    for (limit in [0, 1, 3, 7, 32]) {
        let candidate = LinkedHashMap<Int64, Option<Int64>>(limit)
        let modelKeys = ArrayList<Int64>()
        let modelVals = ArrayList<Option<Int64>>()
        let domain = if (limit < 8) { 12 } else { limit + 8 }
        for (step in 0..1000) {
            seed = nextXorShift(seed)
            let op = Int64((seed >> 32) % 6)
            let k = Int64((seed >> 40) % UInt64(domain))
            let v: Option<Int64> = if (((seed >> 48) & 1) == 0) { None } else { Some(step) }
            if (op == 0 || op == 1) {
                let idx = findLinear(modelKeys, k)
                if (idx >= 0) {
                    let prev = modelVals[idx]
                    modelVals[idx] = v
                    @Expect(candidate.put(k, v), Some(prev))
                } else if (modelKeys.size >= limit) {
                    expectIllegalState({ => let _ = candidate.put(k, v) })
                } else {
                    modelKeys.add(k)
                    modelVals.add(v)
                    @Expect(candidate.put(k, v).isNone())
                }
            } else if (op == 2) {
                let idx = findLinear(modelKeys, k)
                if (idx >= 0) {
                    let prev = modelVals[idx]
                    modelKeys.remove(at: idx)
                    modelVals.remove(at: idx)
                    @Expect(candidate.remove(k), Some(prev))
                } else {
                    @Expect(candidate.remove(k).isNone())
                }
            } else if (op == 3) {
                let idx = findLinear(modelKeys, k)
                if (idx >= 0) {
                    @Expect(candidate.contains(k))
                    @Expect(candidate.get(k), Some(modelVals[idx]))
                } else {
                    @Expect(!candidate.contains(k))
                    @Expect(candidate.get(k).isNone())
                }
            } else if (op == 4 && (step % 17 == 0)) {
                modelKeys.clear()
                modelVals.clear()
                candidate.clear()
            } else {
                let snap = candidate.toArray()
                let kSnap = candidate.keys()
                @Expect(candidate.size, modelKeys.size)
                @Expect(snap.size, modelKeys.size)
                @Expect(kSnap.size, modelKeys.size)
                for (i in 0..modelKeys.size) {
                    @Expect(candidate.keyAt(i), modelKeys[i])
                    @Expect(candidate.valueAt(i), modelVals[i])
                    @Expect(kSnap[i], modelKeys[i])
                    @Expect(snap[i][0], modelKeys[i])
                    @Expect(snap[i][1], modelVals[i])
                }
            }
        }
    }
}

private func findLinear(keys: ArrayList<Int64>, target: Int64): Int64 {
    for (i in 0..keys.size) {
        if (keys[i] == target) {
            return i
        }
    }
    -1
}

@Test
func reentryPriorityLookupNestingAndErrorRecovery(): Unit {
    let map = LinkedHashMap<SpyKey, Int64>(2)
    let st1 = CallbackState()
    let k1 = SpyKey(1, st1)
    let st2 = CallbackState()
    let k2 = SpyKey(2, st2)
    map.put(k1, 10)
    let staleIt = map.iterator()
    map.put(k1, 11)

    let validIt = map.iterator()
    let finishedIt = map.iterator()
    @Expect(finishedIt.next().getOrThrow()[1], 11)
    @Expect(finishedIt.next().isNone())

    // Mutating callback window: reject every read/write/iterator except stable constant properties and finishedIt.
    let verifiedMutationWindow = BoolBox()
    st2.onHash = Some({ =>
        if (!verifiedMutationWindow.flag) {
            verifiedMutationWindow.flag = true
            @Expect(map.size, 1)
            @Expect(map.maxSize, 2)
            @Expect(!map.isEmpty)
            @Expect(finishedIt.next().isNone())
            expectConcurrentModification({ => let _ = staleIt.next() })
            expectIllegalState({ => let _ = map.get(k1) })
            expectIllegalState({ => let _ = map.contains(k1) })
            expectIllegalState({ => let _ = map.keyAt(0) })
            expectIllegalState({ => let _ = map.keyAt(-1) })
            expectIllegalState({ => let _ = map.valueAt(0) })
            expectIllegalState({ => let _ = map.valueAt(-1) })
            expectIllegalState({ => let _ = map.keys() })
            expectIllegalState({ => let _ = map.toArray() })
            expectIllegalState({ => let _ = map.iterator() })
            expectIllegalState({ => let _ = validIt.next() })
            expectIllegalState({ => let _ = map.put(k1, 99) })
            expectIllegalState({ => let _ = map.remove(k1) })
            expectIllegalState({ => map.clear() })
        }
    })
    @Expect(map.put(k2, 20).isNone())
    @Expect(verifiedMutationWindow.flag)
    st2.onHash = None
    @Expect(map.accessStateForTest, 0)

    // Full map (maxSize=2, size=2) inside remove callback: reject reads, iterators, and mutations.
    let removeValidIt = map.iterator()
    let verifiedFullRemoveReentry = BoolBox()
    st1.onHash = Some({ =>
        if (!verifiedFullRemoveReentry.flag) {
            verifiedFullRemoveReentry.flag = true
            expectIllegalState({ => let _ = map.get(k2) })
            expectIllegalState({ => let _ = map.contains(k2) })
            expectIllegalState({ => let _ = map.keyAt(0) })
            expectIllegalState({ => let _ = removeValidIt.next() })
            expectIllegalState({ => let _ = map.put(SpyKey(3, CallbackState()), 30) })
            expectIllegalState({ => map.clear() })
        }
    })
    @Expect(map.remove(k1), Some(11))
    expectConcurrentModification({ => let _ = removeValidIt.next() })
    @Expect(verifiedFullRemoveReentry.flag)
    st1.onHash = None

    // Lookup callback window: nested reads allowed, mutating calls rejected.
    let probeSt = CallbackState()
    let verifiedLookupWindow = BoolBox()
    probeSt.onHash = Some({ =>
        if (!verifiedLookupWindow.flag) {
            verifiedLookupWindow.flag = true
            @Expect(map.size, 1)
            @Expect(map.contains(k2))
            @Expect(map.get(k2), Some(20))
            @Expect(map.keyAt(0).id, 2)
            @Expect(map.valueAt(0), 20)
            @Expect(map.keys().size, 1)
            @Expect(map.toArray().size, 1)
            let nestedIt = map.iterator()
            @Expect(nestedIt.next().getOrThrow()[1], 20)
            @Expect(nestedIt.next().isNone())
            expectIllegalState({ => let _ = map.put(k1, 1) })
            expectIllegalState({ => let _ = map.remove(k2) })
            expectIllegalState({ => map.clear() })
        }
    })
    @Expect(map.get(SpyKey(2, probeSt)), Some(20))
    @Expect(verifiedLookupWindow.flag)
    probeSt.onHash = None
    @Expect(map.accessStateForTest, 0)

    // Reentry inside first put callback when map.size == 0 must beat count == 0 early returns.
    let emptySelf = LinkedHashMap<SpyKey, Int64>(2)
    let verifiedEmptyClearReentry = BoolBox()
    let emptyClearSt = CallbackState()
    emptyClearSt.onHash = Some({ =>
        if (!verifiedEmptyClearReentry.flag) {
            verifiedEmptyClearReentry.flag = true
            expectIllegalState({ => let _ = emptySelf.contains(k1) })
            expectIllegalState({ => let _ = emptySelf.get(k1) })
            expectIllegalState({ => let _ = emptySelf.remove(k1) })
            expectIllegalState({ => emptySelf.clear() })
            expectIllegalState({ => let _ = emptySelf.keyAt(-1) })
            expectIllegalState({ => let _ = emptySelf.valueAt(-1) })
        }
    })
    @Expect(emptySelf.put(SpyKey(2, emptyClearSt), 20).isNone())
    @Expect(verifiedEmptyClearReentry.flag)
    emptyClearSt.onHash = None
    @Expect(emptySelf.accessStateForTest, 0)

    // Exception and Error propagation in put/remove/get/contains must restore accessState.
    let boomEx = ProbeException("boom-ex")
    let boomErr = captureRealOomError()
    for (useError in [false, true]) {
        let failSt = CallbackState()
        failSt.onHash = Some({ =>
            if (useError) { throw boomErr } else { throw boomEx }
        })
        let bad = SpyKey(7, failSt)
        let preIt = emptySelf.iterator()
        var caught = false
        try {
            let _ = emptySelf.put(bad, 7)
        } catch (e: ProbeException) {
            caught = !useError && refEq(e, boomEx)
        } catch (e: OutOfMemoryError) {
            caught = useError && refEq(e, boomErr)
        }
        @Expect(caught)
        @Expect(emptySelf.accessStateForTest, 0)
        @Expect(emptySelf.size, 1)
        @Expect(preIt.next().getOrThrow()[0].id, 2)

        caught = false
        try {
            let _ = emptySelf.remove(bad)
        } catch (e: ProbeException) {
            caught = !useError && refEq(e, boomEx)
        } catch (e: OutOfMemoryError) {
            caught = useError && refEq(e, boomErr)
        }
        @Expect(caught)
        @Expect(emptySelf.accessStateForTest, 0)

        caught = false
        try {
            let _ = emptySelf.get(bad)
        } catch (e: ProbeException) {
            caught = !useError && refEq(e, boomEx)
        } catch (e: OutOfMemoryError) {
            caught = useError && refEq(e, boomErr)
        }
        @Expect(caught)
        @Expect(emptySelf.accessStateForTest, 0)

        caught = false
        try {
            let _ = emptySelf.contains(bad)
        } catch (e: ProbeException) {
            caught = !useError && refEq(e, boomEx)
        } catch (e: OutOfMemoryError) {
            caught = useError && refEq(e, boomErr)
        }
        @Expect(caught)
        @Expect(emptySelf.accessStateForTest, 0)

        @Expect(emptySelf.put(SpyKey(8, CallbackState()), 80).isNone())
        @Expect(emptySelf.remove(SpyKey(8, CallbackState())), Some(80))
    }

    // A key failure on the growth boundary must not publish a larger order array.
    let growthMap = LinkedHashMap<SpyKey, Int64>(8)
    for (i in 0..4) {
        growthMap.put(SpyKey(i, CallbackState()), i)
    }
    @Expect(growthMap.orderCapacityForTest, 4)
    let boundarySt = CallbackState()
    let hashCounter = IntBox()
    boundarySt.onHash = Some({ =>
        hashCounter.count++
        if (hashCounter.count >= 2) {
            throw boomErr
        }
    })
    var threwAtAdd = false
    try {
        let _ = growthMap.put(SpyKey(99, boundarySt), 99)
    } catch (e: OutOfMemoryError) {
        threwAtAdd = refEq(e, boomErr)
    }
    @Expect(threwAtAdd)
    @Expect(growthMap.size, 4)
    @Expect(growthMap.orderCapacityForTest, 4)
    @Expect(growthMap.accessStateForTest, 0)
    @Expect(growthMap.put(SpyKey(4, CallbackState()), 4).isNone())
    @Expect(growthMap.size, 5)
    @Expect(growthMap.orderCapacityForTest, 6)
}

private interface WeakStep {
    func exec(): Unit
}

private class PutTrackedStep <: WeakStep {
    let map: LinkedHashMap<TrackedObj, TrackedObj>
    let keyId: Int64
    let valId: Int64
    var kRef: ?WeakRef<TrackedObj> = None
    var vRef: ?WeakRef<TrackedObj> = None

    init(map: LinkedHashMap<TrackedObj, TrackedObj>, keyId: Int64, valId: Int64) {
        this.map = map
        this.keyId = keyId
        this.valId = valId
    }

    public func exec(): Unit {
        let k = TrackedObj(keyId)
        let v = TrackedObj(valId)
        let _ = map.put(k, v)
        kRef = Some(WeakRef<TrackedObj>(k, CleanupPolicy.EAGER))
        vRef = Some(WeakRef<TrackedObj>(v, CleanupPolicy.EAGER))
    }
}

private class RemoveTrackedStep <: WeakStep {
    let map: LinkedHashMap<TrackedObj, TrackedObj>
    let keyId: Int64

    init(map: LinkedHashMap<TrackedObj, TrackedObj>, keyId: Int64) {
        this.map = map
        this.keyId = keyId
    }

    public func exec(): Unit {
        let _ = map.remove(TrackedObj(keyId))
    }
}

private func putTracked(
    map: LinkedHashMap<TrackedObj, TrackedObj>,
    keyId: Int64,
    valId: Int64
): (WeakRef<TrackedObj>, WeakRef<TrackedObj>) {
    let step = PutTrackedStep(map, keyId, valId)
    let ops: Array<WeakStep> = [step]
    for (op in ops) {
        op.exec()
    }
    (step.kRef.getOrThrow(), step.vRef.getOrThrow())
}

private func removeTracked(map: LinkedHashMap<TrackedObj, TrackedObj>, keyId: Int64): Unit {
    let ops: Array<WeakStep> = [RemoveTrackedStep(map, keyId)]
    for (op in ops) {
        op.exec()
    }
}

private func snapshotWithControl(
    map: LinkedHashMap<TrackedObj, TrackedObj>,
    keyId: Int64,
    valId: Int64
): (WeakRef<TrackedObj>, WeakRef<TrackedObj>, Array<(TrackedObj, TrackedObj)>) {
    let (kRef, vRef) = putTracked(map, keyId, valId)
    let snap = map.toArray()
    removeTracked(map, keyId)
    (kRef, vRef, snap)
}

private func makeDoneIterator(map: LinkedHashMap<TrackedObj, TrackedObj>): Iterator<(TrackedObj, TrackedObj)> {
    let it = map.iterator()
    while (it.next().isSome()) {}
    it
}

private func makeStaleIterator(map: LinkedHashMap<TrackedObj, TrackedObj>): Iterator<(TrackedObj, TrackedObj)> {
    let it = map.iterator()
    let _ = it.next()
    it
}

@Test
func weakRefReleasesRemovedAndReplacedEntries(): Unit {
    let map = LinkedHashMap<TrackedObj, TrackedObj>(8)
    let (rk, rv) = putTracked(map, 1, 101)
    let (keptK, oldV) = putTracked(map, 2, 102)
    let (liveK, liveV) = putTracked(map, 3, 103)
    let doneIt = makeDoneIterator(map)
    let staleIt = makeStaleIterator(map)

    removeTracked(map, 1)
    let (dupK, keptV) = putTracked(map, 2, 202)
    forceCollectionGc((map, doneIt, staleIt))

    @Expect(rk.value.isNone())
    @Expect(rv.value.isNone())
    @Expect(dupK.value.isNone())
    @Expect(oldV.value.isNone())
    @Expect(keptK.value.isSome())
    @Expect(keptV.value.isSome())
    @Expect(liveK.value.isSome())
    @Expect(liveV.value.isSome())
    @Expect(map.keyAt(0).id, 2)
    @Expect(map.valueAt(0).id, 202)
    @Expect(doneIt.next().isNone())
    expectConcurrentModification({ => let _ = staleIt.next() })

    let (snapK, snapV, snap) = snapshotWithControl(map, 40, 400)
    forceCollectionGc(snap)
    @Expect(snapK.value.isSome())
    @Expect(snapV.value.isSome())
    @Expect(snap[snap.size - 1][0].id, 40)
    @Expect(snap[snap.size - 1][1].id, 400)
}

@Test
func weakRefReleasesClearedAndGrownEntriesAndIterators(): Unit {
    let clearMap = LinkedHashMap<TrackedObj, TrackedObj>(8)
    let (ck, cv) = putTracked(clearMap, 10, 110)
    let doneIt = makeDoneIterator(clearMap)
    let staleIt = makeStaleIterator(clearMap)
    clearMap.clear()
    forceCollectionGc((clearMap, doneIt, staleIt))

    @Expect(ck.value.isNone())
    @Expect(cv.value.isNone())
    @Expect(doneIt.next().isNone())
    expectConcurrentModification({ => let _ = staleIt.next() })

    let growthMap = LinkedHashMap<TrackedObj, TrackedObj>(16)
    let (gk, gv) = putTracked(growthMap, 1, 11)
    for (i in 2..5) {
        let _ = putTracked(growthMap, i, 10 + i)
    }
    removeTracked(growthMap, 1)
    for (i in 5..8) {
        let _ = putTracked(growthMap, i, 10 + i)
    }
    forceCollectionGc(growthMap)
    @Expect(gk.value.isNone())
    @Expect(gv.value.isNone())
    @Expect(growthMap.size, 6)
}

private func setupAbandonedMap(): (
    Iterator<(TrackedObj, TrackedObj)>,
    Iterator<(TrackedObj, TrackedObj)>,
    WeakRef<TrackedObj>,
    WeakRef<TrackedObj>
) {
    let map = LinkedHashMap<TrackedObj, TrackedObj>(8)
    let (kRef, vRef) = putTracked(map, 500, 501)
    let staleIt = map.iterator()
    let _ = putTracked(map, 502, 503)
    let finishedIt = makeDoneIterator(map)
    (staleIt, finishedIt, kRef, vRef)
}

@Test
func weakRefReleasesAbandonedMapBehindLiveIterators(): Unit {
    let (staleIt, finishedIt, mapKeyRef, mapValRef) = setupAbandonedMap()
    forceCollectionGc((staleIt, finishedIt))
    @Expect(mapKeyRef.value.isNone())
    @Expect(mapValRef.value.isNone())
    @Expect(finishedIt.next().isNone())
    expectConcurrentModification({ => let _ = staleIt.next() })
}

@Test
func flakyKeyDuplicateAddIfAbsentPreservesIndexAndOrder(): Unit {
    let map = LinkedHashMap<FlakyKey, Int64>(4)
    let k1 = FlakyKey(1, FlakyProbe(false))
    let k2 = FlakyKey(2, FlakyProbe(false))
    @Expect(map.put(k1, 10).isNone())
    @Expect(map.put(k2, 20).isNone())

    let beforeIt = map.iterator()
    let flaky = FlakyKey(1, FlakyProbe(true))
    expectIllegalState({ => let _ = map.put(flaky, 999) })
    @Expect(map.accessStateForTest, 0)
    @Expect(map.size, 2)
    @Expect(map.get(k1), Some(10))
    @Expect(map.get(k2), Some(20))
    @Expect(map.valueAt(0), 10)
    @Expect(map.valueAt(1), 20)
    @Expect(beforeIt.next().getOrThrow()[1], 10)
    @Expect(beforeIt.next().getOrThrow()[1], 20)
    @Expect(beforeIt.next().isNone())

    @Expect(map.remove(k1), Some(10))
    @Expect(map.size, 1)
    @Expect(map.keyAt(0).id, 2)
    @Expect(map.valueAt(0), 20)
    @Expect(map.get(k1).isNone())
    @Expect(map.get(k2), Some(20))
}
