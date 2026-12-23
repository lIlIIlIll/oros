/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport/lifecycle_test.cj. The adapter reports a real host
 * completion; it cannot change a stream's state directly. */
package oros.io

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.time.{ClockDomain, MonotonicInstant, SystemClock}
import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*

private class TerminalFacet <: ProviderBinding & AttachedTcpStreamOptions & AttachedTcpReadShutdown & RequestAuthority {
    private var attached: ?ProviderHost = None
    let closing = TerminalDetachTestWindow()
    let closes = AtomicInt64(0)
    let shutdowns = AtomicInt64(0)
    let calls = AtomicInt64(0)
    TerminalFacet(private let result: Completion) {}

    public func attach(host: ProviderHost): AttachedProvider {
        if (attached.isSome()) { throw IllegalStateException("Already attached") }
        attached = Some(host)
        this
    }
    public func install(initialStop: ?IOErrorKind): Unit {
        if (initialStop.isSome()) { throw IllegalStateException("Stopped before the read shutdown") }
    }
    public func offerStop(_: IOErrorKind): Bool { false }
    public func invokeShutdownRead(admission: Admission, _: CallContext, _: Int64): Unit {
        let host = attached.getOrThrow()
        let control = (host as ProviderTcpReadShutdown).getOrThrow()
        calls.fetchAdd(1)
        host.delegate(admission, this)
        control.publishReadShutdown(admission, Completion(0), TcpReadShutdownOutcome.Succeeded)
        host.authorityRetired(admission)
    }
    public func invoke(request: AdmittedRequest): Unit {
        let host = attached.getOrThrow()
        match (request.request) {
            case Close =>
                closes.fetchAdd(1)
                host.publish(request.admission, result, true)
            case ShutdownWrite =>
                calls.fetchAdd(1)
                host.publish(request.admission, Completion(0), true)
            case _ => throw IllegalStateException("Data reached the adapter after refusal")
        }
    }
    public func invokeTcpOptionQuery(_: AdmittedRequest, _: ProviderTcpOption): Unit {
        throw IllegalStateException("Unexpected option query")
    }
    public func invokeTcpOptionBatch(_: AdmittedRequest, _: Array<ProviderTcpSetting>): Unit {
        throw IllegalStateException("Unexpected option change")
    }
    public func shutdown(): Unit { closing.hold(); shutdowns.fetchAdd(1); () }
}

private enum InitialLane { | Both | ReadEnded | WriteEnded }

private func prepareLane(stream: StreamViews, lane: InitialLane, binding: TerminalFacet): Unit {
    let control = tcpReadShutdownControl(stream).getOrThrow()
    let writer = stream.direct.writer.getOrThrow()
    let foreignDue = MonotonicInstant(SystemClock().now().toMonoTime(), domain: ClockDomain())
    let wrong = IOOptions(deadline: Some(foreignDue))
    let _ = @AssertThrows[IllegalArgumentException](control.shutdownRead(options: wrong))
    let _ = @AssertThrows[IllegalArgumentException](writer.shutdownWrite(options: wrong))
    let _ = @AssertThrows[IllegalArgumentException](stream.async.close(options: wrong))
    @Expect(binding.calls.load() == 0 && binding.closes.load() == 0 && !stream.direct.isClosed())
    match (lane) {
        case ReadEnded =>
            control.shutdownRead()
            control.shutdownRead()
            let error = @AssertThrows[IOException](stream.direct.reader.getOrThrow().read([0u8], options: IOOptions()))
            @Expect(error.kind == IOErrorKind.Closed && error.transferred == 0 && binding.calls.load() == 1)
        case WriteEnded =>
            writer.shutdownWrite(options: IOOptions())
            writer.shutdownWrite(options: IOOptions())
            let error = @AssertThrows[IOException](writer.write(ByteView("x"), options: IOOptions()))
            @Expect(error.kind == IOErrorKind.Closed && error.transferred == 0 && binding.calls.load() == 1)
        case Both => @Expect(binding.calls.load(), 0)
    }
}

private func observeTerminal(stream: StreamViews, binding: TerminalFacet, failed: Bool): Unit {
    let first = if (failed) { stream.async.close() } else { stream.async.abort() }
    let follower = try {
        @Assert(binding.closing.waitForDetachWithin(5 * Duration.second))
        let joining = stream.async.close()
        @Expect(!first.isCompleted && !joining.isCompleted && !stream.direct.isClosed())
        let read = @AssertThrows[IOException](stream.direct.reader.getOrThrow().read([0u8], options: IOOptions()))
        let write = @AssertThrows[IOException](stream.direct.writer.getOrThrow().write(ByteView("x"), options: IOOptions()))
        @Expect(read.kind == IOErrorKind.Closed && write.kind == IOErrorKind.Closed)
        @Expect(binding.closes.load() == 1 && binding.shutdowns.load() == 0)
        joining
    } finally { binding.closing.release() }
    if (failed) {
        let failure = @AssertThrows[IOException](first.await())
        @Expect(failure.kind == IOErrorKind.Faulted && failure.nativeStatus == 5 && failure.transferred == 0)
        @Expect(refEq(@AssertThrows[IOException](follower.await()), failure))
        stream.direct.abort()
        @Expect(refEq(@AssertThrows[IOException](first.await()), failure))
    } else {
        first.await()
        follower.await()
    }
    stream.direct.close()
    stream.direct.abort()
    @Expect(stream.direct.isClosed() && binding.closes.load() == 1 && binding.shutdowns.load() == 1)
}

@Test
func openAndHalfClosedStreamsHaveOneStableTerminalReceipt(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), SystemClock())
    try {
        for (lane in [InitialLane.Both, InitialLane.ReadEnded, InitialLane.WriteEnded]) {
            for (failed in [true, false]) {
                let result = if (failed) { Completion.forIOFailure(IOErrorKind.Faulted.statusCode, 0, nativeStatus: 5) }
                    else { Completion(0) }
                let binding = TerminalFacet(result)
                let stream = engine.bindTcpStream(binding, terminalSequenceCapabilities())
                try {
                    spawnScoped {
                        prepareLane(stream, lane, binding)
                        observeTerminal(stream, binding, failed)
                    }.await()
                    @Expect(engine.boundControlSlotsForTest(), 0)
                } finally { binding.closing.release() }
            }
        }
    } finally { engine.shutdown() }
}
