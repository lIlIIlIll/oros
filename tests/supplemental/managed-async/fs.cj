package fs_witness

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.fs.{OpenMode, openWith}
import oros.io.*
import oros.path.Path
import oros_linux.*
import std.fs.{File, exists}

func check(ok: Bool, why: String): Unit { if (!ok) { throw IllegalStateException(why) } }

main(args: Array<String>): Int64 {
    let path = Path(args[0])
    let probe = LinuxProbe()
    let engine = linuxEngineWithProbe(EngineLimits(2048, 1, 1), 2, 2048, probe: Some(probe))
    let backend = LinuxFileBackend(engine)
    try {
        let failed = try { openWith(Some(backend), path.join(Path("child")), OpenMode.ReadWrite); false }
            catch (e: IOException) { e.kind == IOErrorKind.Other && e.nativeStatus == 20 && e.transferred == 0 }
        check(failed, "ENOTDIR was not reported")
        let opened = openWith(Some(backend), path, OpenMode.ReadWrite)
        let saturated = try { openWith(Some(backend), path, OpenMode.ReadWrite); false }
            catch (e: IOException) { e.kind == IOErrorKind.Busy && e.transferred == 0 }
        check(saturated, "the successful open did not spend the only binding")
        println("[fs-witness] ENOTDIR(0) then only binding accepted; simultaneous second open=Busy(0)")
        spawnScoped {
            let views = opened.views
            probe.arm(LinuxProbe.AfterIO)
            let operation = views.async.write(ByteView("XYZ"))
            try { probe.waitHit(); probe.injectFailure(5) } finally { probe.release() }
            let accurate = try { operation.await(); false } catch (e: IOException) {
                e.kind == IOErrorKind.Other && e.nativeStatus == 5 && e.transferred == 2
            }
            let bytes = Array<Byte>(3, repeat: 0x3f)
            check(accurate && views.direct.readAt(0, bytes) == 2 && bytes[2] == 0x3f &&
                views.direct.readAt(2, bytes.slice(2, 1)) == 1 && String.fromUtf8(bytes) == "XYA", "failed pwrite prefix/status")
            println("[fs-witness] same write XYZ: Other/5/2; pread XY + original A")
            let n = engine.counter(LinuxEngineEvent.SubmittedClose)
            probe.armManaged(LinuxProbe.AfterAck)
            let closing = views.async.close()
            try {
                probe.waitHit()
                check(!closing.isCompleted && !views.direct.isClosed() &&
                    engine.counter(LinuxEngineEvent.SubmittedClose) == n + 1, "close visible before adapter disposed acknowledged request")
                println("[fs-witness] one close acknowledged; adapter retirement held; handle pending and Closed=false")
                File.writeTo("detach-armed", [0x31])
            } finally { probe.release() }
            while (!exists("detach-held")) { sleep(Duration.millisecond) }
            let stillSpent = try { openWith(Some(backend), path, OpenMode.ReadWrite); false }
                catch (e: IOException) { e.kind == IOErrorKind.Busy && e.transferred == 0 }
            check(stillSpent && !closing.isCompleted && !views.direct.isClosed(), "premature public close or binding reuse during detach")
            File.writeTo("detach-checked", [0x31])
            println("[fs-witness] inside actual LinuxFile.shutdown: close pending, Closed=false, binding still Busy(0)")
            closing.await(); closing.await(); views.direct.close()
            check(closing.isCompleted && views.direct.isClosed() && engine.counter(LinuxEngineEvent.SubmittedClose) == n + 1,
                "one retirement did not publish one close")
            let next = openWith(Some(backend), path, OpenMode.ReadWrite)
            next.views.direct.close()
            println("[fs-witness] released: same close observable twice; repeated facade close no-op; only binding reused")
        }.await()
    } finally { probe.release(); engine.shutdown() }
    println("PASS managed-fs")
    0
}
