package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.*
import oros.time.Clock

/* A provider may have a raw code that is not an Oros class. Materialization must
 * preserve both numbers when the record also has an independent native status. */
func typedStreamFailure(clock: Clock): Unit {
    let success = Some((0i32, 0i32, 0i64))
    let failure = Some((-1i32, 0i32, 0i64))
    for (slot in 0..5) {
        let rejected = try {
            match (slot) {
                case 0 => Completion.forIOFailure(0, 0)
                case 1 => Completion.forIOFailure(-1, 0, later1: success)
                case 2 => Completion.forIOFailure(-1, 0, later1: failure, later2: success)
                case 3 => Completion.forIOFailure(-1, 0, later1: failure, later2: failure, later3: success)
                case _ => Completion.forIOFailure(-1, -1)
            }
            false
        } catch (_: IllegalArgumentException) { true }
        require(rejected, "Accepted invalid failure field ${slot}")
    }
    let one = Completion.forIOFailure(-1, 0, later1: failure)
    let (code, native, amount) = one.laterCause(0)
    require(one.laterCauseCount == 1 && code == -1 && native == 0 && amount == 0,
        "Failed to expose exactly the recorded prefix")
    for (index in [-1i64, 1i64, 2i64, Int64.Max]) {
        let rejected = try { one.laterCause(index); false } catch (_: IndexOutOfBoundsException) { true }
        require(rejected, "Exposed an unrecorded I/O cause")
    }
    let engine = ProviderEngine(EngineLimits(8192, 1, 1), clock)
    let binding = HostTraceBinding(Latch(), { host, request =>
        let record = match (request.request) {
            case WriteSeq(bytes) =>
                if (bytes.size == 1) { Completion.forIOFailure(Int32.Min, 0, nativeStatus: 72) }
                else { Completion.forIOFailure(-77, 2, nativeStatus: 71,
                    later1: Some((-88i32, 5i32, 1i64)), later2: Some((-7i32, 0i32, 0i64))) }
            case Close => Completion(0)
            case _ => throw IllegalStateException("Unexpected stream request")
        }
        host.publish(request.admission, record, true)
    })
    try {
        let stream = engine.bindStream(binding, streamCapabilities(CapabilitySet.StreamWriteOperations))
        spawnScoped {
            let op = stream.async.writer.getOrThrow().write(ByteView("abc"), options: IOOptions())
            let observe = { =>
                try { op.await(); throw IllegalStateException("Unknown status became a successful write") }
                catch (error: IOException) { error }
            }
            let top = observe()
            require(refEq(top, observe()) && top.kind == IOErrorKind.Other && top.transferred == 2 &&
                top.nativeStatus == 71 && top.message.contains("I/O status -77"), "Lost first failure or raw status")
            let causes = top.causes
            require(causes.size == 2, "Lost ordered provider causes")
            let first = (causes[0] as IOException).getOrThrow()
            let second = (causes[1] as IOException).getOrThrow()
            require(first.kind == IOErrorKind.Other && first.transferred == 1 && first.nativeStatus == 5 &&
                first.message.contains("I/O status -88") && second.kind == IOErrorKind.WriteZero &&
                second.nativeStatus == 0 && second.transferred == 0, "Reclassified or flattened provider causes")
            println("[stream] typed-errors raw=-77 native=71 transferred=2 causes=-88:5:1,-7:0:0 awaits=2")
            let minimum = try {
                stream.async.writer.getOrThrow().write(ByteView("x"), options: IOOptions()).await()
                throw IllegalStateException("Minimum raw status became successful")
            } catch (error: IOException) { error }
            require(minimum.kind == IOErrorKind.Other && minimum.transferred == 0 &&
                minimum.nativeStatus == 72 && minimum.message.contains("I/O status ${Int32.Min}"),
                "Provider status collided with the private seek range failure")
            println("[stream] typed-boundary rejected=zero:primary,later1,later2,later3;negative-progress raw=Int32.Min:Other native=72")
        }.await()
    } finally { engine.shutdown() }
}
