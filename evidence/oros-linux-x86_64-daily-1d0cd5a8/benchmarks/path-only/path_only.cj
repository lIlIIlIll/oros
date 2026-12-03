package path_normalize_control
import oros.path.Path
import std.time.MonoTime
/* One untimed warm-up followed by seven batches. Consume the result of every
 * batch. No fixture creation, compilation, engine start or printing is timed. */
private func sample(name: String, count: Int64, expected: Int64, body: () -> Int64): Unit {
    for (batch in 0..8) {
        let start = MonoTime.now()
        let checksum = body()
        let nanos = (MonoTime.now() - start).toNanoseconds()
        if (checksum != expected) { throw IllegalStateException("Bad ${name} checksum: ${checksum}") }
        if (batch != 0) { println("${name}\t${count}\t${nanos}\t${checksum}") }
    }
}
main(): Unit {
    let spelling = StringBuilder()
    for (_ in 0..128) { spelling.append("/abc/./x/..") }
    let path = Path(spelling.toString())
    sample("path-normalize-128", 64, 64 * 128 * 4, { =>
        var sum: Int64 = 0
        for (_ in 0..64) { sum += path.normalize().toString().size }
        sum
    })
}
