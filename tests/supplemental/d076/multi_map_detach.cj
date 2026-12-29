package probe

import oros.collection.MultiMap
import std.collection.{ArrayList, ConcurrentModificationException}
import std.runtime.blackBox

private class Item {
    let id: Int64
    init(id: Int64) { this.id = id }
}

private func requireState(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

private func drain(chunks: ArrayList<Array<Byte>>, size: Int64): Unit {
    try {
        while (true) { chunks.add(Array<Byte>(size, repeat: 1)) }
    } catch (_: OutOfMemoryError) {}
}

private func removeUnderPressure(map: MultiMap<String, Item>, capped: Bool): ?Array<Item> {
    let chunks = ArrayList<Array<Byte>>()
    if (capped) {
        // Keep the exhaustion catch in a separate frame from the operation under test at -O2.
        let fill = blackBox(drain)
        fill(chunks, 256 * 1024)
        fill(chunks, 64 * 1024)
    } else {
        for (_ in 0..32) { chunks.add(Array<Byte>(65536, repeat: 1)) }
    }
    // Keep pressure live until the call returns. Only the removal itself may signal refusal.
    let result: ?Array<Item> = try {
        Some(map.removeAll("target"))
    } catch (_: OutOfMemoryError) {
        None
    }
    let _ = blackBox(chunks)
    result
}

main(args: Array<String>) {
    requireState(args.size == 2 && (args[0] == "control" || args[0] == "capped"), "mode")
    requireState(args[1] == "full" || args[1] == "partial", "bucket")
    let capped = args[0] == "capped"
    let partial = args[1] == "partial"
    // A full bucket transfers even under pressure. One more element requires copying a large prefix.
    let n: Int64 = if (partial) { 65537 } else { 65536 }
    let map = MultiMap<String, Item>(131072)
    let first = Item(1)
    let last = Item(2)
    map.add("before", first)
    for (_ in 0..(n - 1)) { map.add("target", first) }
    map.add("target", last)
    map.add("after", last)
    let it = map.iterator()
    requireState(it.next().getOrThrow()[0] == "before", "iterator start")
    let result = removeUnderPressure(map, capped)
    requireState(result.isNone() == (capped && partial), "unexpected allocation outcome")
    let removed = match (result) {
        case Some(items) => items
        case None =>
            requireState(map.size == n + 2 && map.keyCount == 3, "count changed on failure")
            requireState(map.keys() == ["before", "target", "after"], "order changed on failure")
            requireState(map.valueCount("target") == n, "lost group")
            let (key, item) = it.next().getOrThrow()
            requireState(key == "target" && refEq(item, first), "iterator lost its position")
            map.removeAll("target")
    }
    requireState(removed.size == n && refEq(removed[n - 1], last), "wrong tail")
    for (i in 0..(n - 1)) { requireState(refEq(removed[i], first), "wrong prefix") }
    requireState(map.size == 2 && map.keys() == ["before", "after"], "wrong commit")
    try {
        let _ = it.next()
        throw IllegalStateException("iterator survived commit")
    } catch (_: ConcurrentModificationException) {}
    map.add("target", last)
    removed[0] = first
    requireState(refEq(map.get("target")[0], last), "reused row aliases result")
    println("PASS multi-map-detach ${args[0]} ${args[1]} refused=${result.isNone()} size=${n}")
}
