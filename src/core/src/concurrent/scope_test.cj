package oros.concurrent

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*
@When[test]
import std.sync.{AtomicBool, AtomicInt64, Monitor}

@When[test]
private func scopeRegistrationErrorForTest(): OutOfMemoryError {
    try {
        let bytes = blackBox(Array<Byte>(Int64.Max, repeat: 0)).size
        throw IllegalStateException("Expected registration Error; allocated ${bytes} bytes")
    } catch (error: OutOfMemoryError) {
        error
    }
}

@When[test]
@Test
func retirementRegistrationErrorUnregistersScope(): Unit {
    let expected = scopeRegistrationErrorForTest()
    let settled = spawnScoped {
        let scope = TaskScope.current().getOrThrow()
        scope.requestCancel()
        let stops = Array<Int64>(1, repeat: 0)
        scope.failNextRetirementRegistrationForTest(expected)
        let preserved = try {
            scope.registerRetirement({ => stops[0]++ })
            false
        } catch (error: Error) {
            refEq(error, expected)
        } catch (_: Exception) {
            false
        }
        let before = stops[0]
        let live = scope.registerRetirement({ => stops[0]++ })
        live.retired()
        preserved && before == 0 && stops[0] == 1
    }.await()
    if (!settled) {
        throw IllegalStateException("TaskScope did not preserve its registration Error")
    }
}

@When[test]
@Test
func permitAllocationCannotSpendAnUnreturnedSlot(): Unit {
    let expected = scopeRegistrationErrorForTest()
    for (blocking in [false, true]) {
        let limiter = Limiter(1)
        limiter.failNextPermitForTest(expected)
        let preserved = try {
            if (blocking) { limiter.acquire().close() } else { limiter.tryAcquire().getOrThrow().close() }
            false
        } catch (error: Error) { refEq(error, expected) }
        if (!preserved || limiter.available != 1) { throw IllegalStateException("Failed allocation spent a permit") }
        let live = limiter.tryAcquire().getOrThrow()
        if (limiter.tryAcquire().isSome()) { throw IllegalStateException("Recovered slot counted twice") }
        live.close()
        if (limiter.available != 1) { throw IllegalStateException("Recovered slot was not returned") }
    }
}

@When[test]
@Test
func throwingCancellationCallbacksDrainInOrderAndPreserveFirstFailure(): Unit {
    let fatal = scopeRegistrationErrorForTest()
    let failed = Exception("observer refused cancellation")
    for (fatalFirst in [false, true]) {
        let source = CancellationSource()
        let count = AtomicInt64(0)
        let _ = source.token.subscribe { =>
            count.fetchAdd(1)
            if (fatalFirst) { throw fatal } else { throw failed }
        }
        let _ = source.token.subscribe { =>
            count.fetchAdd(1)
            if (fatalFirst) { throw failed } else { throw fatal }
        }
        let _ = source.token.subscribe { => count.fetchAdd(1); () }
        let identity = try { source.cancel(); false } catch (e: Exception) { !fatalFirst && refEq(e, failed) }
            catch (e: Error) { fatalFirst && refEq(e, fatal) }
        @Expect(identity && count.load() == 3)
        let late = Exception("late observer")
        let actual = @AssertThrows[Exception](source.token.subscribe { => throw late })
        @Expect(refEq(actual, late))
        source.cancel()
        @Expect(count.load(), 3)
    }
}

@When[test]
@Test
func anotherCancellerCannotJoinOrStealTheClaimedCallbackList(): Unit {
    let source = CancellationSource()
    let gate = Monitor()
    let entered = AtomicBool(false)
    let release = AtomicBool(false)
    let quiet = AtomicInt64(0)
    let failure = Exception("after release")
    let running = source.token.subscribe { =>
        synchronized(gate) {
            entered.store(true)
            gate.notifyAll()
            while (!release.load()) { gate.wait() }
        }
        throw failure
    }
    let pending = source.token.subscribe { => quiet.fetchAdd(1); () }
    let first = spawn { @AssertThrows[Exception](source.cancel()) }
    synchronized(gate) { while (!entered.load()) { gate.wait() } }
    try {
        source.cancel()
        pending.unsubscribe()
    } finally { synchronized(gate) { release.store(true); gate.notifyAll() } }
    @Expect(refEq(first.get(Duration.second), failure))
    running.unsubscribe()
    @Expect(quiet.load(), 0)
}

@When[test]
@Test
func selfUnsubscribeIsRejectedButExternalUnsubscribeStillJoins(): Unit {
    let source = CancellationSource()
    let own = Array<Option<CancellationRegistration>>(1, repeat: None)
    let gate = Monitor()
    let selfReturned = AtomicBool(false)
    let externalEntered = AtomicBool(false)
    let finished = AtomicBool(false)
    let notified = AtomicInt64(0)
    let failure = Exception("self-unsubscribed observer")
    own[0] = Some(source.token.subscribe { =>
        @AssertThrows[IllegalStateException](own[0].getOrThrow().unsubscribe())
        synchronized(gate) {
            selfReturned.store(true); gate.notifyAll()
            while (!externalEntered.load()) { gate.wait() }
            finished.store(true)
        }
        throw failure
    })
    let _ = source.token.subscribe { => notified.fetchAdd(1); () }
    let first = spawn { @AssertThrows[Exception](source.cancel()) }
    synchronized(gate) { while (!selfReturned.load()) { gate.wait() } }
    let joined = spawn {
        synchronized(gate) { externalEntered.store(true); gate.notifyAll() }
        own[0].getOrThrow().unsubscribe()
        finished.load()
    }
    @Expect(joined.get(Duration.second))
    @Expect(refEq(first.get(Duration.second), failure))
    @Expect(notified.load(), 1)
}
