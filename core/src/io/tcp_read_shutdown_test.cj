package oros.io

@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ReceiveBinding <: ProviderBinding & AttachedTcpStreamOptions & AttachedTcpReadShutdown & RequestAuthority {
    var port: ?ProviderHost = None
    var calls: Int64 = 0
    var beforeReturn: () -> Unit = { => () }
    let rejected = IllegalStateException("pre-delegation refusal")
    let stop = CancellationSource()
    var cancelAfterClaim = true

    public func attach(host: ProviderHost): AttachedProvider { port = Some(host); this }
    public func install(initialStop: ?IOErrorKind): Unit {}
    public func offerStop(kind: IOErrorKind): Bool { true }
    public func invokeShutdownRead(admission: Admission, context: CallContext, nativeBytes: Int64): Unit {
        let host = port.getOrThrow()
        let result = (host as ProviderTcpReadShutdown).getOrThrow()
        calls++
        if (nativeBytes != 4) { throw IllegalStateException("Wrong read reservation") }
        if (calls == 1) { throw rejected }
        host.delegate(admission, this)
        if (calls == 2) {
            result.publishReadShutdown(admission, Completion(5), TcpReadShutdownOutcome.Failed(5))
        } else {
            if (cancelAfterClaim) { stop.cancel() }
            let status = if (cancelAfterClaim) { IOErrorKind.Cancelled.statusCode } else { 0i32 }
            result.publishReadShutdown(admission, Completion(status), TcpReadShutdownOutcome.Succeeded)
        }
        try { beforeReturn() } finally { host.authorityRetired(admission) }
    }
    public func invoke(admitted: AdmittedRequest): Unit {
        port.getOrThrow().publish(admitted.admission, Completion(0), true)
    }
    public func invokeTcpOptionQuery(admitted: AdmittedRequest, option: ProviderTcpOption): Unit { invoke(admitted) }
    public func invokeTcpOptionBatch(admitted: AdmittedRequest, settings: Array<ProviderTcpSetting>): Unit { invoke(admitted) }
    public func shutdown(): Unit {}
}

@When[test]
@Test
func receiveShutdownRequiresMatchingExecutionEvidence(): Unit {
    let completed = TcpReadShutdownOutcome.Succeeded
    let failed = TcpReadShutdownOutcome.Failed(5)
    @Expect(!validShutdownOutcome(completed, Completion(5), true))
    @Expect(!validShutdownOutcome(completed, Completion(0), false))
    @Expect(!validShutdownOutcome(failed, Completion(9), true))
    let stopped = IOErrorKind.Cancelled.statusCode
    @Expect(!validShutdownOutcome(failed, Completion(stopped), true))
    let recorded = Completion.forIOFailure(stopped, 0, later1: Some((IOErrorKind.Other.statusCode, 5i32, 0i64)))
    @Expect(validShutdownOutcome(failed, recorded, true))
    @Expect(!validShutdownOutcome(TcpReadShutdownOutcome.Failed(9), recorded, true))
}

@When[test]
@Test
func tcpReadShutdownCommitsOnlyAtAuthorityReturn(): Unit {
    let engine = ProviderEngine(EngineLimits(4, 1, 2), SystemClock())
    let binding = ReceiveBinding()
    let caps = CapabilitySet(CapabilitySet.StreamDuplexOperations, 4, 9)
    try {
        let ordinary = engine.bindStream(ReceiveBinding(), caps)
        @Expect(tcpReadShutdownControl(ordinary).isNone())
        let views = engine.bindTcpStream(binding, caps)
        let control = tcpReadShutdownControl(views).getOrThrow()
        spawnScoped {
            let reader = views.async.reader.getOrThrow()
            let failure = IllegalStateException("preparation")
            engine.failNextPreparedContextForTest(failure)
            let preserved = try { control.shutdownRead(); false } catch (e: Exception) { refEq(e, failure) }
            @Expect(preserved)
            let original = try { control.shutdownRead(); false } catch (e: Exception) { refEq(e, binding.rejected) }
            @Expect(original)
            let failed = try { control.shutdownRead(); false } catch (e: IOException) { e.nativeStatus == 5 }
            @Expect(failed)
            @Expect(reader.read([1u8], options: IOOptions()).await() == 0)
            let held = [false]
            binding.beforeReturn = { =>
                let empty = reader.read([], options: IOOptions()).await()
                let busy = try { reader.read([1u8], options: IOOptions()).await(); false }
                    catch (e: IOException) { e.kind == IOErrorKind.Busy }
                held[0] = empty == 0 && busy
            }
            let stopped = IOOptions(token: binding.stop.token)
            let cancelled = try { control.shutdownRead(options: stopped); false }
                catch (e: IOException) { e.kind == IOErrorKind.Cancelled && e.transferred == 0 }
            @Expect(cancelled && held[0])
            tcpReadShutdownControl(views).getOrThrow().shutdownRead(options: stopped)
            @Expect(binding.calls == 3)
            let closed = try { reader.read([], options: IOOptions()).await(); false }
                catch (e: IOException) { e.kind == IOErrorKind.Closed }
            @Expect(closed && !views.direct.isClosed())
            views.direct.close()
            ordinary.direct.close()
        }.await()
    } finally { engine.shutdown() }
}

@When[test]
private class ReceiveClock <: Clock & WakeToken {
    private let source = SystemClock()
    let registration = IllegalStateException("deadline registration")
    let cleanup = IllegalStateException("deadline cancellation")
    var refuse = true
    private var installed: ?WakeToken = None

    public func now(): MonotonicInstant { source.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        if (refuse) { throw registration }
        installed = Some(source.scheduleWake(at, onDue))
        this
    }
    public func cancelWake(): Unit {
        installed.getOrThrow().cancelWake()
        throw cleanup
    }
}

@When[test]
@Test
func tcpReadShutdownSeparatesRegistrationAndCleanupFailures(): Unit {
    let clock = ReceiveClock()
    let engine = ProviderEngine(EngineLimits(4, 1, 1), clock)
    let binding = ReceiveBinding()
    binding.calls = 2
    binding.cancelAfterClaim = false
    try {
        let views = engine.bindTcpStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 4, 8))
        let control = tcpReadShutdownControl(views).getOrThrow()
        spawnScoped {
            let options = IOOptions(deadline: Some(clock.now() + Duration.second * 60))
            let refused = try { control.shutdownRead(options: options); false }
                catch (e: Exception) { refEq(e, clock.registration) }
            @Expect(refused && binding.calls == 2)
            clock.refuse = false
            let cleaned = try { control.shutdownRead(options: options); false }
                catch (e: Exception) { refEq(e, clock.cleanup) }
            @Expect(cleaned)
            let closed = try { views.direct.reader.getOrThrow().read([0u8], options: IOOptions()); false }
                catch (e: IOException) { e.kind == IOErrorKind.Closed }
            @Expect(closed)
            control.shutdownRead(options: options)
            @Expect(binding.calls == 3)
            views.direct.abort()
        }.await()
    } finally { engine.shutdown() }
}
