package oros_glob_bench

import oros.glob.Glob
import oros.path.Path
import std.runtime.{getAllocatedHeapSize, getGCCount, isGCRunning, setGCThreshold}
import std.time.MonoTime

private const Rounds: Int64 = 2048

// Weight each input separately: exchanging a hit and a miss must change the checksum.
private func batch(rule: Glob, paths: Array<Path>): Int64 {
    var checksum: Int64 = 0
    for (_ in 0..Rounds) {
        for (i in 0..paths.size) {
            if (rule.matches(paths[i])) { checksum += 1 << UInt64(i) }
        }
    }
    checksum
}

// Occupancy is not a cumulative allocation counter. Only compare collection-free batches.
private func heapBatch(rule: Glob, paths: Array<Path>): (Int64, Int64) {
    let cycles = getGCCount()
    if (isGCRunning()) { throw IllegalStateException("GC active at heap baseline") }
    let before = getAllocatedHeapSize()
    let checksum = batch(rule, paths)
    let growth = getAllocatedHeapSize() - before
    if (growth < 0 || isGCRunning() || getGCCount() != cycles) {
        throw IllegalStateException("GC during heap sample")
    }
    (checksum, growth)
}

private func sample(name: String, paths: Array<Path>, expected: Int64, timed: Bool): Unit {
    let rule = Glob("**/*.txt")
    let calls = paths.size * Rounds
    let unit = if (timed) { "ns" } else { "heap-bytes" }
    for (iteration in 0..8) {
        let (checksum, total) = if (timed) {
            let start = MonoTime.now()
            let result = batch(rule, paths)
            (result, (MonoTime.now() - start).toNanoseconds())
        } else {
            heapBatch(rule, paths)
        }
        if (checksum != expected * Rounds) { throw IllegalStateException("Wrong ${name} checksum: ${checksum}") }
        if (iteration != 0) { println("${name}\t${calls}\t${checksum}\t${unit}\t${total}") }
    }
}

main(args: Array<String>) {
    if (args.size > 1 || (args.size == 1 && args[0] != "--time")) {
        throw IllegalArgumentException("Expected no arguments or --time")
    }
    let timed = args.size == 1
    if (!timed) { setGCThreshold(128 * 1024) }
    sample("single", [Path("a.txt"), Path("a.bin"), Path(""), Path("空.txt")], 9, timed)
    sample("archive", [Path("src/空.txt"), Path("src/group/c.txt"), Path("src//b.bin"), Path("a.txt/")], 3, timed)
    // Root mismatches return before allocating the row.
    sample("absolute", [Path("/a.txt"), Path("/src/group/c.txt")], 0, timed)
}
