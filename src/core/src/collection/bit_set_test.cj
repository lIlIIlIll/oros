package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}
import std.runtime.gc
import std.unittest.*
import std.unittest.testmacro.*

private func bitScrubStack(depth: Int64): Int64 {
    let a = depth * 3 + 1
    let b = depth * 5 + 2
    let c = depth * 7 + 3
    if (depth <= 0) { return a + b + c }
    bitScrubStack(depth - 1) ^ a ^ b ^ c
}

private func bitAllocNoise(): Int64 {
    var acc: Int64 = 0
    for (i in 0..512) {
        let arr = Array<Byte>(4096, repeat: UInt8(i & 0x7f))
        acc += Int64(arr[0])
    }
    acc
}

private func bitForceGc(): Unit {
    for (_ in 0..3) {
        let _ = bitScrubStack(64)
        gc(heavy: true)
        let _ = blackBox(bitAllocNoise())
    }
    let _ = bitScrubStack(64)
    gc(heavy: true)
}

private func bitXorShift(state: UInt64): UInt64 {
    var x = state
    x ^= (x << 13)
    x ^= (x >> 7)
    x ^= (x << 17)
    x
}

private func bitExpectArg(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IllegalArgumentException")
    } catch (_: IllegalArgumentException) {}
}

private func bitExpectBounds(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected IndexOutOfBoundsException")
    } catch (_: IndexOutOfBoundsException) {}
}

private func bitExpectCme(body: () -> Unit): Unit {
    try {
        body()
        @Fail("Expected ConcurrentModificationException")
    } catch (_: ConcurrentModificationException) {}
}

@Test
func bitSetBoundsWordEdgesAndMaxInt64(): Unit {
    bitExpectArg({ => let _ = BitSet(-1) })
    bitExpectArg({ => let _ = BitSet(Int64.Min) })

    let zero = BitSet(0)
    @Expect(zero.maxBits, 0)
    @Expect(zero.cardinality, 0)
    @Expect(zero.isEmpty)
    @Expect(zero.wordCapacityForTest, 0)
    @Expect(zero.nextSetBit(0).isNone())
    bitExpectBounds({ => let _ = zero.test(0) })
    bitExpectBounds({ => let _ = zero.set(0) })
    bitExpectBounds({ => let _ = zero.clear(0) })
    bitExpectBounds({ => let _ = zero.nextSetBit(-1) })
    bitExpectBounds({ => let _ = zero.nextSetBit(1) })
    let zeroIt = zero.iterator()
    zero.clear()
    @Expect(zeroIt.next().isNone())

    let edge = BitSet(65)
    @Expect(edge.set(0))
    @Expect(!edge.set(0))
    @Expect(edge.set(63))
    @Expect(edge.set(64))
    @Expect(edge.cardinality, 3)
    bitExpectBounds({ => let _ = edge.set(65) })
    bitExpectBounds({ => let _ = edge.test(-1) })
    @Expect(edge.nextSetBit(0), Some(0))
    @Expect(edge.nextSetBit(1), Some(63))
    @Expect(edge.nextSetBit(64), Some(64))
    @Expect(edge.nextSetBit(65).isNone())
    @Expect(edge.toArray(), [0, 63, 64])

    let it = edge.iterator()
    @Expect(!edge.set(63))
    @Expect(!edge.clear(1))
    @Expect(it.next(), Some(0))
    @Expect(edge.clear(63))
    bitExpectCme({ => let _ = it.next() })
    bitExpectCme({ => let _ = it.next() })

    let capBefore = edge.wordCapacityForTest
    edge.clear()
    @Expect(edge.isEmpty)
    @Expect(edge.wordCapacityForTest, capBefore)
    let emptyIt = edge.iterator()
    edge.clear()
    @Expect(emptyIt.next().isNone())

    // Exact multiple of 64.
    let mult64 = BitSet(64)
    @Expect(mult64.set(63))
    @Expect(mult64.cardinality, 1)
    @Expect(mult64.nextSetBit(64).isNone())
    bitExpectBounds({ => let _ = mult64.set(64) })

    // Full 64-bit word exercises popcount and trailingZeros without unsigned overflow.
    let full64 = BitSet(64)
    for (b in 0..64) {
        @Expect(full64.set(b))
    }
    @Expect(full64.cardinality, 64)
    @Expect(full64.nextSetBit(63), Some(63))
    @Expect(full64.toArray().size, 64)
    let other64 = BitSet(64)
    @Expect(other64.set(0))
    @Expect(full64.subtractWith(other64))
    @Expect(full64.cardinality, 63)

    // Int64.Max maxBits and nextSetBit bounds do not overflow.
    let huge = BitSet(Int64.Max)
    @Expect(huge.set(0))
    @Expect(huge.nextSetBit(Int64.Max - 1).isNone())
    @Expect(huge.nextSetBit(Int64.Max).isNone())
    @Expect(huge.toArray(), [0])
}

