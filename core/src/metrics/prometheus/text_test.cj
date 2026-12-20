package oros.metrics.prometheus

import oros.metrics.Registry
import std.unittest.*
import std.unittest.testmacro.*

@Test
func distinctIntegerBoundsMustSurviveFloatLabelNormalization(): Unit {
    let base = 9007199254740992i64
    for (pair in [[base, base + 1], [-base - 1, -base]]) {
        let registry = Registry(1)
        let histogram = registry.histogram("size", pair)
        histogram.observe(pair[1])
        @Expect(histogram.snapshot().cumulativeCount(0), 0)
        @Expect(histogram.snapshot().cumulativeCount(1), 1)
        @ExpectThrows[IllegalArgumentException](encodePrometheus(registry.snapshot(), maxBytes: 512))
    }
    let distinct = Registry(1)
    distinct.histogram("size", [base, base + 2]).observe(base + 1)
    let text = encodePrometheus(distinct.snapshot(), maxBytes: 512)
    @Expect(text.contains("size_bucket{le=\"9007199254740992\"} 0\n"))
    @Expect(text.contains("size_bucket{le=\"9007199254740994\"} 1\n"))
}

@Test
func textConsumesOnlyTheCapturedSamples(): Unit {
    let registry = Registry(4)
    @Expect(encodePrometheus(registry.snapshot(), maxBytes: 0), "")
    let hits = registry.counter("hits_total")
    let gauge = registry.gauge("depth")
    let histogram = registry.histogram("length", [1, 3])
    hits.add(2)
    gauge.set(-4)
    for (n in [0, 1, 3, 5]) { histogram.observe(n) }
    let snapshot = registry.snapshot()
    hits.add(1)
    gauge.add(5)
    histogram.observe(6)
    registry.counter("later")
    let expected = "# TYPE hits_total counter\nhits_total 2\n# TYPE depth gauge\ndepth -4\n" +
        "# TYPE length histogram\nlength_bucket{le=\"1\"} 2\nlength_bucket{le=\"3\"} 3\n" +
        "length_bucket{le=\"+Inf\"} 4\nlength_sum 9\nlength_count 4\n"
    @Expect(encodePrometheus(snapshot, maxBytes: expected.size), expected)
    @ExpectThrows[ExpositionLimitException](encodePrometheus(snapshot, maxBytes: expected.size - 1))
    @ExpectThrows[ExpositionLimitException](encodePrometheus(snapshot, maxBytes: 0))
    @ExpectThrows[IllegalArgumentException](encodePrometheus(snapshot, maxBytes: -1))
    @Expect(encodePrometheus(registry.snapshot(), maxBytes: 1024).endsWith("# TYPE later counter\nlater 0\n"))
}
