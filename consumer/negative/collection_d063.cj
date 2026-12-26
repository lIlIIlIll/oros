package collection_d063_negative

import oros.collection.{
    BitSet, BoundedDeque, Int64BiMap, Int64LinkedHashMap, Int64LinkedHashSet,
    Int64MultiMap, Int64MultiSet, Int64PriorityQueue, Int64Vector
}
import std.collection.{List, Map, Set}

func touchD063InternalsAndSurface(): Unit {
    let bs = BitSet(64)
    let _ = bs.limit
    let _ = bs.words
    let _ = bs.setCount
    let _ = bs.hasIter
    let _ = bs.growAndSet(0, 1u64)
    bs.invalidateIterators()
    let _ = bitTestWord<Int64>(bs, 0, 0)
    let _ = bitSetFast<Int64>(bs, 0, 0)
    let _ = bitClearFast<Int64>(bs, 0, 0)
    let _ = bitNextSet<Int64>(bs, 0, 0)

    let dq = BoundedDeque<Int64>(8)
    let _ = dq.limit
    let _ = dq.ring
    let _ = dq.head
    let _ = dq.count
    let _ = dq.hasIter
    dq.growPushFront(1)
    dq.growPushBack(2)
    dq.invalidateIterators()

    let _ = mixInt64(1)
    let _ = int64FillDense(Array<Int64>(), 0, Array<Int64>(16, repeat: 0), Array<Int64>())

    let v = Int64Vector(4)
    let _ = v.accessState
    let _: List<Int64> = v
    let _ = (v == v)
    let _ = v.hashCode()

    let m = Int64LinkedHashMap(4)
    let _: Map<Int64, Int64> = m
    let _ = (m == m)
    let _ = m.hashCode()

    let s = Int64LinkedHashSet(4)
    let _: Set<Int64> = s
    let _ = (s == s)
    let _ = s.hashCode()

    let pq = Int64PriorityQueue(4)
    let _ = (pq == pq)
    let _ = pq.hashCode()

    let mm = Int64MultiMap(4)
    let _ = (mm == mm)
    let _ = mm.hashCode()

    let ms = Int64MultiSet(4)
    let _ = (ms == ms)
    let _ = ms.hashCode()

    let bm = Int64BiMap(4)
    let _ = (bm == bm)
    let _ = bm.hashCode()
}
