package oros.metrics

import std.collection.{ArrayList, HashSet}
import std.sync.Mutex

/**
 * 带名称的不可变指标样本，不保留可变指标或注册表引用。
 */
public enum MetricSample {
    /**
     * 计数器的注册名和累计值。
     */
    | CounterValue(String, Int64)
    /**
     * 测量器的注册名和当前读数。
     */
    | GaugeValue(String, Int64)
    /**
     * 直方图的注册名和累计分布快照。
     */
    | HistogramValue(String, HistogramSnapshot)
}

/**
 * 按注册顺序保存的样本集合，各指标分别原子采样，不保证全局同时取值。
 */
public struct RegistrySnapshot {
    private let samples: Array<MetricSample>

    init(samples: Array<MetricSample>) { this.samples = samples }

    /**
     * 统计已采集的指标族。
     *
     * @return 样本数量，每个直方图只计一次。
     */
    public prop size: Int64 { get() { samples.size } }

    /**
     * 按注册顺序读取一个样本。
     *
     * @param index 从零开始的样本位置。
     * @return 该位置的不可变样本。
     * @throws IndexOutOfBoundsException 位置小于零或不小于样本数。
     */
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

/**
 * 独立的线程安全指标注册表。名称为 1 至 128 字节的 ASCII 字母、数字或下划线组合，不能以数字或双下划线开头。不会自动创建序列或标签。
 */
public class Registry {
    private let gate = Mutex()
    private let maximum: Int64
    private let names = HashSet<String>()
    private let instruments = ArrayList<Instrument>()

    /**
     * 创建容量固定的空注册表。
     *
     * @param maxMetrics 可注册的指标族数量，范围为 1 至 4096。
     * @throws IllegalArgumentException 容量超出允许范围。
     */
    public init(maxMetrics: Int64) {
        if (maxMetrics <= 0 || maxMetrics > 4096) { throw IllegalArgumentException("Invalid registry capacity") }
        maximum = maxMetrics
    }

    /**
     * 注册一个初始值为零的计数器。
     *
     * @param name 符合注册表规则且未被占用的名称。
     * @return 供后续累加的计数器实例。
     * @throws IllegalArgumentException 名称无效或与已注册名称、派生样本名冲突。
     * @throws IllegalStateException 注册表已满。
     */
    public func counter(name: String): Counter {
        checkName(name)
        let value = Counter()
        register([name], Count(name, value))
        value
    }

    /**
     * 注册一个可增减的测量器。
     *
     * @param name 符合注册表规则且未被占用的名称。
     * @return 初值为零、可直接更新的测量器。
     * @throws IllegalArgumentException 名称无效或与已注册名称、派生样本名冲突。
     * @throws IllegalStateException 注册表已满。
     */
    public func gauge(name: String): Gauge {
        checkName(name)
        let value = Gauge()
        register([name], Level(name, value))
        value
    }

    /**
     * 注册直方图，同时保留基本名和带 `_bucket`、`_sum`、`_count` 后缀的名称。
     *
     * @param name 符合注册表规则的基本名。
     * @param upperBounds 至多 256 个严格递增的有限上界，注册时复制，允许为空。
     * @return 用于记录观测值的新直方图。
     * @throws IllegalArgumentException 名称无效、任一名称冲突或上界不合法。
     * @throws IllegalStateException 注册表已满。
     */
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

    /**
     * 固定成员集合后逐项采样，采样期间各指标仍可独立更新。
     *
     * @return 按注册顺序排列且不随后续更新变化的快照。
     */
    public func snapshot(): RegistrySnapshot {
        synchronized(gate) {
            RegistrySnapshot(Array<MetricSample>(instruments.size, { i => instruments[i].sample() }))
        }
    }
}
