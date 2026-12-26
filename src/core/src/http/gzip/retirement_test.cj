package oros.http.gzip

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{DirectReader, DirectResource, IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, SystemClock}
import std.sync.Monitor
import std.unittest.*
import std.unittest.testmacro.*

// A cancellation notification is not evidence that read has retired. Keep the
// source inside read after notification, then report a late compressed byte.
@When[test]
private class JoiningSource <: DirectReader & DirectResource {
    private let gate = Monitor()
    private let domain = SystemClock()
    private var entered = false
    private var notified = false
    private var allowExit = false
    private var exited = false
    private var closes: Int64 = 0
    public prop clock: Clock { get() { domain } }
    func waitEntered(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }
    func waitStop(): Unit { synchronized(gate) { while (!notified) { gate.wait() } } }
    func retire(): Unit { synchronized(gate) { allowExit = true; gate.notifyAll() } }
    func retired(): Bool { synchronized(gate) { exited } }
    func closeCount(): Int64 { synchronized(gate) { closes } }
    public func read(out: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.withStopNotifications(domain, { => synchronized(gate) { notified = true; gate.notifyAll() } }, { =>
            synchronized(gate) {
                entered = true; gate.notifyAll()
                while (!allowExit) { gate.wait() }
                out[0] = 31u8
                exited = true
            }
            1i64
        })
    }
    public func close(options!: IOOptions = IOOptions()): Unit {
        synchronized(gate) {
            if (!exited) { throw IllegalStateException("closed source before read retirement") }
            closes++
        }
    }
    public func abort(): Unit { close() }
    public func isClosed(): Bool { closeCount() != 0 }
}

@When[test]
private class PartialFailureSource <: DirectReader {
    let failure = IOException(IOErrorKind.Faulted, 2, nativeStatus: 91)
    public prop clock: Clock { get() { SystemClock() } }
    public func read(out: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        out[0] = 31u8; out[1] = 139u8
        throw failure
    }
}

@When[test]
private class BrokenGzipSource <: DirectReader & DirectResource {
    let primary = IllegalStateException("read failed")
    let cleanup = IllegalStateException("source close failed")
    var inside: () -> Unit = { => () }
    var reads: Int64 = 0
    var closes: Int64 = 0
    public prop clock: Clock { get() { SystemClock() } }
    public func read(out: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        reads++
        inside()
        throw primary
    }
    public func close(options!: IOOptions = IOOptions()): Unit {
        closes++
        throw cleanup
    }
    public func abort(): Unit { close() }
    public func isClosed(): Bool { closes > 0 }
}

@Test
class GzipRetirementTest {
    @TestCase
    func parentAndLocalStopJoinReadWithoutMisreportingCompressedProgress(): Unit {
        for (local in [false, true]) {
            for (borrowed in [false, true]) {
                let source = JoiningSource()
                let decoder = GzipDecoder(source, leaveOpen: borrowed)
                let parent = CancellationSource()
                let output = [77u8]
                let read = spawnScoped { @AssertThrows[IOException](decoder.read(output, options: IOOptions(token: parent.token))) }
                source.waitEntered()
                let closing = spawnScoped {
                    if (local) { decoder.close(); source.retired() } else { parent.cancel(); true }
                }
                source.waitStop()
                @Expect(source.closeCount(), 0)
                source.retire()
                let error = read.await()
                @Expect(closing.await())
                @Expect(error.kind, if (local) { IOErrorKind.Closed } else { IOErrorKind.Cancelled })
                @Expect(error.transferred, 0)
                @Expect(decoder.encodedBytesRead, 1)
                @Expect(decoder.decodedBytes, 0)
                @Expect(output[0], 77u8)
                decoder.close()
                @Expect(source.closeCount(), if (borrowed) { 0 } else { 1 })
            }
        }
    }

    // Wirestack src/gzip/codec_test.cj (d496a242, Apache-2.0) checks
    // initialization. Oros accepts the budget at the first read, not init.
    @TestCase
    func entryStopWinsOverThrowingOwnedCleanupBeforeAnyPull(): Unit {
        for (cancelled in [false, true]) {
            let source = BrokenGzipSource()
            let decoder = GzipDecoder(source, leaveOpen: false)
            let stop = CancellationSource()
            stop.cancel()
            let options = if (cancelled) { IOOptions(token: stop.token) }
                else { IOOptions(deadline: Some(source.clock.now())) }
            let failure = @AssertThrows[IOException](decoder.read([0u8], options: options))
            @Expect(failure.kind, if (cancelled) { IOErrorKind.Cancelled } else { IOErrorKind.TimedOut })
            @Expect(failure.transferred, 0)
            @Expect(source.reads, 0)
            @Expect(source.isClosed() && decoder.isClosed && !decoder.integrityVerified)
            @Expect(refEq(@AssertThrows[IllegalStateException](decoder.close()), source.cleanup))
            @Expect(source.closes, 1)
        }
    }

    @TestCase
    func explicitCloseRetainsCleanupFailureWithoutReleasingTwice(): Unit {
        let source = BrokenGzipSource()
        let decoder = GzipDecoder(source, leaveOpen: false)
        for (_ in 0..2) {
            @Expect(refEq(@AssertThrows[IllegalStateException](decoder.close()), source.cleanup))
            @Expect(decoder.isClosed && source.isClosed())
            @Expect(source.closes, 1)
        }
    }

    @TestCase
    func primaryReadFailureSurvivesCleanupAndRepeatedCloseReplaysCleanup(): Unit {
        let source = BrokenGzipSource()
        let decoder = GzipDecoder(source, leaveOpen: false)
        @Expect(refEq(@AssertThrows[IllegalStateException](decoder.read([0u8])), source.primary))
        for (_ in 0..2) { @Expect(refEq(@AssertThrows[IllegalStateException](decoder.close()), source.cleanup)) }
        @Expect(source.closes, 1)
    }

    @TestCase
    func failingPullKeepsCompressedPrefixOutOfPlaintextProgress(): Unit {
        let source = PartialFailureSource()
        let decoder = GzipDecoder(source)
        let dest = [77u8]
        let error = @AssertThrows[IOException](decoder.read(dest))
        @Expect(error.transferred, 0)
        @Expect(error.nativeStatus, 91)
        @Expect(refEq(error.causes[0], source.failure))
        @Expect(decoder.encodedBytesRead, 2)
        @Expect(decoder.decodedBytes, 0)
        @Expect(dest[0], 77u8)
    }

    @TestCase
    func reentrantCloseCannotPretendToJoinItsRead(): Unit {
        let source = BrokenGzipSource()
        let decoder = GzipDecoder(source, leaveOpen: false)
        source.inside = { =>
            let _ = @AssertThrows[IllegalStateException](decoder.close())
            @Expect(!decoder.isClosed)
        }
        @Expect(refEq(@AssertThrows[IllegalStateException](decoder.read([0u8])), source.primary))
        @Expect(refEq(@AssertThrows[IllegalStateException](decoder.close()), source.cleanup))
        @Expect(source.closes, 1)
    }
}
