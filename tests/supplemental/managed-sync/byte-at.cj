package optional_byte_consumer

import oros.bytes.ByteView
import oros.io.{BytesReader, SeekFrom}
import std.runtime.getGCCount
import std.sync.{AtomicBool, SyncCounter}

private func pressure(view: ByteView): Unit {
    let started = SyncCounter(1)
    let running = AtomicBool(true)
    let before = getGCCount()
    let job = spawn {
        let ring = Array<Array<Byte>>(8, repeat: Array<Byte>())
        var turns: Int64 = 0
        started.dec()
        while (running.load()) {
            ring[turns % 8] = Array<Byte>(65536, repeat: Byte(turns % 237))
            turns++
        }
        turns
    }
    started.waitUntilZero()
    let reader = BytesReader(view)
    var passes: Int64 = 0
    try {
        while (passes < 256 || getGCCount() - before < 3) {
            if (reader.seek(SeekFrom.Begin(0)) != 0 || reader.readByte() != Some<Byte>(9) ||
                reader.readByte() != Some<Byte>(255) || reader.readByte().isSome() ||
                view.byteAt(0) != Some<Byte>(9)) { throw IllegalStateException("bytes moved under GC") }
            passes++
        }
    } finally { running.store(false) }
    let arrays = job.get()
    println("[byteAt-gc] passes=${passes} pressure-arrays=${arrays} collections=${getGCCount() - before}")
}

main(): Int64 {
    let bytes: Array<Byte> = [17, 18, 0, 255, 19]
    let view = ByteView(bytes.slice(1, 4)).slice(1, 2)
    if (view.byteAt(-1).isSome() || view.byteAt(Int64.Min).isSome() || view.byteAt(2).isSome() ||
        view.byteAt(Int64.Max).isSome() || view.slice(2, 0).byteAt(0).isSome()) { return 1 }
    if (view.byteAt(0) != Some<Byte>(0) || view.byteAt(1) != Some<Byte>(255)) { return 1 }
    bytes[2] = 9
    if (view.byteAt(0) != Some<Byte>(9)) { return 1 }
    pressure(view)
    println("PASS byteAt bounds=negative/min/size/max/empty nested-offset=2 alias=9 zero=present")
    0
}