@Test
func bitSetSetOpsAliasTrimmingAndChangeDetection(): Unit {
    let a = BitSet(200)
    let b = BitSet(200)
    let otherLen = BitSet(128)
    bitExpectArg({ => let _ = a.unionWith(otherLen) })
    bitExpectArg({ => let _ = a.intersectWith(otherLen) })
    bitExpectArg({ => let _ = a.subtractWith(otherLen) })
    bitExpectArg({ => let _ = a.xorWith(otherLen) })

    // Empty other short-circuits without allocating or invalidating.
    @Expect(a.set(0))
    @Expect(a.set(1))
    let itA = a.iterator()
    @Expect(!a.unionWith(b))
    @Expect(!a.xorWith(b))
    @Expect(!a.subtractWith(b))
    @Expect(itA.next(), Some(0))

    // Self-alias semantics on non-empty set (including xorWith(a)).
    @Expect(!a.unionWith(a))
    @Expect(!a.intersectWith(a))
    @Expect(itA.next(), Some(1))
    @Expect(a.xorWith(a))
    @Expect(a.isEmpty)
    bitExpectCme({ => let _ = itA.next() })
    @Expect(a.set(0))
    @Expect(a.set(1))
    let itSub = a.iterator()
    @Expect(a.subtractWith(a))
    @Expect(a.isEmpty)
    bitExpectCme({ => let _ = itSub.next() })
    @Expect(!a.subtractWith(a))
    @Expect(!a.xorWith(a))

    // intersectWith(emptyB) clears non-empty receiver and invalidates; empty receiver is a no-op.
    let nonEmpty = BitSet(200)
    @Expect(nonEmpty.set(3))
    let itNonEmpty = nonEmpty.iterator()
    @Expect(nonEmpty.intersectWith(b))
    @Expect(nonEmpty.isEmpty)
    bitExpectCme({ => let _ = itNonEmpty.next() })
    let itEmpty = nonEmpty.iterator()
    @Expect(!nonEmpty.intersectWith(b))
    @Expect(itEmpty.next().isNone())

    // Trailing-zero words in other must not grow this set.
    let sparse = BitSet(200)
    @Expect(sparse.set(190))
    @Expect(sparse.clear(190))
    @Expect(sparse.set(1))
    let target = BitSet(200)
    @Expect(target.unionWith(sparse))
    @Expect(target.wordCapacityForTest, 1)
    @Expect(target.toArray(), [1])

    // Same-cardinality xor {0,1} ^ {1,2} = {0,2} must report changed and invalidate.
    let x = BitSet(200)
    let y = BitSet(200)
    @Expect(x.set(0))
    @Expect(x.set(1))
    @Expect(y.set(1))
    @Expect(y.set(2))
    let itX = x.iterator()
    @Expect(x.xorWith(y))
    @Expect(x.cardinality, 2)
    @Expect(x.toArray(), [0, 2])
    bitExpectCme({ => let _ = itX.next() })

    // intersectWith must clear high words >= effectiveOtherLen.
    let hi = BitSet(200)
    @Expect(hi.set(2))
    @Expect(hi.set(150))
    @Expect(hi.intersectWith(y))
    @Expect(hi.toArray(), [2])
    @Expect(!hi.test(150))

    // subtractWith removes overlap only.
    let s1 = BitSet(200)
    let s2 = BitSet(200)
    @Expect(s1.set(2))
    @Expect(s1.set(130))
    @Expect(s2.set(130))
    @Expect(s1.subtractWith(s2))
    @Expect(s1.toArray(), [2])
    @Expect(!s1.subtractWith(s2))
}

