package oros.metrics.prometheus

import oros.metrics.{HistogramSnapshot, MetricSample, RegistrySnapshot}

/// The complete document would exceed the caller's UTF-8 byte budget. No prefix is returned.
public class ExpositionLimitException <: Exception {
    init() { super("Prometheus output exceeds the byte limit") }
    protected override func getClassName(): String { "ExpositionLimitException" }
}

/**
 * Prometheus text 0.0.4, registration order, TYPE before samples, LF line endings.
 * Integer literals are exact; a downstream float64 reader may round large integers.
 * Reject distinct bounds with identical float64 labels before emitting a document.
 * No timestamps, application labels, I/O or scheduling. A negative budget is invalid.
 */
public func encodePrometheus(snapshot: RegistrySnapshot, maxBytes!: Int64): String {
    if (maxBytes < 0) { throw IllegalArgumentException("Negative exposition limit") }
    let output = TextOutput(maxBytes)
    for (i in 0..snapshot.size) { output.append(snapshot[i]) }
    output.finish()
}

private class TextOutput {
    private let buffer = StringBuilder()
    private var remaining: Int64

    init(limit: Int64) { remaining = limit }

    // All names and numbers are bounded ASCII; no untrusted string is interpolated as a label.
    private func line(text: String): Unit {
        if (text.size >= remaining) { throw ExpositionLimitException() }
        remaining -= text.size + 1
        buffer.append(text)
        buffer.append("\n")
    }

    func append(sample: MetricSample): Unit {
        match (sample) {
            case CounterValue(name, value) =>
                line("# TYPE ${name} counter")
                line("${name} ${value}")
            case GaugeValue(name, value) =>
                line("# TYPE ${name} gauge")
                line("${name} ${value}")
            case HistogramValue(name, value) => histogram(name, value)
        }
    }

    private func histogram(name: String, value: HistogramSnapshot): Unit {
        line("# TYPE ${name} histogram")
        var previous: ?Float64 = None
        for (i in 0..value.bucketCount) {
            let bound = if (let Some(n) <- value.upperBound(i)) {
                // Prometheus normalizes le as float64. Equal normalized labels would
                // publish two samples for one time series, not just round a value.
                let normalized = Float64(n)
                if (let Some(last) <- previous && normalized == last) {
                    throw IllegalArgumentException("Histogram bounds collapse to the same Prometheus label")
                }
                previous = Some(normalized)
                n.toString()
            } else {
                "+Inf"
            }
            line(name + "_bucket{le=\"" + bound + "\"} " + value.cumulativeCount(i).toString())
        }
        line("${name}_sum ${value.sum}")
        line("${name}_count ${value.count}")
    }

    func finish(): String { buffer.toString() }
}
