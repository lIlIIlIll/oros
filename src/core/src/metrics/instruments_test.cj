package oros.metrics

import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

@Test
func counterAndGaugeRejectOverflowWithoutMutation(): Unit {
    let counter = Counter()
    counter.add(3)
    @ExpectThrows[IllegalArgumentException](counter.add(-1))
    @Expect(counter.value, 3)
    counter.add(Int64.Max - 3)
    @ExpectThrows[OverflowException](counter.add(1))
    @Expect(counter.value, Int64.Max)
    let gauge = Gauge()
    gauge.set(Int64.Min)
    @ExpectThrows[OverflowException](gauge.add(-1))
    @Expect(gauge.value, Int64.Min)
    gauge.add(Int64.Max)
    @Expect(gauge.value, -1)
    gauge.set(Int64.Max)
    @ExpectThrows[OverflowException](gauge.add(1))
    @Expect(gauge.value, Int64.Max)
}

@Test
func inclusiveBucketsAndSnapshotIsolation(): Unit {
    let bounds = [-1, 0, 8]
    let histogram = Histogram(bounds)
    bounds[0] = 42
    for (value in [-2, -1, 0, 1, 8, 9]) { histogram.observe(value) }
    let sample = histogram.snapshot()
    histogram.observe(10)
    @Expect(sample.sum, 15)
    @Expect(sample.count, 6)
    @Expect(sample.bucketCount, 4)
    @Expect(sample.upperBound(0), Some(-1))
    @Expect(sample.upperBound(3).isNone())
    let expected = [2, 3, 5, 6]
    for (i in 0..4) { @Expect(sample.cumulativeCount(i), expected[i]) }
    @ExpectThrows[IndexOutOfBoundsException](sample.upperBound(4))
    @ExpectThrows[IndexOutOfBoundsException](sample.cumulativeCount(-1))
    @Expect(histogram.snapshot().sum, 25)
    @ExpectThrows[IllegalArgumentException](Histogram([1, 1]))
    @ExpectThrows[IllegalArgumentException](Histogram([1, 0]))
    @ExpectThrows[IllegalArgumentException](Histogram(Array<Int64>(257, { i => i })))
    let full = Histogram(Array<Int64>(256, { i => i }))
    full.observe(255)
    @Expect(full.snapshot().cumulativeCount(255), 1)
}

@Test
func failedObservationDoesNotIncrementBucketsOrCount(): Unit {
    let histogram = Histogram([])
    histogram.observe(Int64.Max)
    @ExpectThrows[OverflowException](histogram.observe(1))
    let sample = histogram.snapshot()
    @Expect(sample.sum, Int64.Max)
    @Expect(sample.count, 1)
    @Expect(sample.cumulativeCount(0), 1)
    histogram.observe(Int64.Min)
    @ExpectThrows[OverflowException](histogram.observe(Int64.Min))
    @Expect(histogram.snapshot().sum, -1)
    @Expect(histogram.snapshot().count, 2)
}

@Test
func saturatedCountRejectsAZeroObservationAtomically(): Unit {
    let histogram = Histogram.saturatedForTest()
    @ExpectThrows[OverflowException](histogram.observe(0))
    let sample = histogram.snapshot()
    @Expect(sample.count, Int64.Max)
    @Expect(sample.sum, 0)
    @Expect(sample.cumulativeCount(0), 0)
    @Expect(sample.cumulativeCount(1), Int64.Max)
    @Expect(sample.cumulativeCount(2), Int64.Max)
}

@Test
func registryRejectsCollisionsInEitherOrderWithoutUsingCapacity(): Unit {
    @ExpectThrows[IllegalArgumentException](Registry(0))
    @ExpectThrows[IllegalArgumentException](Registry(4097))
    let registry = Registry(2)
    for (name in ["", "__internal", "8x", "a{b}", "x\ny", "a-b", "界", String.fromUtf8(Array<Byte>(129, repeat: 97))]) {
        @ExpectThrows[IllegalArgumentException](registry.counter(name))
    }
    registry.histogram("x", [0])
    for (name in ["x", "x_bucket", "x_count", "x_sum"]) {
        @ExpectThrows[IllegalArgumentException](registry.gauge(name))
    }
    registry.counter("y_total")
    @ExpectThrows[IllegalStateException](registry.gauge("z"))
    @Expect(registry.snapshot().size, 2)
    let reverse = Registry(2)
    reverse.gauge("size_sum")
    @ExpectThrows[IllegalArgumentException](reverse.histogram("size", [1, 2]))
    reverse.counter("size")
    @Expect(reverse.snapshot().size, 2)
}

@Test
func concurrentUpdatesPreserveExactInstrumentTotals(): Unit {
    let registry = Registry(3)
    let counter = registry.counter("requests_total")
    let gauge = registry.gauge("active")
    let histogram = registry.histogram("work", [0, 1])
    let ready = SyncCounter(8)
    let resume = SyncCounter(1)
    let workers = Array<Future<Unit>>(8, { _ => spawn {
        for (i in 0..100) {
            counter.add(1)
            gauge.add(-1)
            histogram.observe(1)
            if (i == 0) {
                ready.dec()
                resume.waitUntilZero()
            }
        }
    } })
    ready.waitUntilZero()
    let intermediate = histogram.snapshot()
    resume.dec()
    for (_ in 0..100) {
        let captured = histogram.snapshot()
        @Expect(captured.sum, captured.count)
        @Expect(captured.cumulativeCount(1), captured.count)
        @Expect(captured.cumulativeCount(2), captured.count)
    }
    for (worker in workers) { worker.get() }
    @Expect(intermediate.count, 8)
    @Expect(intermediate.sum, 8)
    @Expect(intermediate.cumulativeCount(1), 8)
    @Expect(counter.value, 800)
    @Expect(gauge.value, -800)
    let result = histogram.snapshot()
    @Expect(result.sum, 800)
    @Expect(result.count, 800)
    @Expect(result.cumulativeCount(0), 0)
    @Expect(result.cumulativeCount(1), 800)
    @Expect(result.cumulativeCount(2), 800)
}
