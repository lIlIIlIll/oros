package oros_delivery_bench

import oros.algorithm.{countBy, difference, distinct, groupBy, intersect, union}
import oros.collection.{
    BiMap, BitSet, BoundedDeque, Int64BiMap, Int64LinkedHashMap, Int64LinkedHashSet, Int64MultiMap,
    Int64MultiSet, Int64PriorityQueue, Int64Vector, LinkedHashMap, LinkedHashSet, MultiMap, MultiSet,
    PriorityQueue, Vector
}
import std.collection.{ArrayDeque, ArrayList, HashMap, HashSet}
import std.convert.Parsable
import std.time.MonoTime

private const CheckMask: Int64 = 0x000f_ffff_ffff_ffff
private const MixMask: Int64 = 0x0000_ffff_ffff_ffff

private func mixCheck(acc: Int64, value: Int64): Int64 {
    (((acc & MixMask) * 31) + (value & 0x7fff_ffff)) & CheckMask
}

private func nextRng(state: Int64): Int64 {
    ((state & 0x7fff_ffff) * 1103515245 + 12345) & 0x7fff_ffff
}

private func defaultIters(name: String): Int64 {
    match (name) {
        case "linked-hash-map" => 24
        case "linked-hash-set" => 24
        case "vector" => 128
        case "bit-set" => 256
        case "priority-queue" => 24
        case "bounded-deque" => 256
        case "multi-map" => 48
        case "multi-set" => 96
        case "bi-map" => 48
        case "algorithm" => 96
        case _ => throw IllegalArgumentException("Unknown collection bench case: ${name}")
    }
}

private func runCase(name: String, variant: String, iters: Int64): Int64 {
    if (variant == "std-heap" && name == "priority-queue") {
        return benchPqHeapStd(iters)
    }
    if (variant == "natural" && name == "priority-queue") {
        return benchPqOros(iters, natural: true)
    }
    if (variant == "opt") {
        return match (name) {
            case "linked-hash-map" => benchLhmOpt(iters)
            case "linked-hash-set" => benchLhsOpt(iters)
            case "vector" => benchVecOpt(iters)
            case "bit-set" => benchBitSetOros(iters)
            case "priority-queue" => benchPqOpt(iters)
            case "bounded-deque" => benchDequeOros(iters)
            case "multi-map" => benchMultiMapOpt(iters)
            case "multi-set" => benchMultiSetOpt(iters)
            case "bi-map" => benchBiMapOpt(iters)
            case "algorithm" => benchAlgorithm(true, iters)
            case _ => throw IllegalArgumentException("Unknown collection bench case: ${name}")
        }
    }
    let isOros = match (variant) {
        case "oros" => true
        case "std" => false
        case _ => throw IllegalArgumentException("Expected oros, opt, std, or priority-queue natural/std-heap, got: ${variant}")
    }
    match (name) {
        case "linked-hash-map" => if (isOros) { benchLhmOros(iters) } else { benchLhmStd(iters) }
        case "linked-hash-set" => if (isOros) { benchLhsOros(iters) } else { benchLhsStd(iters) }
        case "vector" => if (isOros) { benchVecOros(iters) } else { benchVecStd(iters) }
        case "bit-set" => if (isOros) { benchBitSetOros(iters) } else { benchBitSetStd(iters) }
        case "priority-queue" => if (isOros) { benchPqOros(iters) } else { benchPqStd(iters) }
        case "bounded-deque" => if (isOros) { benchDequeOros(iters) } else { benchDequeStd(iters) }
        case "multi-map" => if (isOros) { benchMultiMapOros(iters) } else { benchMultiMapStd(iters) }
        case "multi-set" => if (isOros) { benchMultiSetOros(iters) } else { benchMultiSetStd(iters) }
        case "bi-map" => if (isOros) { benchBiMapOros(iters) } else { benchBiMapStd(iters) }
        case "algorithm" => benchAlgorithm(isOros, iters)
        case _ => throw IllegalArgumentException("Unknown collection bench case: ${name}")
    }
}

