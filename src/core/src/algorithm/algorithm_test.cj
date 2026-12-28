package oros.algorithm

import oros.iter.{Cursor, cursor}
import std.unittest.*
import std.unittest.testmacro.*

private class AlgKey <: Hashable & Equatable<AlgKey> {
    let id: Int64
    let tag: String

    init(id: Int64, tag: String) {
        this.id = id
        this.tag = tag
    }

    public func hashCode(): Int64 { id.hashCode() }

    public operator func ==(other: AlgKey): Bool { id == other.id }
}

private class AlgProbeException <: Exception {
    init(message: String) { super(message) }
}

private class AlgCounter {
    var value: Int64 = 0
}

private class AlgSpyKey <: Hashable & Equatable<AlgSpyKey> {
    let id: Int64
    let tag: String
    let hashes: AlgCounter
    let failAt: Int64

    init(id: Int64, tag: String, hashes: AlgCounter, failAt!: Int64 = -1) {
        this.id = id
        this.tag = tag
        this.hashes = hashes
        this.failAt = failAt
    }

    public func hashCode(): Int64 {
        hashes.value++
        if (failAt == hashes.value) { throw AlgProbeException("hash boom") }
        id.hashCode()
    }

    public operator func ==(other: AlgSpyKey): Bool { id == other.id }
}

private class AlgOneShotCursor <: Cursor<Int64> {
    var calls: Int64 = 0
    private let failAt: Int64

    init(failAt!: Int64 = -1) {
        this.failAt = failAt
    }

    public func next(): Option<Int64> {
        calls++
        if (failAt == calls) { throw AlgProbeException("cursor boom") }
        if (calls == 1) { return Some(7) }
        None
    }
}

@Test
func algorithmDistinctArrayAndCursor(): Unit {
    @Expect(distinct(Array<Int64>()).size, 0)
    @Expect(distinct(cursor(Array<Int64>())).size, 0)

    let items: Array<Int64> = [3, 1, 3, 2, 1, 4, 2]
    @Expect(distinct(items), [3, 1, 2, 4])
    @Expect(items, [3, 1, 3, 2, 1, 4, 2])
    @Expect(distinct(cursor(items)), [3, 1, 2, 4])

    // First-seen key identity is preserved.
    let k1 = AlgKey(1, "first")
    let k2 = AlgKey(1, "second")
    let out = distinct([k1, k2])
    @Expect(out.size, 1)
    @Expect(out[0].tag, "first")
    let outCur = distinct(cursor([k1, k2]))
    @Expect(outCur.size, 1)
    @Expect(outCur[0].tag, "first")

    // distinct(source) stops pulling after the first None and propagates cursor exceptions.
    let oneShot = AlgOneShotCursor()
    @Expect(distinct(oneShot), [7])
    @Expect(oneShot.calls, 2)
    try {
        let _ = distinct(AlgOneShotCursor(failAt: 1))
        @Fail("Expected AlgProbeException from cursor")
    } catch (_: AlgProbeException) {}
}

@Test
func algorithmGroupByAndCountBy(): Unit {
    let keyCalls = AlgCounter()
    @Expect(groupBy(Array<Int64>(), { x =>
        keyCalls.value++
        x
    }).size, 0)
    @Expect(countBy(Array<Int64>(), { x =>
        keyCalls.value++
        x
    }).size, 0)
    @Expect(keyCalls.value, 0)

    let inputs: Array<AlgKey> = [
        AlgKey(2, "b1"),
        AlgKey(1, "a1"),
        AlgKey(2, "b2"),
        AlgKey(3, "c1"),
        AlgKey(1, "a2")
    ]
    let grouped = groupBy(inputs, { x =>
        keyCalls.value++
        AlgKey(x.id, x.tag)
    })
    @Expect(keyCalls.value, 5)
    @Expect(grouped.size, 3)
    @Expect(grouped[0][0].tag, "b1")
    @Expect(grouped[0][1].size, 2)
    @Expect(grouped[0][1][0].tag, "b1")
    @Expect(grouped[0][1][1].tag, "b2")
    @Expect(grouped[1][0].tag, "a1")
    @Expect(grouped[2][0].tag, "c1")

    keyCalls.value = 0
    let counted = countBy(inputs, { x =>
        keyCalls.value++
        AlgKey(x.id, x.tag)
    })
    @Expect(keyCalls.value, 5)
    @Expect(counted.size, 3)
    @Expect(counted[0][0].tag, "b1")
    @Expect(counted[0][1], 2)
    @Expect(counted[1][0].tag, "a1")
    @Expect(counted[1][1], 2)
    @Expect(counted[2][0].tag, "c1")
    @Expect(counted[2][1], 1)

    try {
        let _ = groupBy([1, 2, 3], { x =>
            if (x == 2) { throw AlgProbeException("key boom") }
            x
        })
        @Fail("Expected AlgProbeException")
    } catch (_: AlgProbeException) {}
    try {
        let _ = countBy([1, 2, 3], { x =>
            if (x == 2) { throw AlgProbeException("count key boom") }
            x
        })
        @Fail("Expected AlgProbeException")
    } catch (_: AlgProbeException) {}
}

