/*
 * R2: a real file driver and a real stream driver on one host.
 *
 * Every case here goes through `LinuxCombined`, so the file request and the
 * stream request draw on the same ordinary credit, the same byte budget and the
 * same binding count. A single-lane engine or a managed stand-in would not
 * share any of those, so it cannot reproduce these outcomes.
 */
package oros_consumer

import oros.concurrent.spawnScoped
import oros.io.*
import oros_linux.{LinuxCombined, LinuxProbe}
import oros.time.Clock

func mixedCapabilities(duplex: Bool): CapabilitySet {
    if (duplex) { CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 8192) }
    else { CapabilitySet(CapabilitySet.StreamReadOperations, 4096, 8192) }
}

/*
 * SR-MIXED-CREDIT: one ordinary credit, two bindings. Whichever side takes it
 * first wins; the other is refused with `Busy(0)` and no dispatch. Releasing the
 * holder admits the second immediately.
 */
func mixedCredit(filePath: String, clock: Clock): Unit {
    let pair = StreamPair()
    /* One ordinary completion, room for both bindings' bytes. */
    let combined = LinuxCombined(EngineLimits(16384, 1, 2), 4096, 8192, clock: clock)
    let file = combined.openFile(filePath)
    let stream = combined.adoptStream(pair.local, mixedCapabilities(true))
    let reader = stream.async.reader.getOrThrow()
    let destination = Array<Byte>(2, repeat: 0)

    /* Take the sole credit on the stream side, then ask the file side. */
    let holding = spawnScoped { reader.read(destination, options: IOOptions()).await() }
    /* Parked in the provider: the file side must be refused, not queued. */
    sleep(Duration.millisecond * 100)
    let refused = spawnScoped {
        try {
            file.direct.length()
            false
        } catch (e: IOException) { e.kind == IOErrorKind.Busy && e.transferred == 0 }
    }.await()
    require(refused, "SR-MIXED-CREDIT: the file side was admitted while the only credit was held")

    require(pair.peerWrite("ab") == 2, "SR-MIXED-CREDIT: peer write failed")
    require(holding.await() == 2, "SR-MIXED-CREDIT: the holding read lost its result")
    /* The credit is back: the same file call now succeeds. */
    require(spawnScoped { file.direct.length() }.await() == 7, "SR-MIXED-CREDIT: the released credit was not reusable")

    spawnScoped { stream.direct.close() }.await()
    pair.closePeer()
    combined.shutdown()
    println("[stream] mixed-credit held=stream refused-file=Busy(0) released=reused")
}

/*
 * SR-MIXED-BIND: the binding count is engine-wide. With one slot, a stream
 * endpoint cannot be committed while a file occupies it, and the refusal must
 * leave the caller still owning a usable endpoint.
 */
func mixedBinding(filePath: String, clock: Clock): Unit {
    let pair = StreamPair()
    let combined = LinuxCombined(EngineLimits(16384, 4, 1), 4096, 8192, clock: clock)
    let file = combined.openFile(filePath)
    require(spawnScoped { file.direct.length() }.await() == 7, "SR-MIXED-BIND: the file binding is not usable")

    let refused = try {
        combined.adoptStream(pair.local, mixedCapabilities(true))
        false
    } catch (e: IOException) { e.kind == IOErrorKind.Busy }
    require(refused, "SR-MIXED-BIND: a second binding was admitted with one slot")
    /*
     * The endpoint is still the caller's: the refused assembly must not have
     * taken it, so a plain write on the peer side still reaches it.
     */
    require(pair.peerWrite("z") == 1, "SR-MIXED-BIND: the refused endpoint was consumed by the failed assembly")
    let probe = Array<Byte>(1, repeat: 0)
    let got = unsafe { read(pair.local, CPointer<UInt8>(handlePointer(probe)), 1) }
    require(got == 1 && probe[0] == 0x7a, "SR-MIXED-BIND: the caller no longer owns the endpoint")

    combined.shutdown()
    pair.closePeer()
    println("[stream] mixed-bind slot-full refused=Busy caller-still-owns-endpoint")
}

/* Raw array pointer for the ownership check above. */
func handlePointer(buffer: Array<Byte>): CPointer<UInt8> {
    unsafe { CPointer<UInt8>(acquireArrayRawData(buffer).pointer) }
}

