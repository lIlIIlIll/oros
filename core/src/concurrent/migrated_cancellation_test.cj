/* Ported from Wirestack d496a242, src/internal/transport/cancellation_test.cj (Apache-2.0).
 * Oros retains the exact first observer failure after completing fanout. */
package oros.concurrent

@When[test]
import std.collection.*
@When[test]
import std.sync.AtomicInt64
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class MigratedCancellationTest {
    @TestCase
    func cancelIsOneWayAndCallbacksRunExactlyOnce(): Unit {
        let source = CancellationSource()
        let first = AtomicInt64(0)
        let second = AtomicInt64(0)
        let _ = source.token.subscribe { => first.fetchAdd(1); () }
        let _ = source.token.subscribe { => second.fetchAdd(1); () }

        @Expect(!source.token.isCancellationRequested)
        source.cancel()
        source.cancel()

        @Expect(source.token.isCancellationRequested)
        @Expect(first.load(), 1)
        @Expect(second.load(), 1)
    }

    @TestCase
    func unregisterIsIdempotentAndPreventsPendingCallback(): Unit {
        let source = CancellationSource()
        let calls = AtomicInt64(0)
        let registration = source.token.subscribe { => calls.fetchAdd(1); () }

        registration.unsubscribe()
        registration.unsubscribe()
        source.cancel()

        @Expect(calls.load(), 0)
    }

    @TestCase
    func alreadyCancelledRegistrationRunsSynchronouslyOnce(): Unit {
        let source = CancellationSource()
        source.cancel()
        let calls = AtomicInt64(0)

        let registration = source.token.subscribe { => calls.fetchAdd(1); () }
        @Expect(calls.load(), 1)
        registration.unsubscribe()
        source.cancel()
        @Expect(calls.load(), 1)
    }

    @TestCase
    func noneTokenRemainsUsableAndNotCancelled(): Unit {
        let token = CancellationToken.none
        let calls = AtomicInt64(0)
        let registration = token.subscribe { => calls.fetchAdd(1); () }
        let second = token.subscribe { => calls.fetchAdd(1); () }

        @Expect(!token.isCancellationRequested)
        registration.unsubscribe()
        second.unsubscribe()
        @Expect(calls.load(), 0)
    }

    @TestCase
    func oneFailingCallbackDoesNotBlockOtherWaiters(): Unit {
        let source = CancellationSource()
        let calls = AtomicInt64(0)
        let failure = Exception("callback failed")
        let _ = source.token.subscribe { => throw failure }
        let _ = source.token.subscribe { => calls.fetchAdd(1); () }

        let actual = @AssertThrows[Exception](source.cancel())
        @Expect(refEq(actual, failure))
        @Expect(calls.load(), 1)
    }

    @TestCase
    func concurrentCancelClaimsEveryCallbackExactlyOnce(): Unit {
        for (_ in 0..100) {
            let source = CancellationSource()
            let calls = AtomicInt64(0)
            for (_ in 0..64) {
                let _ = source.token.subscribe { => calls.fetchAdd(1); () }
            }

            let cancellers = ArrayList<Future<Unit>>()
            for (_ in 0..16) {
                cancellers.add(spawn { source.cancel() })
            }
            for (canceller in cancellers) { canceller.get(Duration.second) }

            @Expect(source.token.isCancellationRequested)
            @Expect(calls.load(), 64)
        }
    }

    @TestCase
    func registrationRacingCancellationStillRunsExactlyOnce(): Unit {
        for (_ in 0..100) {
            let source = CancellationSource()
            let calls = AtomicInt64(0)
            let tasks = ArrayList<Future<Unit>>()
            for (_ in 0..64) {
                tasks.add(spawn {
                    let _ = source.token.subscribe { => calls.fetchAdd(1); () }
                })
            }
            for (_ in 0..16) {
                tasks.add(spawn { source.cancel() })
            }
            for (task in tasks) { task.get(Duration.second) }
            source.cancel()

            @Expect(source.token.isCancellationRequested)
            @Expect(calls.load(), 64)
        }
    }

    @TestCase
    func unregisterRacingCancellationIsAtMostOnce(): Unit {
        for (_ in 0..100) {
            let source = CancellationSource()
            let calls = AtomicInt64(0)
            let registration = source.token.subscribe { => calls.fetchAdd(1); () }

            let unregistering = spawn { registration.unsubscribe() }
            let cancelling = spawn { source.cancel() }
            unregistering.get(Duration.second)
            cancelling.get(Duration.second)
            registration.unsubscribe()
            source.cancel()

            @Expect(calls.load() >= 0 && calls.load() <= 1)
        }
    }

    @TestCase
    func callbackMayReenterCancellationAndRegistrationWithoutDeadlock(): Unit {
        let source = CancellationSource()
        let outerCalls = AtomicInt64(0)
        let nestedCalls = AtomicInt64(0)
        let _ = source.token.subscribe { =>
            outerCalls.fetchAdd(1)
            source.cancel()
            let nested = source.token.subscribe { => nestedCalls.fetchAdd(1); () }
            nested.unsubscribe()
        }

        let cancelling = spawn { source.cancel() }
        cancelling.get(Duration.second)
        source.cancel()

        @Expect(outerCalls.load(), 1)
        @Expect(nestedCalls.load(), 1)
    }
}
