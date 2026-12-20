package oros.metrics

import std.collection.{ArrayList, HashSet}
import std.sync.Mutex

/// One named, immutable sample, with no mutable instrument or registry reference.
public enum MetricSample {
    | CounterValue(String, Int64)
    | GaugeValue(String, Int64)
    | HistogramValue(String, HistogramSnapshot)
}

/// Membership in registration order. Each instrument is sampled atomically, not as one global transaction.
public struct RegistrySnapshot {
    private let samples: Array<MetricSample>

    init(samples: Array<MetricSample>) { this.samples = samples }

    public prop size: Int64 { get() { samples.size } }

    public operator func [](index: Int64): MetricSample { samples[index] }
}

private enum Instrument {
    | Count(String, Counter)
    | Level(String, Gauge)
    | Distribution(String, Histogram)

    func sample(): MetricSample {
        match (this) {
            case Count(name, counter) => CounterValue(name, counter.value)
            case Level(name, gauge) => GaugeValue(name, gauge.value)
            case Distribution(name, histogram) => HistogramValue(name, histogram.snapshot())
        }
    }
}

private func checkName(name: String): Unit {
    if (name.isEmpty() || name.size > 128 || name.startsWith("__")) {
        throw IllegalArgumentException("Invalid metric name length or reserved prefix")
    }
    for (i in 0..name.size) {
        let c = name[i]
        let letter = (c >= b'a' && c <= b'z') || (c >= b'A' && c <= b'Z')
        if (!letter && c != b'_' && !(i > 0 && c >= b'0' && c <= b'9')) {
            throw IllegalArgumentException("Invalid metric name")
        }
    }
}

/// Explicit thread-safe registry with no global state. Names are unique ASCII identifiers
/// of at most 128 bytes; the prefix '__' is reserved. No automatic series or labels.
public class Registry {
    private let gate = Mutex()
    private let maximum: Int64
    private let names = HashSet<String>()
    private let instruments = ArrayList<Instrument>()

    /// Accept 1..=4096 metric families. Registration beyond capacity throws IllegalStateException.
    public init(maxMetrics: Int64) {
        if (maxMetrics <= 0 || maxMetrics > 4096) { throw IllegalArgumentException("Invalid registry capacity") }
        maximum = maxMetrics
    }

    /// Register a new counter. Duplicate names, including generated sample names, are invalid.
    public func counter(name: String): Counter {
        checkName(name)
        let value = Counter()
        register([name], Count(name, value))
        value
    }

    /// Register a new gauge. Keep the returned instrument for subsequent updates.
    public func gauge(name: String): Gauge {
        checkName(name)
        let value = Gauge()
        register([name], Level(name, value))
        value
    }

    /// Reserve the base name and all three derived sample names atomically.
    public func histogram(name: String, upperBounds: Array<Int64>): Histogram {
        checkName(name)
        let value = Histogram(upperBounds)
        register([name, name + "_bucket", name + "_sum", name + "_count"], Distribution(name, value))
        value
    }

    private func register(reserved: Array<String>, instrument: Instrument): Unit {
        synchronized(gate) {
            for (name in reserved) {
                if (names.contains(name)) { throw IllegalArgumentException("Metric name already reserved") }
            }
            if (instruments.size == maximum) { throw IllegalStateException("Metric registry is full") }
            var committed = false
            try {
                for (name in reserved) { names.add(name) }
                instruments.add(instrument)
                committed = true
            } finally {
                if (!committed) {
                    for (name in reserved) { names.remove(name) }
                }
            }
        }
    }

    /// Freeze membership and sample each instrument. Updates take no registry lock;
    /// instruments never call back into the registry or an encoder.
    public func snapshot(): RegistrySnapshot {
        synchronized(gate) {
            RegistrySnapshot(Array<MetricSample>(instruments.size, { i => instruments[i].sample() }))
        }
    }
}
