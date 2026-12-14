package oros.io

@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.time.{ClockDomain, MonotonicInstant, SystemClock}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private const OpeningReservation: Int64 = 4096

@When[test]
private class OpeningFixture <: ProviderBinding & AttachedOpeningFile {
    private var host: ?ProviderHost = None
    private let openingFailure: ?IOException
    private let closeFailure: ?IOException
    var opens = 0
    var closes = 0
    var detachments = 0
    var openingBytes = 0
    var readCapacity = 0

    init(openingFailure!: ?IOException = None, closeFailure!: ?IOException = None) {
        this.openingFailure = openingFailure
        this.closeFailure = closeFailure
    }

    public func attach(port: ProviderHost): AttachedProvider {
        host = Some(port)
        this
    }

    public func invokeOpen(admission: Admission, context: CallContext, nativeBytes: Int64): Unit {
        opens++
        openingBytes = nativeBytes
        let candidate = if (let Some(failure) <- openingFailure) { Completion(0, raised: Some(failure)) }
            else { Completion(0, value: 7) }
        let port = host.getOrThrow()
        port.publish(admission, port.decideBeforeDelegation(admission, candidate), true)
    }

    public func invoke(call: AdmittedRequest): Unit {
        let port = host.getOrThrow()
        match (call.request) {
            case OperationRequest.ReadSeq(destination, capacity) =>
                readCapacity = capacity
                let n = if (capacity > 0) {
                    destination[0] = b'x'
                    1
                } else { 0 }
                port.publish(call.admission, port.decideBeforeDelegation(call.admission,
                    Completion(0, transferred: n, value: n)), true)
            case OperationRequest.Close =>
                closes++
                let outcome = if (let Some(failure) <- closeFailure) { Completion(0, raised: Some(failure)) }
                    else { Completion(0) }
                port.publish(call.admission, outcome, true)
            case _ => throw IllegalStateException("opening fixture was offered an unsupported request")
        }
    }

    public func shutdown(): Unit { detachments++ }
}

@When[test]
private func openingCaps(): CapabilitySet {
    CapabilitySet(CapabilitySet.StreamReadOperations, 1, OpeningReservation)
}

@When[test]
@Test
func providerOpeningReturnsOnlyAReadViewAfterExactAdmission(): Unit {
    spawnScoped {
        let engine = ProviderEngine(EngineLimits(OpeningReservation, 1, 1), SystemClock())
        try {
            let adapter = OpeningFixture()
            let staged = engine.bindOpeningFile(adapter, openingCaps())
            @Assert(adapter.opens, 0)
            let (file, length) = staged.open()
            @Assert(length, 7)
            @Assert(adapter.opens, 1)
            @Assert(adapter.openingBytes, OpeningReservation)
            let _ = @AssertThrows[IllegalStateException](staged.open())
            let data = [b'0', b'0']
            @Assert(file.read(data), 1)
            @Assert(adapter.readCapacity, 1)
            @Assert(data, [b'x', b'0'])
            file.close()
            @Assert(adapter.closes, 1)
            @Assert(adapter.detachments, 1)
        } finally { engine.shutdown() }
    }.await()
}

@When[test]
@Test
func refusedProviderOpeningJoinsCloseAndPreservesTheOriginalFailure(): Unit {
    spawnScoped {
        let engine = ProviderEngine(EngineLimits(OpeningReservation, 1, 1), SystemClock())
        try {
            let openingFailure = IOException(IOErrorKind.Other, 0, nativeStatus: 2)
            let closeFailure = IOException(IOErrorKind.Other, 0, nativeStatus: 5)
            let adapter = OpeningFixture(openingFailure: Some(openingFailure), closeFailure: Some(closeFailure))
            let opening = engine.bindOpeningFile(adapter, openingCaps())
            let actual = @AssertThrows[IOException](opening.open())
            @Assert(refEq(actual, openingFailure))
            @Assert(adapter.closes, 1)
            @Assert(adapter.detachments, 1)
            let suppressed = OpeningFixture()
            let staged = engine.bindOpeningFile(suppressed, openingCaps())
            let stop = CancellationSource()
            stop.cancel()
            let cancelled = @AssertThrows[IOException](staged.open(options: IOOptions(token: stop.token)))
            @Assert(cancelled.kind == IOErrorKind.Cancelled && cancelled.transferred == 0)
            @Assert(suppressed.opens, 0)
            @Assert(suppressed.closes, 1)
            @Assert(suppressed.detachments, 1)
        } finally { engine.shutdown() }
    }.await()
}

@When[test]
@Test
func invalidFileOpeningDoesNotClaimThePreparedBinding(): Unit {
    let clock = SystemClock()
    let engine = ProviderEngine(EngineLimits(OpeningReservation, 1, 1), clock)
    try {
        let adapter = OpeningFixture()
        let opening = engine.bindOpeningFile(adapter, openingCaps())
        let _ = @AssertThrows[IllegalStateException](opening.open())
        @Assert(adapter.opens, 0)
        @Assert(adapter.closes, 0)
        spawnScoped {
            let other = MonotonicInstant(clock.now().toMonoTime(), domain: ClockDomain())
            let _ = @AssertThrows[IllegalArgumentException](opening.open(options: IOOptions(deadline: Some(other))))
            @Assert(adapter.opens, 0)
            @Assert(adapter.closes, 0)
            let (file, length) = opening.open()
            @Assert(length, 7)
            file.close()
        }.await()
    } finally { engine.shutdown() }
}

@When[test]
@Test
func admittedRootedOpeningKeepsExactInitialStopPrecedence(): Unit {
    let clock = SystemClock()
    spawnScoped {
        let engine = ProviderEngine(EngineLimits(OpeningReservation, 1, 1), clock)
        try {
            let expired = IOOptions(deadline: Some(clock.now()))
            let waiting = OpeningFixture()
            let timeout = @AssertThrows[IOException](engine.bindOpeningFile(waiting, openingCaps()).open(options: expired))
            @Assert(timeout.kind == IOErrorKind.TimedOut && timeout.transferred == 0)
            @Assert(waiting.opens, 0)
            @Assert(waiting.detachments, 1)
            let stop = CancellationSource()
            stop.cancel()
            let later = OpeningFixture()
            let overlap = IOOptions(token: stop.token, deadline: Some(clock.now()))
            let cancelled = @AssertThrows[IOException](engine.bindOpeningFile(later, openingCaps()).open(options: overlap))
            @Assert(cancelled.kind == IOErrorKind.Cancelled && cancelled.transferred == 0)
            @Assert(later.opens, 0)
            @Assert(later.detachments, 1)
        } finally { engine.shutdown() }
    }.await()
}
