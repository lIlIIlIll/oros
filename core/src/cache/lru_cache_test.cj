package oros.cache

import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant, WakeToken}
import std.sync.{AtomicBool, SyncCounter}
import std.unittest.*
import std.unittest.testmacro.*

@Test
func capacityAndAccessOrder(): Unit {
    @ExpectThrows[IllegalArgumentException](LruCache<String, Int64>(0))
    @ExpectThrows[IllegalArgumentException](LruCache<String, Int64>(-1))
    @ExpectThrows[IllegalArgumentException](LruCache<String, Int64>(1, ttl: Some(Duration.Zero)))
    let cache = LruCache<String, Int64>(2)
    @Expect(cache.put("a", 1).isNone())
    cache.put("b", 2)
    @Expect(cache.get("a"), Some(1))
    cache.put("c", 3)
    @Expect(cache.get("b").isNone())
    @Expect(cache.put("a", 4), Some(1))
    cache.put("d", 5)
    @Expect(cache.get("c").isNone())
    @Expect(cache.remove("a"), Some(4))
    @Expect(cache.remove("a").isNone())
    @Expect(cache.size(), 1)
    cache.clear()
    @Expect(cache.get("d").isNone())
    @Expect(cache.size(), 0)
}

@Test
func recentHitDoesNotProtectAnExpiredKey(): Unit {
    let clock = ManualClock()
    let cache = LruCache<String, Int64>(2, ttl: Some(2 * Duration.second), clock: clock)
    cache.put("old", 1)
    clock.advance(Duration.second)
    cache.put("new", 2)
    @Expect(cache.get("old"), Some(1))
    clock.advance(Duration.second)
    cache.put("third", 3)
    @Expect(cache.get("old").isNone())
    @Expect(cache.get("new"), Some(2))
    @Expect(cache.size(), 2)
    @Expect(cache.put("new", 4), Some(2))
    clock.advance(Duration.second)
    @Expect(cache.get("new"), Some(4))
    clock.advance(Duration.second)
    @Expect(cache.remove("new").isNone())
    @Expect(cache.put("third", 5).isNone())
    @Expect(cache.size(), 1)
    cache.clear()
    clock.advance(Duration.second * 3)
    @Expect(cache.size(), 0)
    @Expect(clock.pending, 0)
}

private class DelayedSample <: Clock {
    let time = ManualClock()
    let hold = AtomicBool(false)
    let paused = SyncCounter(1)
    let resume = SyncCounter(1)

    public func now(): MonotonicInstant {
        let at = time.now()
        if (hold.swap(false)) {
            paused.dec()
            resume.waitUntilZero()
        }
        at
    }

    public func scheduleWake(_: MonotonicInstant, _: () -> Unit): WakeToken {
        throw IllegalStateException("Cache must not schedule a timer")
    }
}

@Test
func delayedWriterCannotRegressExpiryOrder(): Unit {
    let clock = DelayedSample()
    let cache = LruCache<String, Int64>(2, ttl: Some(2 * Duration.second), clock: clock)
    clock.hold.store(true)
    let old = spawn { cache.put("slow", 1) }
    clock.paused.waitUntilZero()
    clock.time.advance(Duration.second)
    cache.put("fast", 2)
    clock.resume.dec()
    @Expect(old.get().isNone())
    // Remove the earlier queue node first: it must not mask a stale timestamp on slow.
    @Expect(cache.remove("fast"), Some(2))
    clock.time.advance(Duration.second)
    cache.put("other", 4)
    @Expect(cache.get("slow"), Some(1))
    cache.put("fresh", 3)
    @Expect(cache.get("other").isNone())
    clock.time.advance(Duration.second)
    @Expect(cache.get("slow").isNone())
    @Expect(cache.get("fresh"), Some(3))
}

@Test
func concurrentReplacementHasOneFirstWriter(): Unit {
    let cache = LruCache<Int64, Int64>(1)
    let writes = Array<Future<?Int64>>(16, { i => spawn { cache.put(0, i) } })
    let seen = Array<Bool>(16, repeat: false)
    var misses: Int64 = 0
    for (task in writes) {
        if (let Some(value) <- task.get()) { seen[value] = true } else { misses++ }
    }
    @Expect(misses, 1)
    if (let Some(value) <- cache.remove(0)) { seen[value] = true }
    for (present in seen) { @Expect(present) }
    @Expect(cache.size(), 0)
}
