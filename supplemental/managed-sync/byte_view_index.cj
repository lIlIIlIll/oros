package byte_view_consumer

import oros.bytes.ByteView
import std.runtime.getGCCount
import std.sync.{AtomicBool, SyncCounter}
import std.time.MonoTime

func check(ok: Bool, msg: String): Unit { if (!ok) { throw IllegalStateException(msg) } }

func sweep(view: ByteView, count: Int64): Int64 {
    var sum: Int64 = 0
    for (_ in 0..count) { for (j in 0..view.size) { sum += Int64(view[j]) } }
    sum
}

func rejects(view: ByteView, index: Int64): Unit {
    try { let _ = view[index] } catch (_: IndexOutOfBoundsException) { return }
    throw IllegalStateException("out-of-bounds byte access succeeded")
}

func pressure(view: ByteView, expected: Int64): Unit {
    let ready = SyncCounter(1)
    let active = AtomicBool(true)
    let before = getGCCount()
    let job = spawn {
        let ring = Array<Array<Byte>>(8, repeat: Array<Byte>())
        var i: Int64 = 0
        ready.dec()
        while (active.load()) {
            ring[i % ring.size] = Array<Byte>(65536, repeat: Byte(i % 251))
            i++
        }
        i
    }
    ready.waitUntilZero()
    var rounds: Int64 = 0
    try {
        while (rounds < 32 || getGCCount() - before < 3) {
            check(sweep(view, 16) == expected * 16, "byte changed under GC pressure")
            rounds++
        }
    } finally { active.store(false) }
    let allocated = job.get()
    let cycles = getGCCount() - before
    check(allocated >= 8 && cycles >= 3, "no allocation/collection pressure")
    println("[view] rounds=${rounds} pressure-arrays=${allocated} collections=${cycles} checksum-per-sweep=${expected}")
}

main(args: Array<String>): Int64 {
    let raw = Array<Byte>(264, {i => Byte(i % 251)})
    let window = ByteView(raw.slice(3, 258)).slice(2, 251)
    let empty = window.slice(251, 0)
    rejects(empty, 0); rejects(window, -1); rejects(window, 251); rejects(window, Int64.Max)
    raw[5] = 255
    check(window[0] == 255 && window[250] == 4, "array/view offset or alias lost")
    let expected: Int64 = 251 * 250 / 2 + 250
    if (args.size == 1 && args[0] == "pressure") {
        pressure(window, expected)
        println("PASS byte-view-bounds-alias-gc")
        return 0
    }
    check(sweep(window, 64) == expected * 64, "warmup checksum")
    let loops: Int64 = 2048
    let tick = MonoTime.now()
    let sum = sweep(window, loops)
    let nanos = (MonoTime.now() - tick).toNanoseconds()
    check(sum == expected * loops, "timed checksum")
    println("[view] reads=${window.size * loops} ns=${nanos} checksum=${sum}")
    0
}
