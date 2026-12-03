/*
 * `oros.fs` end-to-end obligations that need a real backend.
 *
 * These run against `LinuxFileBackend`, which is the one qualified provider.
 * The pure surface (`FS-ABSENT`, mode refusal, `FS-PURE`) is covered by
 * `examples/fs` and needs no provider; see E-P1-022.
 */
package oros_consumer

import oros.concurrent.spawnScoped
import oros.fs.{OpenMode, openWith}
import oros.bytes.ByteView
import oros.io.{IOErrorKind, IOException}
import oros.path.Path
import oros_linux.{LinuxEngine, LinuxEngineEvent, LinuxEngineMetric, LinuxFileBackend, LinuxProbe}

/*
 * FS-OPEN success half: the declared mode opens an existing file and the
 * resource starts at position 0 with the file's real length.
 */
func fsOpen(engine: LinuxEngine, path: String): Unit {
    let backend = LinuxFileBackend(engine)
    /*
     * The library enforces only what the backend declares, so a backend that
     * overstates its modes is not caught by `openWith`. This assertion pins the
     * Linux declaration to what its native open actually does
     * (`O_RDWR | O_CLOEXEC`, no read-only narrowing), so claiming a mode it
     * cannot honour fails here rather than silently opening read-write.
     */
    require(backend.supportedModes.size == 1, "FS-OPEN: the Linux backend overstated its modes")
    let declared = match (backend.supportedModes[0]) {
        case ReadWrite => true
        case _ => false
    }
    require(declared, "FS-OPEN: the Linux backend declares a mode its native open does not honour")
    let undeclared = try {
        openWith(Some(backend), Path(path), OpenMode.ReadOnly)
        false
    } catch (_: IllegalArgumentException) { true }
    require(undeclared, "FS-OPEN: a mode the backend cannot honour was accepted")

    let nativeFailure = try {
        openWith(Some(backend), Path(path + "/child"), OpenMode.ReadWrite)
        false
    } catch (e: IOException) {
        e.kind == IOErrorKind.Other && e.nativeStatus == 20 && e.transferred == 0 // Linux ENOTDIR.
    }
    require(nativeFailure, "FS-OPEN: a failed native open lost its errno or reported progress")
    let rejectedNul = try {
        engine.openExisting(path + "\u{0}/child")
        false
    } catch (_: IllegalArgumentException) { true }
    require(rejectedNul, "FS-OPEN: a path containing NUL opened a different file")

    let opened = openWith(Some(LinuxFileBackend(engine)), Path(path), OpenMode.ReadWrite)
    let length = spawnScoped { opened.views.direct.length() }.await()
    let position = spawnScoped { opened.views.direct.position() }.await()
    require(length == 7, "FS-OPEN: opened the wrong file")
    require(position == 0, "FS-OPEN: a fresh open did not start at zero")
    require(opened.path.toString() == path, "FS-OPEN: the resource lost the requested spelling")
    spawnScoped { opened.views.direct.close() }.await()
    require(opened.views.direct.isClosed(), "FS-OPEN: close did not take effect")
    println("[fs] open mode=readwrite length=${length} position=0 spelling-preserved")
}

/*
 * FS-SHARE: the Async and Direct views of one resource are two facades on one
 * shared state and one logical cursor.
 *
 * Three properties, each with its own window:
 *   1. a sequential read through one facade advances the cursor seen by the
 *      other facade;
 *   2. a positioned read does not move that shared cursor;
 *   3. a second request in the *same* direction while one is in flight is
 *      refused with `Busy(0)` rather than queued — `ReadSeq` and `ReadAt` both
 *      belong to `Direction.Read`, so they share one slot by design.
 */