@Test
func algorithmSetOperationsOrderAndEmpty(): Unit {
    let empty = Array<Int64>()
    let left: Array<Int64> = [3, 1, 3, 2, 4, 2]
    let right: Array<Int64> = [2, 5, 2, 4, 6]

    @Expect(union(empty, empty).size, 0)
    @Expect(union(empty, right), [2, 5, 4, 6])
    @Expect(union(left, empty), [3, 1, 2, 4])
    @Expect(union(left, right), [3, 1, 2, 4, 5, 6])

    @Expect(intersect(empty, right).size, 0)
    @Expect(intersect(left, empty).size, 0)
    @Expect(intersect(left, right), [2, 4])

    @Expect(difference(empty, right).size, 0)
    @Expect(difference(left, empty), [3, 1, 2, 4])
    @Expect(difference(left, right), [3, 1])

    // Input arrays remain unchanged.
    @Expect(left, [3, 1, 3, 2, 4, 2])
    @Expect(right, [2, 5, 2, 4, 6])

    // First-seen key identity preserved across set operations and intersect uses single-lookup remove.
    let hashes = AlgCounter()
    let l1 = AlgSpyKey(1, "l1", hashes)
    let l2 = AlgSpyKey(2, "l2", hashes)
    let r2 = AlgSpyKey(2, "r2", hashes)
    let r3 = AlgSpyKey(3, "r3", hashes)
    let u = union([l1, l2], [r2, r3])
    @Expect(u.size, 3)
    @Expect(u[1].tag, "l2")
    let d = difference([l1, l2], [r2, r3])
    @Expect(d.size, 1)
    @Expect(d[0].tag, "l1")
    hashes.value = 0
    let inter = intersect([l1, l2, l2], [r2, r3])
    @Expect(inter.size, 1)
    @Expect(inter[0].tag, "l2")
    // 2 inserts from right + 3 single-lookup removes from left = 5 hash evaluations.
    @Expect(hashes.value, 5)
    try {
        let _ = union([AlgSpyKey(1, "boom", hashes, failAt: hashes.value + 1)], [r2])
        @Fail("Expected AlgProbeException from hashCode")
    } catch (_: AlgProbeException) {}
}