/*
 * SR-MIXED-EXIT: the shared host stopping does not by itself mean the combined
 * engine exited. Both drivers hold an in-flight request, both shutdown calls
 * race, and both must return only after both native sides confirmed their exit.
 */
func mixedExit(filePath: String, clock: Clock): Unit {
    let pair = StreamPair()
    let combined = LinuxCombined(EngineLimits(16384, 2, 2), 4096, 8192, clock: clock)
    let file = combined.openFile(filePath)
    let stream = combined.adoptStream(pair.local, mixedCapabilities(true))
    let reader = stream.async.reader.getOrThrow()

    /* Both sides have work in flight when the close starts. */
    let streaming = spawnScoped { reader.read(Array<Byte>(2, repeat: 0), options: IOOptions()).await() }
    sleep(Duration.millisecond * 50)
    require(!combined.isStopped, "SR-MIXED-EXIT: reported stopped before any shutdown")

    let first = spawn { combined.shutdown() }
    let second = spawn { combined.shutdown() }
    first.get()
    second.get()
    require(combined.isStopped, "SR-MIXED-EXIT: a shutdown returned without both sides exiting")
    /* The in-flight read was retired, not abandoned: it reports Closed. */
    let outcome = try {
        streaming.await()
        Int64(0)
    } catch (e: IOException) { Int64(e.kind) }
    require(outcome == Int64(IOErrorKind.Closed), "SR-MIXED-EXIT: the in-flight stream read was not retired as Closed")

    pair.closePeer()
    println("[stream] mixed-exit concurrent-shutdown both-joined inflight=Closed")
}

/*
 * SR-CLOSE-RESERVE: actual Linux file and stream bindings share the combined
 * host. Refuse future completion storage after assembly, prove the refusal on
 * a fresh request, then require shutdown to close and join without another
 * reservation.
 */
func mixedShutdownStorageRefusal(filePath: String, clock: Clock): Unit {
    let pair = StreamPair()
    let probe = LinuxProbe()
    let combined = LinuxCombined(EngineLimits(16384, 4, 2), 4096, 8192, clock: clock, probe: Some(probe))
    let file = combined.openFile(filePath)
    let stream = combined.adoptStream(pair.local, mixedCapabilities(true))
    let beforeRefusal = probe.completionAllocationChecks
    let denied = IllegalStateException("combined shutdown completion storage refusal")
    probe.refuseFutureCompletionAllocations(denied)
    let empty = Array<Byte>(0, repeat: 0)
    let refusalObserved = spawnScoped {
        try {
            file.async.read(empty)
            false
        } catch (error: IllegalStateException) {
            refEq(error, denied)
        }
    }.await()
    let afterRefusal = probe.completionAllocationChecks

    combined.shutdown()
    combined.shutdown()

    let afterShutdown = probe.completionAllocationChecks
    let fileClosed = file.direct.isClosed()
    let streamClosed = stream.direct.isClosed()
    let stopped = combined.isStopped
    pair.closePeer()
    println("[stream] mixed-shutdown-storage-refusal refusal=${refusalObserved} prepare-before=${beforeRefusal} prepare-after-refusal=${afterRefusal} prepare-after-shutdown=${afterShutdown} file-closed=${fileClosed} stream-closed=${streamClosed} stopped=${stopped}")
    require(beforeRefusal > 0 && refusalObserved && afterRefusal > beforeRefusal &&
        afterShutdown == afterRefusal && fileClosed && streamClosed && stopped,
        "SR-CLOSE-RESERVE: real mixed LinuxCombined shutdown allocated completion storage or failed to close and join")
}

func runMixedScenarios(scenario: String, filePath: String, clock: Clock): Bool {
    match (scenario) {
        case "stream-mixed-credit" =>
            mixedCredit(filePath, clock)
            true
        case "stream-mixed-bind" =>
            mixedBinding(filePath, clock)
            true
        case "stream-mixed-exit" =>
            mixedExit(filePath, clock)
            true
        case "stream-mixed-shutdown-storage-refusal" =>
            mixedShutdownStorageRefusal(filePath, clock)
            true
        case _ => false
    }
}
