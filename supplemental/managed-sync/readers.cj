package sync_hit_consumer

import oros.bytes.ByteView
import oros.io.*
import oros.testing.{ScriptedReader, Step}
import std.runtime.{getAllocatedHeapSize, getGCCount}
import std.time.MonoTime

private func receiver(model: String, data: Array<Byte>): BufferedRead {
    let view = ByteView(data)
    match (model) {
        case "bytes" => BytesReader(view)
        case "memory" => MemoryStream.fromBytes(view)
        case "queue" =>
            let q = ByteQueue(capacity: data.size)
            q.write(view)
            q
        case "buffered" =>
            let r = BufferedReader(BytesReader(view), capacity: data.size)
            if (r.peek().size != data.size) { throw IllegalStateException("not prefilled") }
            r
        case "scripted" =>
            let r = ScriptedReader([Step.Emit(data), Step.Eof])
            if (r.peek().size != data.size) { throw IllegalStateException("no current Emit prefix") }
            r
        case _ => throw IllegalArgumentException("unknown read model")
    }
}

private func sweep(r: BufferedRead, n: Int64): Int64 {
    var sum: Int64 = 0
    for (i in 0..n) {
        match (r.readByte()) {
            case Some(b) =>
                if (b != Byte(i % 251)) { throw IllegalStateException("incorrect hit byte") }
                sum += Int64(b)
            case None => throw IllegalStateException("early EOF")
        }
    }
    sum
}

main(args: Array<String>): Int64 {
    if (args.size != 2 || (args[1] != "measure" && args[1] != "check")) { return 2 }
    let n: Int64 = 251 * 256
    let data = Array<Byte>(n, {i => Byte(i % 251)})
    let warm = receiver(args[0], data)
    sweep(warm, 251)
    let r = receiver(args[0], data)
    let tick = MonoTime.now()
    let cycles = getGCCount()
    let heap = getAllocatedHeapSize()
    let sum = sweep(r, n)
    let delta = getAllocatedHeapSize() - heap
    let collections = getGCCount() - cycles
    let elapsed = (MonoTime.now() - tick).toNanoseconds()
    if (sum != 251 * 125 * 256 || !r.readByte().isNone()) { throw IllegalStateException("bad checksum or EOF") }
    println("[hit] model=${args[0]} reads=${n} ns=${elapsed} checksum=${sum} allocated=${delta} gc=${collections}")
    if (args[1] == "check" && (delta != 0 || collections != 0)) { return 1 }
    0
}