func fsShare(engine: LinuxEngine, path: String, probe: LinuxProbe): Unit {
    let opened = openWith(Some(LinuxFileBackend(engine)), Path(path), OpenMode.ReadWrite)
    let file = opened.views
    let head = Array<Byte>(2, repeat: 0)
    let middle = Array<Byte>(2, repeat: 0)
    require(spawnScoped { file.async.read(head).await() }.await() == 2, "FS-SHARE: async read returned wrong count")
    require(head[0] == 0x41 && head[1] == 0x41, "FS-SHARE: async read returned wrong bytes")
    /* Same resource, other facade: it must continue from the shared cursor. */
    require(spawnScoped { file.direct.read(middle) }.await() == 2, "FS-SHARE: direct read returned wrong count")
    require(middle[0] == 0x41 && middle[1] == 0x41, "FS-SHARE: direct read did not share the cursor")
    let afterSequential = spawnScoped { file.direct.position() }.await()
    require(afterSequential == 4, "FS-SHARE: the two facades did not share one cursor")
    /* A positioned read is explicitly not a cursor movement. */
    let at = Array<Byte>(2, repeat: 0)
    require(spawnScoped { file.direct.readAt(0, at) }.await() == 2 && at[0] == 0x41 && at[1] == 0x41,
        "FS-SHARE: positioned read returned wrong bytes")
    let afterPositioned = spawnScoped { file.direct.position() }.await()
    require(afterPositioned == 4, "FS-SHARE: a positioned read moved the shared cursor")

    /*
     * Same-direction exclusion: park one read inside the provider, then ask the
     * other facade for the same direction. Refusal must be Busy(0), not a
     * queued request and not a wrong-kind error.
     */
    probe.arm(LinuxProbe.BeforeClaim)
    let parked = spawnScoped { file.async.read(Array<Byte>(2, repeat: 0)).await() }
    probe.waitHit()
    let refused = spawnScoped {
        try {
            file.direct.read(Array<Byte>(2, repeat: 0))
            false
        } catch (e: IOException) {
            e.kind == IOErrorKind.Busy && e.transferred == 0
        }
    }.await()
    probe.release()
    require(parked.await() == 2, "FS-SHARE: the parked read lost its result")
    require(refused, "FS-SHARE: a same-direction second request was not refused as Busy(0)")
    spawnScoped { file.direct.close() }.await()
    println("[fs] share cursor=4 positioned=no-move same-direction=Busy(0)")
}

/*
 * FS-PROGRESS: the transferred amount on a failed operation is the provider's
 * real prefix, not zero and not the requested length.
 *
 * The fault is a terminal write error injected after a real `pwrite` accepted
 * two bytes, which is the same shape `failure-progress` asserts at the io层.
 */
func fsProgress(engine: LinuxEngine, path: String, probe: LinuxProbe): Unit {
    let opened = openWith(Some(LinuxFileBackend(engine)), Path(path), OpenMode.ReadWrite)
    let file = opened.views
    let body: Array<Byte> = [0x58, 0x59, 0x5a]
    probe.arm(LinuxProbe.AfterIO)
    let writing = spawnScoped {
        try {
            file.async.write(ByteView(body)).await()
            Int64(-1)
        } catch (e: IOException) { e.transferred }
    }
    probe.waitHit()
    try { probe.injectFailure(5) } finally { probe.release() }
    let seen = writing.await()
    require(seen == 2, "FS-PROGRESS: failure progress was not the real 2-byte prefix")
    spawnScoped { file.direct.close() }.await()
    println("[fs] progress failed-transfer=${seen} requested=3")
}

/*
 * FS-CLOSE: closing is idempotent, releases once, and a later operation sees
 * Closed rather than hanging or resurrecting the resource.
 */
func fsClose(engine: LinuxEngine, path: String): Unit {
    let opened = openWith(Some(LinuxFileBackend(engine)), Path(path), OpenMode.ReadWrite)
    let file = opened.views
    let priorCloses = engine.counter(LinuxEngineEvent.SubmittedClose)
    spawnScoped { file.direct.close() }.await()
    require(file.direct.isClosed(), "FS-CLOSE: close did not take effect")
    /* Second close is a no-op, not an error and not a second release. */
    spawnScoped { file.direct.close() }.await()
    spawnScoped { file.async.close().await() }.await()
    require(file.direct.isClosed(), "FS-CLOSE: repeated close changed state")
    let refused = spawnScoped {
        try {
            file.direct.read(Array<Byte>(1, repeat: 0))
            false
        } catch (e: IOException) {
            e.kind == IOErrorKind.Closed && e.transferred == 0
        }
    }.await()
    require(refused, "FS-CLOSE: a closed resource did not report Closed(0)")
    let finalCloses = engine.counter(LinuxEngineEvent.SubmittedClose)
    require(finalCloses == priorCloses + 1, "FS-CLOSE: repeated close issued a second native release")
    engine.shutdown()
    require(engine.metric(LinuxEngineMetric.Joined) == 1 &&
        engine.metric(LinuxEngineMetric.RetainedBytes) == 0 &&
        engine.counter(LinuxEngineEvent.SubmittedClose) == finalCloses,
        "FS-CLOSE: retired engine did not preserve its final native counters")
    println("[fs] close once release-once repeat=noop later=Closed(0)")
}

func runFsScenarios(scenario: String, engine: LinuxEngine, probe: LinuxProbe, a: String, b: String): Bool {
    match (scenario) {
        case "fs-open" =>
            fsOpen(engine, a)
            true
        case "fs-share" =>
            fsShare(engine, a, probe)
            true
        case "fs-progress" =>
            fsProgress(engine, a, probe)
            true
        case "fs-close" =>
            fsClose(engine, a)
            true
        case _ => false
    }
}
