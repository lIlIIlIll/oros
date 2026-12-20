package oros_consumer

import oros.cache.LruCache
import oros.concurrent.CancellationSource
import oros.metrics.Registry
import oros.metrics.prometheus.encodePrometheus
import oros.pool.{PoolException, PoolFailure, ResourcePool}
import oros.testing.ManualClock as PolicyClock
import std.sync.AtomicInt64

func resourcePolicies(): Unit {
    let clock = PolicyClock()
    let cache = LruCache<String, Int64>(1, ttl: Some(Duration.second), clock: clock)
    let registry = Registry(3)
    let hits = registry.counter("hits_total")
    let active = registry.gauge("leases")
    let sizes = registry.histogram("bytes", [4])
    let disposed = AtomicInt64(0)
    let pool = ResourcePool<Array<Byte>>(1, { => Array<Byte>(4, repeat: 0) },
        { buffer => disposed.fetchAdd(buffer.size); () }, clock: clock)
    let lease = pool.borrow()
    try {
        active.add(1)
        cache.put("key", lease.value.size)
        if (let Some(n) <- cache.get("key")) {
            hits.add(1)
            sizes.observe(n)
        }
        clock.advance(Duration.second)
        require(cache.get("key").isNone(), "cache must expire at equality")
        let stop = CancellationSource()
        stop.cancel()
        try {
            pool.borrow(token: stop.token)
            throw IllegalStateException("cancelled loan was granted")
        } catch (failure: PoolException) {
            require(failure.reason == PoolFailure.Cancelled, "wrong pool stop")
        }
        pool.close()
        require(disposed.load() == 0 && lease.value.size == 4, "close revoked a loan")
    } finally {
        lease.close()
        active.add(-1)
    }
    pool.awaitDrained()
    require(disposed.load() == 4 && pool.snapshot().owned == 0, "missing retirement")
    let text = encodePrometheus(registry.snapshot(), maxBytes: 512)
    require(text.contains("hits_total 1\n") && text.contains("leases 0\n") &&
        text.contains("bytes_bucket{le=\"4\"} 1\n") && text.endsWith("bytes_count 1\n"), "invalid metrics")
}
