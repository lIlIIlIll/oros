package oros_delivery_bench

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{BytesReader, EngineLimits, Utf8Reader}
import oros.path.Path
import oros_linux.LinuxEngine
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

main(args: Array<String>) {
    if (args.size >= 1 && args[0] == "operation-context") {
        operationContextMode(args)
        return
    }
    if (args.size >= 1 && args[0] == "tcp-partial") {
        tcpPartialMode(args)
        return
    }
    if (args.size >= 1 && args[0] == "h1-keep-alive") {
        http1KeepAliveMode(args)
        return
    }
    if (args.size >= 1 && args[0] == "collection") {
        collectionMode(args)
        return
    }
    if (args.size != 1) { throw IllegalArgumentException("Expected a writable 4096-byte file filled with ASCII a") }
    let text = ByteView(Array<Byte>(4096, repeat: 0x61))
    sample("utf8-rune", 4096, 97 * 4096, { =>
        let reader = Utf8Reader(BytesReader(text))
        var sum: Int64 = 0
        while (let Some(r) <- reader.readRune()) { sum += Int64(UInt32(r)) }
        sum
    })
    let spelling = StringBuilder()
    for (_ in 0..128) { spelling.append("/abc/./x/..") }
    let path = Path(spelling.toString())
    sample("path-normalize-128", 64, 64 * 128 * 4, { =>
        var sum: Int64 = 0
        for (_ in 0..64) { sum += path.normalize().toString().size }
        sum
    })
    let engine = LinuxEngine(EngineLimits(8192, 1, 1), 4096, 8192)
    try {
        let file = engine.openExisting(args[0])
        let dst = Array<Byte>(4096, repeat: 0)
        spawnScoped {
            try {
                sample("file-direct-readAt-4096", 64, 64 * (4096 + 97), { =>
                    var sum: Int64 = 0
                    for (i in 0..64) {
                        sum += file.direct.readAt(0, dst) + Int64(dst[i])
                    }
                    sum
                })
            } finally { file.direct.close() }
        }.await()
    } finally { engine.shutdown() }
}