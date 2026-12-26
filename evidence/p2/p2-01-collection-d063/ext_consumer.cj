import std.collection.ConcurrentModificationException
import oros.collection.{
    BitSet, BoundedDeque,
    Int64Vector, Int64LinkedHashMap, Int64LinkedHashSet,
    Int64PriorityQueue, Int64MultiMap, Int64MultiSet, Int64BiMap
}
import oros.algorithm.{distinct, groupBy, countBy, union, intersect, difference}

main() {
    let bs = BitSet(256)
    let _ = bs.set(3)
    let _ = bs.set(130)
    let bsIt = bs.iterator()
    let _ = bs.clear(3)
    var bsCme = false
    try { let _ = bsIt.next() } catch (_: ConcurrentModificationException) { bsCme = true }
    if (!bsCme || bs.nextSetBit(0) != Some(130)) { throw Exception("BitSet failed") }

    let dq = BoundedDeque<Int64>(16)
    dq.pushBack(10)
    dq.pushFront(20)
    for (i in 0..8) { dq.pushBack(i) }
    if (dq.popFront() != Some(20) || dq.peekBack() != Some(7)) { throw Exception("BoundedDeque failed") }

    let words: Array<String> = ["ab", "ac", "ba", "ab", "bb"]
    let g = groupBy(words, { s: String => s[0..1] })
    let c = countBy(words, { s: String => s[0..1] })
    if (g.size != 2 || g[0][0] != "a" || g[0][1].size != 3 || c[1][0] != "b" || c[1][1] != 2) {
        throw Exception("algorithm String failed")
    }
    if (groupBy(Array<String>(), { _ => throw Exception("must not call") }).size != 0) {
        throw Exception("algorithm empty groupBy failed")
    }
    if (countBy(Array<String>(), { _ => throw Exception("must not call") }).size != 0) {
        throw Exception("algorithm empty countBy failed")
    }
    let nums: Array<Int64> = [3, 1, 3, 2]
    let other: Array<Int64> = [2, 4]
    if (distinct(nums) != [3, 1, 2] || union(nums, other) != [3, 1, 2, 4] ||
        intersect(nums, other) != [2] || difference(nums, other) != [3, 1]) {
        throw Exception("algorithm Int64 failed")
    }

    let v = Int64Vector(16)
    v.reserve(4)
    if (v.capacity != 4) { throw Exception("Int64Vector reserve failed") }
    v.add(1); v.add(2); v.add(3)
    let _ = v.insertAll(1, [9])
    if (v.toArray() != [1, 9, 2, 3]) { throw Exception("Int64Vector failed") }

    let m = Int64LinkedHashMap(16)
    let _ = m.put(2, 20); let _ = m.put(1, 10); let _ = m.put(2, 200)
    if (m.keyAt(0) != 2 || m.valueAt(0) != 200 || m.get(1) != Some(10)) { throw Exception("Int64LHM failed") }

    let s = Int64LinkedHashSet(16)
    let _ = s.add(5); let _ = s.add(3); let _ = s.add(5)
    if (s.elementAt(0) != 5 || s.toArray() != [5, 3]) { throw Exception("Int64LHS failed") }

    let pq = Int64PriorityQueue(16)
    pq.push(9); pq.push(2); pq.push(5)
    if (pq.pop() != Some(2) || pq.peek() != Some(5)) { throw Exception("Int64PQ failed") }

    let mm = Int64MultiMap(32)
    for (i in 0..12) { mm.add(7, i) }
    if (mm.removeFirst(7) != Some(0) || mm.valueCount(7) != 11) { throw Exception("Int64MM failed") }

    let ms = Int64MultiSet(16)
    let _ = ms.add(0, delta: 2)
    if (ms.count(0) != 2 || ms.remove(0, delta: 1) != 1) { throw Exception("Int64MS failed") }

    let bm = Int64BiMap(16)
    let _ = bm.put(1, 100)
    if (bm.getKey(100) != Some(1) || bm.removeValue(100) != Some(1)) { throw Exception("Int64BM failed") }

    println("PASS d063-consumer")
}
