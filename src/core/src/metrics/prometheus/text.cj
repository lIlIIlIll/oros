package oros.metrics.prometheus

import oros.metrics.{HistogramSnapshot, MetricSample, RegistrySnapshot}

/**
 * 完整的 Prometheus 文本超过 UTF-8 字节预算，编码器不返回部分结果。
 */
public class ExpositionLimitException <: Exception {
    init() { super("Prometheus output exceeds the byte limit") }
    /**
     * 标识输出超限异常。
     *
     * @return 异常类名 ExpositionLimitException。
     */
    protected override func getClassName(): String { "ExpositionLimitException" }
}

/**
 * 按注册顺序编码为 Prometheus 0.0.4 文本，每组样本前写 TYPE，每行以 LF 结尾。不含时间戳或应用标签，不执行 I/O。整数按原值输出，下游按 Float64 读取时可能舍入。
 *
 * @param snapshot 要导出的注册表快照。
 * @param maxBytes 包括换行在内的 UTF-8 字节上限，允许为零。
 * @return 完整文档，空快照对应空串。
 * @throws IllegalArgumentException 字节预算为负，或不同直方图上界转换为 Float64 后标签相同。
 * @throws ExpositionLimitException 完整输出超过字节预算。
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