@Test
func algorithmConcreteDispatchAndFallback(): Unit {
    // Int64 groupBy/countBy fast paths invoke key once per element and preserve order.
    let calls = AlgCounter()
    let intItems: Array<Int64> = [20, 11, 22, 13, 24]
    let intGrouped = groupBy(intItems, { x =>
        calls.value++
        x / 10
    })
    @Expect(calls.value, 5)
    @Expect(intGrouped.size, 2)
    @Expect(intGrouped[0][0], 2)
    @Expect(intGrouped[0][1], [20, 22, 24])
    @Expect(intGrouped[1][0], 1)
    @Expect(intGrouped[1][1], [11, 13])

    calls.value = 0
    let intCounted = countBy(intItems, { x =>
        calls.value++
        x / 10
    })
    @Expect(calls.value, 5)
    @Expect(intCounted.size, 2)
    @Expect(intCounted[0][0], 2)
    @Expect(intCounted[0][1], 3)
    @Expect(intCounted[1][0], 1)
    @Expect(intCounted[1][1], 2)

    // String fast paths across all 6 array functions, empties, non-mutation, and exceptions.
    let sEmpty = Array<String>()
    let sLeft: Array<String> = ["b2", "a1", "b2", "c3", "a1", "b1"]
    let sRight: Array<String> = ["a1", "d4", "a1", "c3", "e5"]
    calls.value = 0
    @Expect(groupBy(sEmpty, { s =>
        calls.value++
        s
    }).size, 0)
    @Expect(countBy(sEmpty, { s =>
        calls.value++
        s
    }).size, 0)
    @Expect(calls.value, 0)
    @Expect(distinct(sEmpty).size, 0)
    @Expect(distinct(sLeft), ["b2", "a1", "c3", "b1"])
    @Expect(union(sEmpty, sRight), ["a1", "d4", "c3", "e5"])
    @Expect(union(sLeft, sEmpty), ["b2", "a1", "c3", "b1"])
    @Expect(union(sLeft, sRight), ["b2", "a1", "c3", "b1", "d4", "e5"])
    @Expect(intersect(sEmpty, sRight).size, 0)
    @Expect(intersect(sLeft, sEmpty).size, 0)
    @Expect(intersect(sLeft, sRight), ["a1", "c3"])
    @Expect(difference(sEmpty, sRight).size, 0)
    @Expect(difference(sLeft, sEmpty), ["b2", "a1", "c3", "b1"])
    @Expect(difference(sLeft, sRight), ["b2", "b1"])
    @Expect(sLeft, ["b2", "a1", "b2", "c3", "a1", "b1"])
    @Expect(sRight, ["a1", "d4", "a1", "c3", "e5"])

    calls.value = 0
    let sGrouped = groupBy(sLeft, { s =>
        calls.value++
        s[0..1]
    })
    @Expect(calls.value, 6)
    @Expect(sGrouped.size, 3)
    @Expect(sGrouped[0][0], "b")
    @Expect(sGrouped[0][1], ["b2", "b2", "b1"])
    @Expect(sGrouped[1][0], "a")
    @Expect(sGrouped[1][1], ["a1", "a1"])
    @Expect(sGrouped[2][0], "c")
    @Expect(sGrouped[2][1], ["c3"])

    calls.value = 0
    let sCounted = countBy(sLeft, { s =>
        calls.value++
        s[0..1]
    })
    @Expect(calls.value, 6)
    @Expect(sCounted.size, 3)
    @Expect(sCounted[0][0], "b")
    @Expect(sCounted[0][1], 3)
    @Expect(sCounted[1][0], "a")
    @Expect(sCounted[1][1], 2)
    @Expect(sCounted[2][0], "c")
    @Expect(sCounted[2][1], 1)

    try {
        let _ = groupBy(sLeft, { s =>
            if (s == "c3") { throw AlgProbeException("str group boom") }
            s
        })
        @Fail("Expected AlgProbeException from String groupBy")
    } catch (_: AlgProbeException) {}
    try {
        let _ = countBy(sLeft, { s =>
            if (s == "c3") { throw AlgProbeException("str count boom") }
            s
        })
        @Fail("Expected AlgProbeException from String countBy")
    } catch (_: AlgProbeException) {}

    // Mixed (T, K) combinations fall back cleanly to the generic path without double calls.
    calls.value = 0
    let intToStr = groupBy(intItems, { x =>
        calls.value++
        "${x / 10}"
    })
    @Expect(calls.value, 5)
    @Expect(intToStr.size, 2)
    @Expect(intToStr[0][0], "2")
    @Expect(intToStr[0][1], [20, 22, 24])

    calls.value = 0
    let strToInt = countBy(sLeft, { s =>
        calls.value++
        s.size
    })
    @Expect(calls.value, 6)
    @Expect(strToInt.size, 1)
    @Expect(strToInt[0][0], 2)
    @Expect(strToInt[0][1], 6)
}

@Test
func algorithmDenseMembershipAndSparseFallback(): Unit {
    let dense = Array<Int64>(128, { i => if (i % 2 == 0) { 127 } else { 0 } })
    @Expect(distinct(dense), [127, 0])
    @Expect(union(dense, [0, 8, 8]), [127, 0, 8])
    @Expect(intersect(dense, [0, 0, 127]), [127, 0])
    @Expect(difference(dense, [127]), [0])
    dense[127] = Int64.Min
    @Expect(distinct(dense), [127, 0, Int64.Min])
    @Expect(difference(dense, [0, Int64.Max]), [127, Int64.Min])

    let edge = Array<Int64>(65536, repeat: 65535)
    @Expect(distinct(edge), [65535])
    @Expect(union(edge, [65536, 65535]), [65535, 65536])
    @Expect(difference(edge, [Int64.Min]), [65535])
    @Expect(intersect(edge, [Int64.Max, 65535]), [65535])
}

@Test
func algorithmStringSetGrowthPreservesFirstSeenOrder(): Unit {
    let keys = Array<String>(600, { i => "k${i}" })
    let extra = ["k599", "k4", "k599", "new"]
    @Expect(distinct(keys), keys)
    @Expect(intersect(keys, extra), ["k4", "k599"])
    @Expect(difference(extra, keys), ["new"])
    let merged = union(keys, extra)
    @Assert(merged.size, 601)
    @Expect(merged[0..600], keys)
    @Expect(merged[600], "new")
}