@Test
func bitSetDifferentialMatchesBoolArrayModel(): Unit {
    let maxBitsList: Array<Int64> = [0, 1, 63, 64, 65, 130]
    var rng: UInt64 = 0xC3B1_0001_5EEDu64
    for (n in maxBitsList) {
        let bs = BitSet(n)
        let other = BitSet(n)
        let model = Array<Bool>(n, repeat: false)
        let otherModel = Array<Bool>(n, repeat: false)
        for (step in 0..900) {
            rng = bitXorShift(rng)
            let op = Int64(rng % 8u64)
            if (n > 0 && op <= 2) {
                let bit = Int64((rng >> 8) % UInt64(n))
                if (op == 0) {
                    let exp = !model[bit]
                    model[bit] = true
                    @Expect(bs.set(bit), exp)
                } else if (op == 1) {
                    let exp = model[bit]
                    model[bit] = false
                    @Expect(bs.clear(bit), exp)
                } else {
                    otherModel[bit] = !otherModel[bit]
                    if (otherModel[bit]) { let _ = other.set(bit) } else { let _ = other.clear(bit) }
                }
            } else if (op == 3) {
                var expChanged = false
                for (i in 0..n) {
                    let next = model[i] || otherModel[i]
                    if (next != model[i]) { expChanged = true; model[i] = next }
                }
                @Expect(bs.unionWith(other), expChanged)
            } else if (op == 4) {
                var expChanged = false
                for (i in 0..n) {
                    let next = model[i] && otherModel[i]
                    if (next != model[i]) { expChanged = true; model[i] = next }
                }
                @Expect(bs.intersectWith(other), expChanged)
            } else if (op == 5) {
                var expChanged = false
                for (i in 0..n) {
                    let next = model[i] && !otherModel[i]
                    if (next != model[i]) { expChanged = true; model[i] = next }
                }
                @Expect(bs.subtractWith(other), expChanged)
            } else if (op == 6) {
                var expChanged = false
                for (i in 0..n) {
                    let next = model[i] != otherModel[i]
                    if (next != model[i]) { expChanged = true; model[i] = next }
                }
                @Expect(bs.xorWith(other), expChanged)
            } else {
                bs.clear()
                for (i in 0..n) { model[i] = false }
            }
            let expected = ArrayList<Int64>()
            for (i in 0..n) { if (model[i]) { expected.add(i) } }
            if (bs.cardinality != expected.size) {
                @Fail("bitSet diff mismatch seed=${0xC3B1_0001_5EEDu64} n=${n} step=${step}")
            }
            @Expect(bs.toArray(), expected.toArray())
            if (step % 30 == 0) {
                for (i in 0..n) {
                    @Expect(bs.test(i), model[i])
                }
                let iterOut = ArrayList<Int64>()
                for (bit in bs) { iterOut.add(bit) }
                @Expect(iterOut.toArray(), expected.toArray())
                @Expect(bs.nextSetBit(0), if (expected.isEmpty()) { None<Int64> } else { Some(expected[0]) })
            }
        }
    }
}

private func bitAbandoned(): (Iterator<Int64>, WeakRef<BitSet>) {
    let bs = BitSet(128)
    let _ = bs.set(5)
    let wr = WeakRef(bs, CleanupPolicy.EAGER)
    let staleIt = bs.iterator()
    let _ = bs.set(7)
    (staleIt, wr)
}

private func bitExhaustedIter(): (Iterator<Int64>, WeakRef<BitSet>) {
    let bs = BitSet(128)
    let _ = bs.set(5)
    let wr = WeakRef(bs, CleanupPolicy.EAGER)
    let it = bs.iterator()
    let _ = it.next()
    let _ = it.next()
    (it, wr)
}

private func bitAssertOwnerReleased(exhausted: Bool, make: () -> (Iterator<Int64>, WeakRef<BitSet>)): Unit {
    var released = false
    for (_ in 0..5) {
        let (it, wr) = spawn { make() }.get()
        bitForceGc()
        let collected = wr.value.isNone()
        if (exhausted) { @Expect(it.next().isNone()) } else { bitExpectCme({ => let _ = it.next() }) }
        if (collected) {
            released = true
            break
        }
    }
    @Expect(released, true)
}

@Test
func bitSetIteratorReleasesOwner(): Unit {
    bitAssertOwnerReleased(false, bitAbandoned)
    bitAssertOwnerReleased(true, bitExhaustedIter)
}