func collectionMode(args: Array<String>): Unit {
    let inProc = args.size >= 2 && args[1] == "inproc"
    let base = if (inProc) { 2 } else { 1 }
    if (args.size < base + 2 || args.size > base + 3) {
        throw IllegalArgumentException("Usage: collection [inproc] <case> <oros|opt|natural|std|std-heap> [iters]")
    }
    let name = args[base]
    let variant = args[base + 1]
    let iters = if (args.size == base + 3) { Int64.parse(args[base + 2]) } else { defaultIters(name) }
    if (iters <= 0) { throw IllegalArgumentException("iters must be positive") }
    if (!inProc) {
        let checksum = runCase(name, variant, iters)
        println("${name}\t${variant}\t${iters}\t${checksum}")
        return
    }
    var expected: Int64 = -1
    for (batch in 0..8) {
        let start = MonoTime.now()
        let checksum = runCase(name, variant, iters)
        let nanos = (MonoTime.now() - start).toNanoseconds()
        if (batch == 0) {
            expected = checksum
        } else {
            if (checksum != expected) { throw IllegalStateException("Checksum drift for ${name}/${variant}") }
            println("inproc\t${name}\t${variant}\t${iters}\t${batch}\t${nanos}\t${checksum}")
        }
    }
}

private func benchLhmOpt(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let map = Int64LinkedHashMap(n)
        for (i in 0..n) { let _ = map.put(i * 3 + 1, i + r) }
        for (i in 0..(n / 2)) { let _ = map.put((i * 2) * 3 + 1, i * 5 + r) }
        var acc: Int64 = 0
        for (i in 0..n) {
            if (let Some(v) <- map.get(i * 3 + (i & 1) * 2)) { acc = mixCheck(acc, v) }
        }
        for (i in 0..(n / 4)) { let _ = map.remove((i * 4) * 3 + 1) }
        for (i in 0..(n / 4)) { let _ = map.put(10000 + i, i + r) }
        for ((k, v) in map) { acc = mixCheck(acc, k + v * 7) }
        let snap = map.toArray()
        acc = mixCheck(acc, snap.size)
        map.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchLhsOpt(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let set = Int64LinkedHashSet(n)
        for (i in 0..n) { let _ = set.add(i * 3 + 1) }
        for (i in 0..(n / 2)) { let _ = set.add((i * 2) * 3 + 1) }
        var acc: Int64 = r
        for (i in 0..n) {
            if (set.contains(i * 3 + (i & 1) * 2)) { acc = mixCheck(acc, i) }
        }
        for (i in 0..(n / 4)) { let _ = set.remove((i * 4) * 3 + 1) }
        for (i in 0..(n / 4)) { let _ = set.add(10000 + i) }
        for (v in set) { acc = mixCheck(acc, v) }
        let snap = set.toArray()
        acc = mixCheck(acc, snap.size)
        set.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchVecOpt(iters: Int64): Int64 {
    let n: Int64 = 2048
    let patch = Array<Int64>(256, { i => 5000 + i })
    var total: Int64 = 0
    for (r in 0..iters) {
        let vec = Int64Vector(n)
        for (i in 0..n) { vec.add(i + r) }
        let _ = vec.removeIf { v => (v & 1) == 0 }
        let _ = vec.insertAll(64, patch)
        var acc: Int64 = 0
        for (i in 0..vec.size) {
            let v = vec[i]
            vec[i] = v + 1
            acc = mixCheck(acc, vec[i])
        }
        for (v in vec) { acc = mixCheck(acc, v) }
        vec.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchPqOpt(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    var seed: Int64 = 1234567
    for (_ in 0..iters) {
        let pq = Int64PriorityQueue(n)
        for (_ in 0..n) {
            seed = nextRng(seed)
            pq.push(seed & 0x3ff)
        }
        var acc: Int64 = 0
        for (_ in 0..(n / 2)) {
            if (let Some(v) <- pq.pop()) { acc = mixCheck(acc, v) }
        }
        for (_ in 0..(n / 2)) {
            seed = nextRng(seed)
            pq.push(seed & 0x3ff)
        }
        while (let Some(v) <- pq.pop()) {
            acc = mixCheck(acc, v)
        }
        total = (total + acc) & CheckMask
    }
    total
}

private func heapPush(heap: ArrayList<Int64>, value: Int64): Unit {
    heap.add(value)
    var i = heap.size - 1
    while (i > 0) {
        let parent = (i - 1) >> 1
        if (heap[parent] <= heap[i]) { break }
        let tmp = heap[parent]
        heap[parent] = heap[i]
        heap[i] = tmp
        i = parent
    }
}

private func heapPop(heap: ArrayList<Int64>): Option<Int64> {
    if (heap.size == 0) { return None }
    let top = heap[0]
    let last = heap.remove(at: heap.size - 1)
    if (heap.size > 0) {
        heap[0] = last
        var i: Int64 = 0
        let n = heap.size
        while (true) {
            let left = (i << 1) + 1
            if (left >= n) { break }
            let right = left + 1
            let smallest = if (right < n && heap[right] < heap[left]) { right } else { left }
            if (heap[i] <= heap[smallest]) { break }
            let tmp = heap[i]
            heap[i] = heap[smallest]
            heap[smallest] = tmp
            i = smallest
        }
    }
    Some(top)
}

private func benchPqHeapStd(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    var seed: Int64 = 1234567
    for (_ in 0..iters) {
        let heap = ArrayList<Int64>()
        for (_ in 0..n) {
            seed = nextRng(seed)
            heapPush(heap, seed & 0x3ff)
        }
        var acc: Int64 = 0
        for (_ in 0..(n / 2)) {
            if (let Some(v) <- heapPop(heap)) { acc = mixCheck(acc, v) }
        }
        for (_ in 0..(n / 2)) {
            seed = nextRng(seed)
            heapPush(heap, seed & 0x3ff)
        }
        while (let Some(v) <- heapPop(heap)) {
            acc = mixCheck(acc, v)
        }
        total = (total + acc) & CheckMask
    }
    total
}

private func benchMultiMapOpt(iters: Int64): Int64 {
    let keys: Int64 = 128
    let vals: Int64 = 8
    var total: Int64 = 0
    for (r in 0..iters) {
        let mm = Int64MultiMap(keys * vals)
        for (v in 0..vals) {
            for (k in 0..keys) { mm.add(k, v * 100 + k + r) }
        }
        var acc: Int64 = 0
        for (k in 0..keys) {
            let group = mm.get(k)
            var h: Int64 = k
            for (v in group) { h = mixCheck(h, v) }
            acc = (acc + h) & CheckMask
        }
        for (k in 0..(keys / 2)) {
            if (let Some(v) <- mm.removeFirst(k * 2)) { acc = (acc + v) & CheckMask }
        }
        for (k in 0..(keys / 4)) {
            let removed = mm.removeAll(k * 4 + 1)
            acc = (acc + removed.size) & CheckMask
        }
        for (k in 0..(keys / 4)) { mm.add(k * 4 + 1, 9000 + r) }
        acc = (acc + mm.size + mm.keyCount) & CheckMask
        mm.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchMultiSetOpt(iters: Int64): Int64 {
    let distinctN: Int64 = 256
    var total: Int64 = 0
    for (r in 0..iters) {
        let ms = Int64MultiSet(distinctN)
        for (round in 0..4) {
            let delta = if ((round & 1) == 0) { 1 } else { 3 }
            for (k in 0..distinctN) { let _ = ms.add(k, delta: delta) }
        }
        var acc: Int64 = r
        for (k in 0..distinctN) { acc = (acc + ms.count(k)) & CheckMask }
        for (k in 0..(distinctN / 2)) { let _ = ms.remove(k * 2, delta: 5) }
        for (k in 0..(distinctN / 4)) { let _ = ms.remove(k * 4 + 1, delta: 8) }
        for ((k, c) in ms) { acc = (acc + k * 31 + c) & CheckMask }
        ms.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchBiMapOpt(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let bm = Int64BiMap(n)
        for (i in 0..n) { let _ = bm.put(i, 10000 + i + r) }
        for (i in 0..(n / 4)) { let _ = bm.put(i * 4, 20000 + i + r) }
        var acc: Int64 = 0
        for (i in 0..n) {
            if (let Some(v) <- bm.get(i)) { acc = (acc + v) & CheckMask }
            if (let Some(k) <- bm.getKey(10000 + i + r)) { acc = (acc + k) & CheckMask }
        }
        for (i in 0..(n / 8)) { let _ = bm.removeKey(i * 8 + 1) }
        for (i in 0..(n / 8)) { let _ = bm.removeValue(10000 + i * 8 + 2 + r) }
        for ((k, v) in bm) { acc = (acc + k * 31 + v * 17) & CheckMask }
        bm.clear()
        total = (total + acc) & CheckMask
    }
    total
}
private func benchLhmOros(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let map = LinkedHashMap<Int64, Int64>(n)
        for (i in 0..n) { let _ = map.put(i * 3 + 1, i + r) }
        for (i in 0..(n / 2)) { let _ = map.put((i * 2) * 3 + 1, i * 5 + r) }
        var acc: Int64 = 0
        for (i in 0..n) {
            if (let Some(v) <- map.get(i * 3 + (i & 1) * 2)) { acc = mixCheck(acc, v) }
        }
        for (i in 0..(n / 4)) { let _ = map.remove((i * 4) * 3 + 1) }
        for (i in 0..(n / 4)) { let _ = map.put(10000 + i, i + r) }
        for ((k, v) in map) { acc = mixCheck(acc, k + v * 7) }
        let snap = map.toArray()
        acc = mixCheck(acc, snap.size)
        map.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchLhmStd(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let map = HashMap<Int64, Int64>()
        let order = ArrayList<Int64>()
        for (i in 0..n) {
            let k = i * 3 + 1
            if (map.add(k, i + r).isNone()) { order.add(k) }
        }
        for (i in 0..(n / 2)) {
            let k = (i * 2) * 3 + 1
            if (map.add(k, i * 5 + r).isNone()) { order.add(k) }
        }
        var acc: Int64 = 0
        for (i in 0..n) {
            if (let Some(v) <- map.get(i * 3 + (i & 1) * 2)) { acc = mixCheck(acc, v) }
        }
        for (i in 0..(n / 4)) {
            let k = (i * 4) * 3 + 1
            if (map.remove(k).isSome()) {
                for (j in 0..order.size) {
                    if (order[j] == k) {
                        let _ = order.remove(at: j)
                        break
                    }
                }
            }
        }
        for (i in 0..(n / 4)) {
            let k = 10000 + i
            if (map.add(k, i + r).isNone()) { order.add(k) }
        }
        for (k in order) {
            if (let Some(v) <- map.get(k)) { acc = mixCheck(acc, k + v * 7) }
        }
        let snap = Array<(Int64, Int64)>(order.size, { i => (order[i], map[order[i]]) })
        acc = mixCheck(acc, snap.size)
        map.clear()
        order.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchLhsOros(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let set = LinkedHashSet<Int64>(n)
        for (i in 0..n) { let _ = set.add(i * 3 + 1) }
        for (i in 0..(n / 2)) { let _ = set.add((i * 2) * 3 + 1) }
        var acc: Int64 = r
        for (i in 0..n) {
            if (set.contains(i * 3 + (i & 1) * 2)) { acc = mixCheck(acc, i) }
        }
        for (i in 0..(n / 4)) { let _ = set.remove((i * 4) * 3 + 1) }
        for (i in 0..(n / 4)) { let _ = set.add(10000 + i) }
        for (v in set) { acc = mixCheck(acc, v) }
        let snap = set.toArray()
        acc = mixCheck(acc, snap.size)
        set.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchLhsStd(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let set = HashSet<Int64>()
        let order = ArrayList<Int64>()
        for (i in 0..n) {
            let v = i * 3 + 1
            if (set.add(v)) { order.add(v) }
        }
        for (i in 0..(n / 2)) {
            let v = (i * 2) * 3 + 1
            if (set.add(v)) { order.add(v) }
        }
        var acc: Int64 = r
        for (i in 0..n) {
            if (set.contains(i * 3 + (i & 1) * 2)) { acc = mixCheck(acc, i) }
        }
        for (i in 0..(n / 4)) {
            let v = (i * 4) * 3 + 1
            if (set.remove(v)) {
                for (j in 0..order.size) {
                    if (order[j] == v) {
                        let _ = order.remove(at: j)
                        break
                    }
                }
            }
        }
        for (i in 0..(n / 4)) {
            let v = 10000 + i
            if (set.add(v)) { order.add(v) }
        }
        for (v in order) { acc = mixCheck(acc, v) }
        let snap = order.toArray()
        acc = mixCheck(acc, snap.size)
        set.clear()
        order.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchVecOros(iters: Int64): Int64 {
    let n: Int64 = 2048
    let patch = Array<Int64>(256, { i => 5000 + i })
    var total: Int64 = 0
    for (r in 0..iters) {
        let vec = Vector<Int64>(n)
        for (i in 0..n) { vec.add(i + r) }
        let _ = vec.removeIf { v => (v & 1) == 0 }
        let _ = vec.insertAll(64, patch)
        var acc: Int64 = 0
        for (i in 0..vec.size) {
            let v = vec[i]
            vec[i] = v + 1
            acc = mixCheck(acc, vec[i])
        }
        for (v in vec) { acc = mixCheck(acc, v) }
        vec.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchVecStd(iters: Int64): Int64 {
    let n: Int64 = 2048
    let patch = Array<Int64>(256, { i => 5000 + i })
    var total: Int64 = 0
    for (r in 0..iters) {
        let list = ArrayList<Int64>()
        for (i in 0..n) { list.add(i + r) }
        list.removeIf { v => (v & 1) == 0 }
        list.add(all: patch, at: 64)
        var acc: Int64 = 0
        for (i in 0..list.size) {
            let v = list[i]
            list[i] = v + 1
            acc = mixCheck(acc, list[i])
        }
        for (v in list) { acc = mixCheck(acc, v) }
        list.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchBitSetOros(iters: Int64): Int64 {
    let maxBits: Int64 = 4096
    var total: Int64 = 0
    for (r in 0..iters) {
        let a = BitSet(maxBits)
        let b = BitSet(maxBits)
        var bit = r & 3
        while (bit < maxBits) {
            let _ = a.set(bit)
            bit += 5
        }
        bit = (r + 1) & 3
        while (bit < maxBits) {
            let _ = b.set(bit)
            bit += 7
        }
        var acc: Int64 = 0
        for (i in 0..maxBits) {
            if (a.test(i)) { acc = (acc + i) & CheckMask }
        }
        let _ = a.unionWith(b)
        let _ = a.subtractWith(b)
        let _ = a.xorWith(b)
        let _ = a.intersectWith(b)
        var cur = a.nextSetBit(0)
        while (let Some(idx) <- cur) {
            acc = (acc + idx) & CheckMask
            cur = a.nextSetBit(idx + 1)
        }
        acc = (acc + a.cardinality) & CheckMask
        a.clear()
        b.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchBitSetStd(iters: Int64): Int64 {
    let maxBits: Int64 = 4096
    var total: Int64 = 0
    for (r in 0..iters) {
        let a = Array<Bool>(maxBits, repeat: false)
        let b = Array<Bool>(maxBits, repeat: false)
        var bit = r & 3
        while (bit < maxBits) {
            a[bit] = true
            bit += 5
        }
        bit = (r + 1) & 3
        while (bit < maxBits) {
            b[bit] = true
            bit += 7
        }
        var acc: Int64 = 0
        for (i in 0..maxBits) {
            if (a[i]) { acc = (acc + i) & CheckMask }
        }
        for (i in 0..maxBits) { a[i] = a[i] || b[i] }
        for (i in 0..maxBits) { a[i] = a[i] && !b[i] }
        for (i in 0..maxBits) { a[i] = a[i] != b[i] }
        for (i in 0..maxBits) { a[i] = a[i] && b[i] }
        var card: Int64 = 0
        for (i in 0..maxBits) {
            if (a[i]) {
                acc = (acc + i) & CheckMask
                card++
            }
        }
        acc = (acc + card) & CheckMask
        for (i in 0..maxBits) { a[i] = false; b[i] = false }
        total = (total + acc) & CheckMask
    }
    total
}

private func benchPqOros(iters: Int64, natural!: Bool = false): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    var seed: Int64 = 1234567
    for (_ in 0..iters) {
        let pq = if (natural) {
            PriorityQueue<Int64>.natural(n)
        } else {
            PriorityQueue<Int64>(n, { a, b => if (a < b) { -1 } else if (a > b) { 1 } else { 0 } })
        }
        for (_ in 0..n) {
            seed = nextRng(seed)
            pq.push(seed & 0x3ff)
        }
        var acc: Int64 = 0
        for (_ in 0..(n / 2)) {
            if (let Some(v) <- pq.pop()) { acc = mixCheck(acc, v) }
        }
        for (_ in 0..(n / 2)) {
            seed = nextRng(seed)
            pq.push(seed & 0x3ff)
        }
        while (let Some(v) <- pq.pop()) {
            acc = mixCheck(acc, v)
        }
        total = (total + acc) & CheckMask
    }
    total
}

private func sortedDescInsert(list: ArrayList<Int64>, value: Int64): Unit {
    var lo: Int64 = 0
    var hi: Int64 = list.size
    while (lo < hi) {
        let mid = lo + ((hi - lo) >> 1)
        if (list[mid] > value) { lo = mid + 1 } else { hi = mid }
    }
    list.add(value, at: lo)
}

private func benchPqStd(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    var seed: Int64 = 1234567
    for (_ in 0..iters) {
        let list = ArrayList<Int64>()
        for (_ in 0..n) {
            seed = nextRng(seed)
            sortedDescInsert(list, seed & 0x3ff)
        }
        var acc: Int64 = 0
        for (_ in 0..(n / 2)) {
            acc = mixCheck(acc, list.remove(at: list.size - 1))
        }
        for (_ in 0..(n / 2)) {
            seed = nextRng(seed)
            sortedDescInsert(list, seed & 0x3ff)
        }
        while (list.size > 0) {
            acc = mixCheck(acc, list.remove(at: list.size - 1))
        }
        total = (total + acc) & CheckMask
    }
    total
}

private func benchDequeOros(iters: Int64): Int64 {
    let cap: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let dq = BoundedDeque<Int64>(cap)
        for (i in 0..(cap / 2)) {
            if ((i & 1) == 0) { dq.pushBack(i + r) } else { dq.pushFront(i + r) }
        }
        var acc: Int64 = 0
        for (i in 0..(cap * 2)) {
            if ((i & 1) == 0) {
                dq.pushBack(i + 1000)
                if (let Some(v) <- dq.popFront()) { acc = mixCheck(acc, v) }
            } else {
                dq.pushFront(i + 2000)
                if (let Some(v) <- dq.popBack()) { acc = mixCheck(acc, v) }
            }
        }
        if (let Some(v) <- dq.peekFront()) { acc = mixCheck(acc, v) }
        if (let Some(v) <- dq.peekBack()) { acc = mixCheck(acc, v) }
        for (v in dq) { acc = mixCheck(acc, v) }
        dq.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchDequeStd(iters: Int64): Int64 {
    let cap: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let dq = ArrayDeque<Int64>()
        for (i in 0..(cap / 2)) {
            if ((i & 1) == 0) { dq.addLast(i + r) } else { dq.addFirst(i + r) }
        }
        var acc: Int64 = 0
        for (i in 0..(cap * 2)) {
            if ((i & 1) == 0) {
                dq.addLast(i + 1000)
                if (let Some(v) <- dq.removeFirst()) { acc = mixCheck(acc, v) }
            } else {
                dq.addFirst(i + 2000)
                if (let Some(v) <- dq.removeLast()) { acc = mixCheck(acc, v) }
            }
        }
        if (let Some(v) <- dq.first) { acc = mixCheck(acc, v) }
        if (let Some(v) <- dq.last) { acc = mixCheck(acc, v) }
        for (v in dq) { acc = mixCheck(acc, v) }
        dq.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchMultiMapOros(iters: Int64): Int64 {
    let keys: Int64 = 128
    let vals: Int64 = 8
    var total: Int64 = 0
    for (r in 0..iters) {
        let mm = MultiMap<Int64, Int64>(keys * vals)
        for (v in 0..vals) {
            for (k in 0..keys) { mm.add(k, v * 100 + k + r) }
        }
        var acc: Int64 = 0
        for (k in 0..keys) {
            let group = mm.get(k)
            var h: Int64 = k
            for (v in group) { h = mixCheck(h, v) }
            acc = (acc + h) & CheckMask
        }
        for (k in 0..(keys / 2)) {
            if (let Some(v) <- mm.removeFirst(k * 2)) { acc = (acc + v) & CheckMask }
        }
        for (k in 0..(keys / 4)) {
            let removed = mm.removeAll(k * 4 + 1)
            acc = (acc + removed.size) & CheckMask
        }
        for (k in 0..(keys / 4)) { mm.add(k * 4 + 1, 9000 + r) }
        acc = (acc + mm.size + mm.keyCount) & CheckMask
        mm.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchMultiMapStd(iters: Int64): Int64 {
    let keys: Int64 = 128
    let vals: Int64 = 8
    var total: Int64 = 0
    for (r in 0..iters) {
        let mm = HashMap<Int64, ArrayList<Int64>>()
        var count: Int64 = 0
        for (v in 0..vals) {
            for (k in 0..keys) {
                let list = match (mm.get(k)) {
                    case Some(existing) => existing
                    case None =>
                        let created = ArrayList<Int64>()
                        let _ = mm.add(k, created)
                        created
                }
                list.add(v * 100 + k + r)
                count++
            }
        }
        var acc: Int64 = 0
        for (k in 0..keys) {
            var h: Int64 = k
            if (let Some(group) <- mm.get(k)) {
                for (v in group) { h = mixCheck(h, v) }
            }
            acc = (acc + h) & CheckMask
        }
        for (k in 0..(keys / 2)) {
            let key = k * 2
            if (let Some(group) <- mm.get(key)) {
                let v = group.remove(at: 0)
                count--
                if (group.size == 0) { let _ = mm.remove(key) }
                acc = (acc + v) & CheckMask
            }
        }
        for (k in 0..(keys / 4)) {
            if (let Some(group) <- mm.remove(k * 4 + 1)) {
                count -= group.size
                acc = (acc + group.size) & CheckMask
            }
        }
        for (k in 0..(keys / 4)) {
            let key = k * 4 + 1
            let list = match (mm.get(key)) {
                case Some(existing) => existing
                case None =>
                    let created = ArrayList<Int64>()
                    let _ = mm.add(key, created)
                    created
            }
            list.add(9000 + r)
            count++
        }
        acc = (acc + count + mm.size) & CheckMask
        mm.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchMultiSetOros(iters: Int64): Int64 {
    let distinctN: Int64 = 256
    var total: Int64 = 0
    for (r in 0..iters) {
        let ms = MultiSet<Int64>(distinctN)
        for (round in 0..4) {
            let delta = if ((round & 1) == 0) { 1 } else { 3 }
            for (k in 0..distinctN) { let _ = ms.add(k, delta: delta) }
        }
        var acc: Int64 = r
        for (k in 0..distinctN) { acc = (acc + ms.count(k)) & CheckMask }
        for (k in 0..(distinctN / 2)) { let _ = ms.remove(k * 2, delta: 5) }
        for (k in 0..(distinctN / 4)) { let _ = ms.remove(k * 4 + 1, delta: 8) }
        for ((k, c) in ms) { acc = (acc + k * 31 + c) & CheckMask }
        ms.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchMultiSetStd(iters: Int64): Int64 {
    let distinctN: Int64 = 256
    var total: Int64 = 0
    for (r in 0..iters) {
        let map = HashMap<Int64, Int64>()
        for (round in 0..4) {
            let delta = if ((round & 1) == 0) { 1 } else { 3 }
            for (k in 0..distinctN) {
                let prev = map.get(k) ?? 0
                let _ = map.add(k, prev + delta)
            }
        }
        var acc: Int64 = r
        for (k in 0..distinctN) { acc = (acc + (map.get(k) ?? 0)) & CheckMask }
        for (k in 0..(distinctN / 2)) {
            let key = k * 2
            if (let Some(prev) <- map.get(key)) {
                if (prev <= 5) { let _ = map.remove(key) } else { let _ = map.add(key, prev - 5) }
            }
        }
        for (k in 0..(distinctN / 4)) {
            let key = k * 4 + 1
            if (let Some(prev) <- map.get(key)) {
                if (prev <= 8) { let _ = map.remove(key) } else { let _ = map.add(key, prev - 8) }
            }
        }
        for ((k, c) in map) { acc = (acc + k * 31 + c) & CheckMask }
        map.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchBiMapOros(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let bm = BiMap<Int64, Int64>(n)
        for (i in 0..n) { let _ = bm.put(i, 10000 + i + r) }
        for (i in 0..(n / 4)) { let _ = bm.put(i * 4, 20000 + i + r) }
        var acc: Int64 = 0
        for (i in 0..n) {
            if (let Some(v) <- bm.get(i)) { acc = (acc + v) & CheckMask }
            if (let Some(k) <- bm.getKey(10000 + i + r)) { acc = (acc + k) & CheckMask }
        }
        for (i in 0..(n / 8)) { let _ = bm.removeKey(i * 8 + 1) }
        for (i in 0..(n / 8)) { let _ = bm.removeValue(10000 + i * 8 + 2 + r) }
        for ((k, v) in bm) { acc = (acc + k * 31 + v * 17) & CheckMask }
        bm.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func benchBiMapStd(iters: Int64): Int64 {
    let n: Int64 = 512
    var total: Int64 = 0
    for (r in 0..iters) {
        let fwd = HashMap<Int64, Int64>()
        let rev = HashMap<Int64, Int64>()
        for (i in 0..n) {
            let v = 10000 + i + r
            let _ = fwd.add(i, v)
            let _ = rev.add(v, i)
        }
        for (i in 0..(n / 4)) {
            let k = i * 4
            let nv = 20000 + i + r
            if (let Some(ov) <- fwd.get(k)) { let _ = rev.remove(ov) }
            let _ = fwd.add(k, nv)
            let _ = rev.add(nv, k)
        }
        var acc: Int64 = 0
        for (i in 0..n) {
            if (let Some(v) <- fwd.get(i)) { acc = (acc + v) & CheckMask }
            if (let Some(k) <- rev.get(10000 + i + r)) { acc = (acc + k) & CheckMask }
        }
        for (i in 0..(n / 8)) {
            if (let Some(v) <- fwd.remove(i * 8 + 1)) { let _ = rev.remove(v) }
        }
        for (i in 0..(n / 8)) {
            if (let Some(k) <- rev.remove(10000 + i * 8 + 2 + r)) { let _ = fwd.remove(k) }
        }
        for ((k, v) in fwd) { acc = (acc + k * 31 + v * 17) & CheckMask }
        fwd.clear()
        rev.clear()
        total = (total + acc) & CheckMask
    }
    total
}

private func foldArray(items: Array<Int64>, initAcc: Int64): Int64 {
    var acc = initAcc
    for (v in items) { acc = mixCheck(acc, v) }
    acc
}

private func benchAlgorithm(isOros: Bool, iters: Int64): Int64 {
    let n: Int64 = 1024
    let left = Array<Int64>(n, { i => (i * 7 + (i & 3)) % 700 })
    let right = Array<Int64>(n, { i => ((i * 5 + 350) % 700) })
    let keyFn = { x: Int64 => x & 63 }
    var total: Int64 = 0
    for (_ in 0..iters) {
        var acc: Int64 = 0
        if (isOros) {
            acc = foldArray(distinct(left), acc)
            for ((k, grp) in groupBy(left, keyFn)) {
                acc = mixCheck(acc, k)
                acc = foldArray(grp, acc)
            }
            for ((k, c) in countBy(left, keyFn)) {
                acc = mixCheck(acc, k * 31 + c)
            }
            acc = foldArray(union(left, right), acc)
            acc = foldArray(intersect(left, right), acc)
            acc = foldArray(difference(left, right), acc)
        } else {
            acc = foldArray(stdDistinct(left), acc)
            for ((k, grp) in stdGroupBy(left, keyFn)) {
                acc = mixCheck(acc, k)
                acc = foldArray(grp, acc)
            }
            for ((k, c) in stdCountBy(left, keyFn)) {
                acc = mixCheck(acc, k * 31 + c)
            }
            acc = foldArray(stdUnion(left, right), acc)
            acc = foldArray(stdIntersect(left, right), acc)
            acc = foldArray(stdDifference(left, right), acc)
        }
        total = (total + acc) & CheckMask
    }
    total
}

private func stdDistinct(items: Array<Int64>): Array<Int64> {
    let seen = HashSet<Int64>()
    let out = ArrayList<Int64>()
    for (item in items) {
        if (seen.add(item)) { out.add(item) }
    }
    out.toArray()
}

private func stdGroupBy(items: Array<Int64>, keyFn: (Int64) -> Int64): Array<(Int64, Array<Int64>)> {
    let index = HashMap<Int64, Int64>()
    let keys = ArrayList<Int64>()
    let groups = ArrayList<ArrayList<Int64>>()
    for (item in items) {
        let k = keyFn(item)
        match (index.get(k)) {
            case Some(slot) => groups[slot].add(item)
            case None =>
                let _ = index.add(k, groups.size)
                keys.add(k)
                let g = ArrayList<Int64>()
                g.add(item)
                groups.add(g)
        }
    }
    Array<(Int64, Array<Int64>)>(groups.size, { i => (keys[i], groups[i].toArray()) })
}

private func stdCountBy(items: Array<Int64>, keyFn: (Int64) -> Int64): Array<(Int64, Int64)> {
    let index = HashMap<Int64, Int64>()
    let keys = ArrayList<Int64>()
    let counts = ArrayList<Int64>()
    for (item in items) {
        let k = keyFn(item)
        match (index.get(k)) {
            case Some(slot) => counts[slot] += 1
            case None =>
                let _ = index.add(k, counts.size)
                keys.add(k)
                counts.add(1)
        }
    }
    Array<(Int64, Int64)>(counts.size, { i => (keys[i], counts[i]) })
}

private func stdUnion(left: Array<Int64>, right: Array<Int64>): Array<Int64> {
    let seen = HashSet<Int64>()
    let out = ArrayList<Int64>()
    for (item in left) { if (seen.add(item)) { out.add(item) } }
    for (item in right) { if (seen.add(item)) { out.add(item) } }
    out.toArray()
}

private func stdIntersect(left: Array<Int64>, right: Array<Int64>): Array<Int64> {
    let rightSet = HashSet<Int64>()
    for (item in right) { let _ = rightSet.add(item) }
    let out = ArrayList<Int64>()
    for (item in left) { if (rightSet.remove(item)) { out.add(item) } }
    out.toArray()
}

private func stdDifference(left: Array<Int64>, right: Array<Int64>): Array<Int64> {
    let blocked = HashSet<Int64>()
    for (item in right) { let _ = blocked.add(item) }
    let out = ArrayList<Int64>()
    for (item in left) { if (blocked.add(item)) { out.add(item) } }
    out.toArray()
}
