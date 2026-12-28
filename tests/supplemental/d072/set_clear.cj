import oros.collection.LinkedHashSet
import std.collection.{ArrayList, ConcurrentModificationException}
import std.runtime.blackBox

private func requireState(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

private func drain(chunks: ArrayList<Array<Byte>>, size: Int64): Unit {
    try {
        while (true) { chunks.add(Array<Byte>(size, repeat: 1)) }
    } catch (_: OutOfMemoryError) {}
}

private func clearUnderPressure(set: LinkedHashSet<Int32>, capped: Bool): Bool {
    let ballast = Array<Array<Byte>>(5, { _ => Array<Byte>(1024 * 1024, repeat: 1) })
    let chunks = ArrayList<Array<Byte>>()
    if (capped) {
        let fill = blackBox(drain)
        for (size in [65536, 4096, 1024, 256]) { fill(chunks, size) }
    } else {
        for (_ in 0..32) { chunks.add(Array<Byte>(65536, repeat: 1)) }
    }
    // Only a refusal from clear itself counts; hold the pressure until the call returns.
    let refused = try {
        set.clear()
        false
    } catch (_: OutOfMemoryError) {
        true
    }
    let _ = blackBox(ballast)
    let _ = blackBox(chunks)
    refused
}

private func stale(it: Iterator<Int32>): Unit {
    try {
        let _ = it.next()
        throw IllegalStateException("stale iterator continued")
    } catch (_: ConcurrentModificationException) {}
}

main(args: Array<String>) {
    requireState(args.size == 1 && (args[0] == "control" || args[0] == "capped"), "mode")
    let capped = args[0] == "capped"
    let n = 4999
    let set = LinkedHashSet<Int32>(n)
    for (i in 0..n) { requireState(set.add(Int32(i)), "insert") }
    let it = set.iterator()
    requireState(it.next() == Some(Int32(0)), "first")
    let refused = clearUnderPressure(set, capped)
    requireState(refused == capped, "unexpected clear outcome")
    if (refused) {
        requireState(set.size == n, "lost size")
        for (i in 0..n) {
            requireState(set.contains(Int32(i)) && set.elementAt(i) == Int32(i), "lost index or order")
            if (i > 0) { requireState(it.next() == Some(Int32(i)), "lost iterator position") }
        }
        requireState(it.next().isNone(), "iterator tail")
        let live = set.iterator()
        set.clear()
        stale(live)
        requireState(it.next().isNone(), "resurrected iterator")
    } else {
        stale(it)
    }
    requireState(set.isEmpty && !set.contains(Int32(0)), "clear failed")
    requireState(set.add(42) && set.size == 1 && set.elementAt(0) == 42, "reuse failed")
    println("PASS set-clear ${args[0]} refused=${refused} reuse=42")
}
