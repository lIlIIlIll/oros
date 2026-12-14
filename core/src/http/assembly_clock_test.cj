package oros.http

@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.net.{NetworkTimeoutPolicy, Resolver, TcpConnection, TcpDialer, connectResolved}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, WakeToken}
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.unittest.testmacro.*

@When[test]
private class SampledClock <: Clock {
    let underlying = ManualClock()
    var samples: Int64 = 0
    public func now(): MonotonicInstant { samples++; underlying.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("Budget derivation must not install alarms")
    }
}

@When[test]
private class RecordingEndpoint <: Resolver & TcpDialer {
    let timer: SampledClock
    var resolutions: Int64 = 0
    var attempts: Int64 = 0
    var optionsSeen: IOOptions = IOOptions()
    init(timer: SampledClock) { this.timer = timer }
    public prop clock: Clock { get() { timer } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        resolutions++
        optionsSeen = options
        [IPSocketAddress("192.0.2.12", port)]
    }
    public func connect(address: IPSocketAddress, options!: IOOptions): TcpConnection {
        attempts++
        optionsSeen = options
        throw IOException(IOErrorKind.Other, 0)
    }
}

@When[test]
@Test
func assemblyValidatesItsOwnDomainBeforeResolverSideEffects(): Unit {
    let caller = SampledClock()
    let other = SampledClock()
    let dns = RecordingEndpoint(other)
    let tcp = RecordingEndpoint(caller)
    let origin = HttpOrigin.parse("http://budget.example.test/")
    let assembly = HttpCleartextAssembly(tcp, resolver: Some<Resolver>(dns))
    let _ = @AssertThrows[IllegalArgumentException](assembly.assemble(origin,
        options: IOOptions(deadline: Some(other.now() + Duration.hour))))
    @Expect(dns.resolutions == 0 && tcp.attempts == 0)
    let _ = @AssertThrows[IllegalArgumentException](assembly.assemble(origin,
        options: IOOptions(deadline: Some(caller.now() + Duration.hour))))
    @Expect(dns.resolutions == 0 && tcp.attempts == 0)
}

@When[test]
@Test
func uncappedStagesConsultClocksOnlyForAnExistingDeadline(): Unit {
    let clock = SampledClock()
    let dns = RecordingEndpoint(clock)
    let tcp = RecordingEndpoint(clock)
    let origin = HttpOrigin.parse("http://budget.example.test/")
    let assembly = HttpCleartextAssembly(tcp, resolver: Some<Resolver>(dns))
    let _ = @AssertThrows[IOException](assembly.assemble(origin))
    @Expect(clock.samples, 0)
    @Expect(dns.resolutions == 1 && tcp.attempts == 1)
    @Expect(dns.optionsSeen.deadline.isNone() && tcp.optionsSeen.deadline.isNone())
    let deadline = Some(clock.underlying.now() + Duration.hour)
    let _ = @AssertThrows[IOException](assembly.assemble(origin, options: IOOptions(deadline: deadline)))
    @Expect(clock.samples > 0)
    @Expect(dns.optionsSeen.deadline == deadline && tcp.optionsSeen.deadline == deadline)
    @Expect(dns.resolutions == 2 && tcp.attempts == 2)
}

@When[test]
@Test
func independentStageCapsFollowTheirOwnClocks(): Unit {
    let dns = RecordingEndpoint(SampledClock())
    let tcp = RecordingEndpoint(SampledClock())
    let policy = NetworkTimeoutPolicy(dns: Some(Duration.second), tcpConnect: Some(2 * Duration.second))
    let assembly = HttpCleartextAssembly(tcp, policy, resolver: Some<Resolver>(dns))
    let _ = @AssertThrows[IOException](assembly.assemble(HttpOrigin.parse("http://budget.example.test/")))
    @Expect(dns.resolutions == 1 && tcp.attempts == 1)
    @Expect(dns.optionsSeen.deadline.getOrThrow() == dns.timer.underlying.now() + Duration.second)
    @Expect(tcp.optionsSeen.deadline.getOrThrow() == tcp.timer.underlying.now() + 2 * Duration.second)
}

@When[test]
private class UntouchedDialer <: TcpDialer {
    public prop clock: Clock { get() { throw IllegalStateException("Empty plan sampled an unused clock") } }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        throw IllegalStateException("Empty plan dialed")
    }
}

@When[test]
@Test
func emptyPlanReturnsBeforeTouchingDialer(): Unit {
    let error = @AssertThrows[IOException](connectResolved(UntouchedDialer(), []))
    @Expect(error.kind == IOErrorKind.Other && error.transferred == 0)
}
