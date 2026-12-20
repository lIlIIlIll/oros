import oros.cache.LruCache
import oros.concurrent.CancellationSource
import oros.metrics.Registry
import oros.metrics.prometheus.{ExpositionLimitException, encodePrometheus}
import oros.pool.{PoolException, PoolFailure, ResourcePool}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}

private func check(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

private func invalid(operation: () -> Unit): Unit {
    try { operation() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException("Expected invalid argument")
}

private class LocalTime <: Clock {
    var at = SystemClock().now()
    public func now(): MonotonicInstant { at }
    public func scheduleWake(_: MonotonicInstant, _: () -> Unit): WakeToken {
        throw IllegalStateException("Unexpected timer")
    }
}

private class Item <: Resource {
    var closes: Int64 = 0
    var value: Int64 = 0
    public func isClosed(): Bool { closes != 0 }
    public func close(): Unit { closes++ }
}

private func checkCache(): Unit {
    invalid({ => let _ = LruCache<String, Item>(1, ttl: Some(Duration.Zero - Duration.second)) })
    let time = LocalTime()
    let cache = LruCache<String, Item>(1, ttl: Some(Duration.second), clock: time)
    let items = Array<Item>(4, { _ => Item() })
    cache.put("a", items[0])
    let alias = cache.get("a") ?? throw IllegalStateException("Missing cache hit")
    alias.value = 7
    check(refEq(alias, items[0]) && items[0].value == 7, "Cache cloned its value")
    let prior = cache.put("a", items[1]) ?? throw IllegalStateException("Missing replaced value")
    check(refEq(prior, alias), "Replacement lost identity")
    cache.put("b", items[2])
    check(cache.get("a").isNone(), "Eviction")
    time.at = time.at + Duration.second
    check(cache.size() == 0, "Expiry")
    cache.put("c", items[3])
    cache.clear()
    check(cache.size() == 0, "Clear")
    for (item in items) {
        check(item.closes == 0, "Cache consumed a borrowed value")
        item.close()
    }
    println("PASS cache negative-ttl shared=4 implicit-closes=0")
}

private func checkPool(): Unit {
    let pool = ResourcePool<Item>(1, { => Item() }, { item => item.close() })
    let loan = pool.borrow()
    let original = loan.value
    let stop = CancellationSource()
    stop.cancel()
    try {
        pool.borrow(token: stop.token, deadline: Some(SystemClock().now()))
        throw IllegalStateException("Stopped borrow succeeded")
    } catch (error: PoolException) {
        check(error.reason == PoolFailure.Cancelled, "Stop order")
    }
    loan.close()
    let reused = pool.tryBorrow() ?? throw IllegalStateException("No returned slot")
    check(refEq(reused.value, original), "Unexpected recreation")
    pool.close()
    check(!original.isClosed() && pool.snapshot().owned == 1, "Revoked active loan")
    reused.close()
    pool.awaitDrained()
    check(original.closes == 1 && pool.snapshot().owned == 0, "Retirement")
    println("PASS pool cancellation reuse seal drain releases=1")
}

private func checkRegistry(): Unit {
    let registry = Registry(4096)
    let name = String.fromUtf8(Array<Byte>(128, repeat: b'a'))
    let counter = registry.counter(name)
    counter.add(Int64.Max)
    counter.add(0)
    check(counter.value == Int64.Max, "Zero increment")
    invalid({ => let _ = registry.counter(name) })
    for (i in 1..4096) { registry.gauge("g${i}") }
    check(registry.snapshot().size == 4096, "Registry boundary")
    for (suffix in ["_bucket", "_sum", "_count"]) {
        let reverse = Registry(2)
        reverse.gauge("file" + suffix)
        invalid({ => let _ = reverse.histogram("file", [1]) })
        reverse.counter("file")
        check(reverse.snapshot().size == 2, "Failed registration consumed capacity")
    }
    println("PASS registry families=4096 name=128 zero-delta reverse-collisions=3")
}

private func checkText(): Unit {
    let odd = 9007199254740993i64
    let registry = Registry(3)
    registry.counter("events_total").add(odd)
    registry.gauge("balance").set(-odd)
    registry.histogram("size", [odd]).observe(odd)
    let snapshot = registry.snapshot()
    let expected = "# TYPE events_total counter\nevents_total 9007199254740993\n" +
        "# TYPE balance gauge\nbalance -9007199254740993\n# TYPE size histogram\n" +
        "size_bucket{le=\"9007199254740993\"} 1\nsize_bucket{le=\"+Inf\"} 1\n" +
        "size_sum 9007199254740993\nsize_count 1\n"
    check(encodePrometheus(snapshot, maxBytes: expected.size) == expected, "Rounded integer text")
    try {
        encodePrometheus(snapshot, maxBytes: expected.size - 1)
        throw IllegalStateException("Output exceeded budget")
    } catch (_: ExpositionLimitException) {
        println("PASS prometheus integer=9007199254740993 exact-budget minus-one-rejected")
    }
}

main() {
    checkCache()
    checkPool()
    checkRegistry()
    checkText()
}
