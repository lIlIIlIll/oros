/* Adapted from Wirestack src/internal/http2/reader_loop_test.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Uses Oros protocol types and fixed, offline regression inputs. */
internal package oros.http.h2

@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.AtomicInt64
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class Http2TerminationRegistryTest {
    @TestCase
    func terminationRegistryIsBoundedRemovableAndExactlyOnce(): Unit {
        let registry = Http2StreamTerminationRegistry(100u32)
        let listeners = ArrayList<CountingTerminationListener>()
        let removed = CountingTerminationListener()
        let removedRegistration = registry.register(removed)
        removedRegistration.unregister()
        removedRegistration.unregister()
        for (index in 0..100) {
            let listener = CountingTerminationListener(shouldThrow: index == 50)
            listeners.add(listener)
            let _ = registry.register(listener)
        }
        let completion = Http2ConnectionCompletion(Http2ErrorCode.NoError, "done")
        let winners = AtomicInt64(0)
        let tasks = ArrayList<Future<Unit>>()
        for (_ in 0..8) {
            tasks.add(spawn { if (registry.terminate(completion)) { let _ = winners.fetchAdd(1) } })
        }
        for (task in tasks) { task.get(Duration.second) }
        @Expect(winners.load(), 1)
        @Expect(registry.activeCount, 0)
        @Expect(removed.calls.load(), 0)
        for (listener in listeners) { @Expect(listener.calls.load(), 1) }

        let late = CountingTerminationListener()
        let _ = registry.register(late)
        @Expect(late.calls.load(), 1)

        let bounded = Http2StreamTerminationRegistry(1u32)
        let _ = bounded.register(CountingTerminationListener())
        var rejected = false
        try { let _ = bounded.register(CountingTerminationListener()) } catch (_: IllegalStateException) { rejected = true }
        @Expect(rejected)
    }

}

@When[test]
private class CountingTerminationListener <: Http2StreamTerminationListener {
    public let calls = AtomicInt64(0)
    private let shouldThrow: Bool
    init(shouldThrow!: Bool = false) { this.shouldThrow = shouldThrow }
    public func streamTerminated(_: Http2ConnectionCompletion): Unit {
        let _ = calls.fetchAdd(1)
        if (shouldThrow) { throw IllegalStateException("scripted listener failure") }
    }
}
