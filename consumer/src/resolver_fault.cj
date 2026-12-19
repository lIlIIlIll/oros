package oros_consumer

import oros.concurrent.spawnScoped
import oros.io.{IOException, IOErrorKind, IOOptions}
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros_linux.net.resolver.{LinuxSystemResolver, refuseResolverDecisionForQualification}
import std.net.IPSocketAddress

foreign {
    func ol_resolver_test_break_next_hint(): Unit
    func ol_resolver_test_lookup_calls(): Int64
    func ol_resolver_test_completed_destroys(): Int64
}

private func resolverShutdownFailure(resolver: LinuxSystemResolver): IOException {
    try { resolver.shutdown() } catch (failure: IOException) { return failure }
    throw IllegalStateException("shutdown lost its notifier failure")
}

private class ResolverStagingClock <: Clock {
    let base = ManualClock()
    let registered = Latch()
    let proceed = Latch()
    var onSample: () -> Unit = { => () }
    public func now(): MonotonicInstant { onSample(); base.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = base.scheduleWake(at, onDue)
        registered.open()
        proceed.wait()
        alarm
    }
}

private func expiredDuringStaging(): Unit {
    let clock = ResolverStagingClock()
    let engine = LinuxSystemResolver(requestCapacity: 1, workerCount: 1, clock: clock)
    clock.onSample = { => require(engine.resourceSnapshot().isLive, "staging clock lost its live resolver") }
    let alarm = clock.base.holdNextAlarm()
    let before = unsafe { ol_resolver_test_lookup_calls() }
    try {
        let original = spawnScoped {
            expectIO(IOErrorKind.TimedOut, 0, { =>
                engine.resolve("127.0.0.1", 85, options: IOOptions(deadline: Some(clock.now() + Duration.second)))
                ()
            })
        }
        clock.registered.wait()
        let staged = engine.resourceSnapshot()
        require(staged.activeQueries == 1 && staged.runningWork == 0 && staged.queuedQueries == 0,
            "an unsubmitted reservation was counted as running")
        spawnScoped {
            expectIO(IOErrorKind.Busy, 0, { => engine.resolve("localhost", 80, options: IOOptions()); () })
        }.await()
        require(engine.resourceSnapshot().rejectedQueries == 1, "missing resolver capacity refusal")
        let delivery = spawn { clock.base.advance() }
        alarm.claimed.wait() // Time advanced; the callback has not reached the resolver.
        clock.proceed.open()
        alarm.cancelling.wait()
        require(unsafe { ol_resolver_test_lookup_calls() } == before, "expired staging entered getaddrinfo")
        alarm.resume.open()
        delivery.get()
        original.await()
        let retired = engine.resourceSnapshot()
        require(retired.activeQueries == 0 && retired.rejectedQueries == 1, "staged cancellation leaked admission")
        let next = spawnScoped { engine.resolve("127.0.0.1", 86, options: IOOptions()) }.await()
        require(next.size == 1 && next[0] == IPSocketAddress("127.0.0.1", 86) &&
            unsafe { ol_resolver_test_lookup_calls() } == before + 1, "staged expiry lost the sole slot")
    } finally {
        clock.proceed.open()
        alarm.resume.open()
        engine.shutdown()
    }
    println("[resolver] staging-expiry=TimedOut(0) callback=held lookup=0 successor=86")
}

private func requireResolverStorageError(original: Error, action: () -> Unit): Unit {
    try { action() } catch (error: Error) {
        require(refEq(original, error), "resolver replaced the managed decision error")
        return
    }
    throw IllegalStateException("resolver lost the managed decision error")
}

private func resolverDecisionStorage(): Unit {
    let fatal = streamRegistrationOutOfMemory()
    let resolver = LinuxSystemResolver(requestCapacity: 1, workerCount: 1)
    let before = unsafe { ol_resolver_test_lookup_calls() }
    let destroyed = unsafe { ol_resolver_test_completed_destroys() }
    try {
        refuseResolverDecisionForQualification(fatal)
        spawnScoped {
            requireResolverStorageError(fatal, { => resolver.resolve("a..b", 87, options: IOOptions()); () })
        }.await()
        require(unsafe { ol_resolver_test_lookup_calls() } == before + 1, "unresolved decision did not come from the native worker")
        requireResolverStorageError(fatal, { => resolver.shutdown() })
        requireResolverStorageError(fatal, { => resolver.shutdown() })
        require(unsafe { ol_resolver_test_completed_destroys() } == destroyed + 1,
            "failed resolver decision did not physically destroy its engine exactly once")
        println("[resolver] storage-fault worker=1 lookup=original destroy=1 replay=same")
    } finally {
        try { resolver.shutdown() } catch (_: Error) { () }
    }
}

private func resolverChannelReportStorage(): Unit {
    let fatal = streamRegistrationOutOfMemory()
    let resolver = LinuxSystemResolver(requestCapacity: 1, workerCount: 1)
    let before = unsafe { ol_resolver_test_completed_destroys() }
    try {
        refuseResolverDecisionForQualification(fatal)
        unsafe { ol_resolver_test_break_next_hint() }
        let address = IPSocketAddress("127.0.0.1", 756)
        let answer = spawnScoped { resolver.resolve("127.0.0.1", 756, options: IOOptions()) }.await()
        require(answer.size == 1 && answer[0] == address, "failed hint report rewrote the real lookup")
        spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => resolver.resolve("127.0.0.1", 757, options: IOOptions()); () })
        }.await()
        requireResolverStorageError(fatal, { => resolver.shutdown() })
        requireResolverStorageError(fatal, { => resolver.shutdown() })
        require(unsafe { ol_resolver_test_completed_destroys() } == before + 1,
            "channel report failure did not physically destroy its DNS worker engine exactly once")
        println("[resolver] hint-report lookup=127.0.0.1:756 next=Closed shutdown=Error destroy=1 replay=same")
    } finally {
        try { resolver.shutdown() } catch (_: Error) { () }
    }
}

func resolverNotifyFault(): Unit {
    resolverDecisionStorage()
    resolverChannelReportStorage()
    expiredDuringStaging()
    let resolver = LinuxSystemResolver(requestCapacity: 1, workerCount: 1)
    try {
        unsafe { ol_resolver_test_break_next_hint() }
        let result = spawnScoped { resolver.resolve("127.0.0.1", 754, options: IOOptions()) }.await()
        require(result.size == 1 && result[0] == IPSocketAddress("127.0.0.1", 754),
            "a broken completion hint must not rewrite its lookup")
        spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => resolver.resolve("127.0.0.1", 755, options: IOOptions()); () })
        }.await()
    } finally {
        let first = resolverShutdownFailure(resolver)
        require(first.kind == IOErrorKind.Faulted && first.nativeStatus == 32 && first.transferred == 0 &&
            refEq(first, resolverShutdownFailure(resolver)), "shutdown must replay the original EPIPE")
    }
    println("[resolver] hint=EPIPE original=127.0.0.1:754 next=Closed repeated=same")
}
