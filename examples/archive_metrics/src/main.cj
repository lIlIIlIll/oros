package oros_archive_metrics

import oros.archive.{ArchiveLimits, readTar}
import oros.bytes.ByteView
import oros.cache.LruCache
import oros.glob.Glob
import oros.metrics.{Counter, Gauge, Histogram, Registry}
import oros.metrics.prometheus.encodePrometheus
import oros.pool.ResourcePool
import std.fs.{File, OpenMode}

private const MaxBytes: Int64 = 4 * 1024 * 1024

// One extra byte distinguishes exact capacity from an archive too large for this application.
private func readArchive(path: String, scratch: Array<Byte>): ByteView {
    let input = File(path, OpenMode.Read)
    try {
        var used: Int64 = 0
        while (used < scratch.size) {
            let n = input.read(scratch[used..])
            if (n == 0) { return ByteView(scratch).slice(0, used) }
            used += n
        }
        throw IllegalArgumentException("Archive exceeds 4 MiB")
    } finally { input.close() }
}

private class ArchiveScan {
    private let rules = LruCache<String, Glob>(8)
    private let buffers = ResourcePool<Array<Byte>>(1, { => Array<Byte>(MaxBytes + 1, repeat: 0) },
        { bytes => bytes.fill(0) })
    private let registry = Registry(5)
    private let hits: Counter
    private let misses: Counter
    private let active: Gauge
    private let matched: Counter
    private let sizes: Histogram

    init() {
        hits = registry.counter("archive_rule_hits_total")
        misses = registry.counter("archive_rule_misses_total")
        active = registry.gauge("archive_buffers_in_use")
        matched = registry.counter("archive_matched_files_total")
        sizes = registry.histogram("archive_file_bytes", [0, 1024, 65536])
    }

    private func select(pattern: String): Glob {
        if (let Some(rule) <- rules.get(pattern)) {
            hits.add(1)
            return rule
        }
        let rule = Glob(pattern)
        rules.put(pattern, rule)
        misses.add(1)
        rule
    }

    func scan(pattern: String, path: String): Unit {
        let rule = select(pattern)
        let lease = buffers.borrow()
        try {
            active.add(1)
            let data = readArchive(path, lease.value)
            // The borrowed TAR contents never outlive the lease.
            for (entry in readTar(data, ArchiveLimits(4096, MaxBytes, MaxBytes))) {
                if (rule.matches(entry.path)) {
                    matched.add(1)
                    sizes.observe(entry.content.size)
                }
            }
        } finally {
            active.add(-1)
            lease.close()
        }
    }

    func finish(): Unit {
        buffers.close()
        buffers.awaitDrained()
    }

    func report(): String { encodePrometheus(registry.snapshot(), maxBytes: 4096) }
}

main(args: Array<String>): Int64 {
    if (args.size == 0 || args.size % 2 != 0) {
        println("usage: archive_metrics GLOB USTAR [GLOB USTAR ...]")
        return 2
    }
    let scan = ArchiveScan()
    try {
        for (i in 0..args.size:2) { scan.scan(args[i], args[i + 1]) }
    } finally { scan.finish() }
    print(scan.report())
    0
}