@Test
func algorithmFlatTableEdgesAndResize(): Unit {
    // Int64 sentinel values (0, Int64.Min, Int64.Max) across all 6 entry points.
    let iLeft: Array<Int64> = [0, Int64.Min, 0, Int64.Max, 7, Int64.Min, Int64.Max]
    let iRight: Array<Int64> = [Int64.Max, 0, Int64.Max, 9, 0]
    @Expect(distinct(iLeft), [0, Int64.Min, Int64.Max, 7])
    @Expect(union(iLeft, iRight), [0, Int64.Min, Int64.Max, 7, 9])
    @Expect(intersect(iLeft, iRight), [0, Int64.Max])
    @Expect(difference(iLeft, iRight), [Int64.Min, 7])
    @Expect(difference([0, 1, 0], [2, 3]), [0, 1])

    let iGrouped = groupBy(iLeft, { x => x })
    @Expect(iGrouped.size, 4)
    @Expect(iGrouped[0][0], 0)
    @Expect(iGrouped[0][1], [0, 0])
    @Expect(iGrouped[1][0], Int64.Min)
    @Expect(iGrouped[1][1], [Int64.Min, Int64.Min])
    @Expect(iGrouped[2][0], Int64.Max)
    @Expect(iGrouped[2][1], [Int64.Max, Int64.Max])
    let iCounted = countBy(iLeft, { x => x })
    @Expect(iCounted.size, 4)
    @Expect(iCounted[0][0], 0)
    @Expect(iCounted[0][1], 2)
    @Expect(iCounted[3][0], 7)
    @Expect(iCounted[3][1], 1)

    // Force Int64 resizes across initial capacities (128/256/512).
    let bigN: Int64 = 320
    let bigLeft = Array<Int64>(bigN, { i => i })
    let bigRight = Array<Int64>(bigN, { i => i + 160 })
    let bigDist = distinct(bigLeft)
    @Expect(bigDist.size, bigN)
    @Expect(bigDist[0], 0)
    @Expect(bigDist[bigN - 1], bigN - 1)
    let bigUnion = union(bigLeft, bigRight)
    @Expect(bigUnion.size, 480)
    @Expect(bigUnion[0], 0)
    @Expect(bigUnion[479], 479)
    let bigInter = intersect(bigLeft, bigRight)
    @Expect(bigInter.size, 160)
    @Expect(bigInter[0], 160)
    @Expect(bigInter[159], 319)
    let bigDiff = difference(bigLeft, bigRight)
    @Expect(bigDiff.size, 160)
    @Expect(bigDiff[0], 0)
    @Expect(bigDiff[159], 159)
    let bigGrp = groupBy(bigLeft, { x => x })
    @Expect(bigGrp.size, bigN)
    @Expect(bigGrp[0][0], 0)
    @Expect(bigGrp[bigN - 1][0], bigN - 1)
    let bigCnt = countBy(bigLeft, { x => x })
    @Expect(bigCnt.size, bigN)
    @Expect(bigCnt[bigN - 1][0], bigN - 1)
    @Expect(bigCnt[bigN - 1][1], 1)

    // String empty keys, duplicates in right (guards source index), and resize crossing 128 keys.
    let sLeft: Array<String> = ["", "a", "", "b", "c", "b"]
    let sRight: Array<String> = ["x", "x", "x", "", "b", "b"]
    @Expect(distinct(sLeft), ["", "a", "b", "c"])
    @Expect(union(sLeft, sRight), ["", "a", "b", "c", "x"])
    @Expect(intersect(sLeft, sRight), ["", "b"])
    @Expect(difference(sLeft, sRight), ["a", "c"])
    let sGrp = groupBy(sLeft, { s => s })
    @Expect(sGrp.size, 4)
    @Expect(sGrp[0][0], "")
    @Expect(sGrp[0][1], ["", ""])
    let sCnt = countBy(sLeft, { s => s })
    @Expect(sCnt.size, 4)
    @Expect(sCnt[0][0], "")
    @Expect(sCnt[0][1], 2)

    let sBigN: Int64 = 220
    let sBigLeft = Array<String>(sBigN, { i => "k${i}" })
    let sBigRight = Array<String>(sBigN, { i => if ((i & 1) == 0) { "dup" } else { "k${i + 100}" } })
    @Expect(distinct(sBigLeft).size, sBigN)
    @Expect(union(sBigLeft, sBigRight).size, 271)
    @Expect(intersect(sBigLeft, sBigRight).size, 60)
    @Expect(difference(sBigLeft, sBigRight).size, 160)
    @Expect(groupBy(sBigLeft, { s => s }).size, sBigN)
    @Expect(countBy(sBigLeft, { s => s }).size, sBigN)
}
