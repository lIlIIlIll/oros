package oros_network_soak

import oros.concurrent.spawnScoped
import oros.io.EngineLimits
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.collection.ArrayList
import std.convert.Parsable
import std.env.getStdOut
import std.ref.{CleanupPolicy, WeakRef}
import std.runtime.{gc, getUsedHeapSize}
import std.time.MonoTime

// Only the cycle coordinator touches these weak witnesses. With the formal idle
// interval at most 1,200 new cancellation sources enter a five-minute window.
class ReleasedOwners {
    private var owners = ArrayList<WeakRef<Object>>()

    func observe(owner: Object): Unit {
        if (owners.size >= 2048) { throw IllegalStateException("Weak observation capacity exhausted") }
        owners.add(WeakRef(owner, CleanupPolicy.EAGER))
    }

    func live(): Int64 {
        let remaining = ArrayList<WeakRef<Object>>()
        for (owner in owners) {
            if (owner.value.isSome()) { remaining.add(owner) }
        }
        owners = remaining
        remaining.size
    }
}

private class Mix {
    let h1: H1Load
    let h2: H2Load
    let started = MonoTime.now()
    var cycles = 0i64
    var maxCancel = 0i64

    init(first: H1Load, second: H2Load) {
        h1 = first
        h2 = second
    }

    func snapshot(kind: String): Observation {
        let elapsed = (MonoTime.now() - started).toNanoseconds() / 1000000
        let counters = "${kind} ms=${elapsed} cycles=${cycles} h1=${h1.requests} h2=${h2.requests} " +
            "sse1=${h1.events} sse2=${h2.events} cancels=${h1.cancellations} resets=${h2.cancellations} " +
            "peerResets=${h2.streamResetsObserved} churn=${h1.reconnects} reconnects=${h2.reconnects} " +
            "accepted=${h2.acceptedConnections} active=${h2.activeServerConnections} " +
            "spawned=${h1.spawned + h2.spawned} joined=${h1.joined + h2.joined} maxCancelNs=${maxCancel}"
        Observation(counters, h1.cancellationsTracked, h2.retiredClients)
    }

    func run(seconds: Int64, interval: Int64, idle: Int64): Unit {
        var next = interval * Duration.second
        while (MonoTime.now() - started < seconds * Duration.second) {
            let one = h1.cycle(cycles)
            let two = h2.cycle(cycles)
            if (one > maxCancel) { maxCancel = one }
            if (two > maxCancel) { maxCancel = two }
            sleep(idle * Duration.millisecond)
            cycles++
            if (cycles == 1) { snapshot("READY").report() }
            if (MonoTime.now() - started >= next) {
                snapshot("SAMPLE").report()
                next += interval * Duration.second
            }
        }
    }
}

// Never carry the workload or any strong owner across the terminal scope boundary.
private class Observation {
    let counters: String
    let sources: ReleasedOwners
    let clients: ReleasedOwners

    init(counters: String, sources: ReleasedOwners, clients: ReleasedOwners) {
        this.counters = counters
        this.sources = sources
        this.clients = clients
    }

    func report(): Unit {
        // Reading WeakRef.value temporarily promotes its target. Keep those references
        // off the long-lived coordinator's stack across subsequent collections.
        spawnScoped { writeSample() }.await()
    }

    private func writeSample(): Unit {
        gc(heavy: true)
        let heap = getUsedHeapSize()
        let line = "${counters} heap=${heap} retainedCancellations=${sources.live()} retiredClients=${clients.live()}\n"
        let output = getStdOut()
        output.write(line.toArray())
        output.flush()
    }
}

private func exercise(net: LinuxNetworkEngine, args: Array<String>, seconds: Int64): Mix {
    let h1 = H1Load(net)
    try {
        let h2 = H2Load(net, args[0], args[1], args[2])
        try {
            let mix = Mix(h1, h2)
            if (seconds == 86400) { mix.run(seconds, 300, 250) } else { mix.run(seconds, 2, 100) }
            mix
        } finally { h2.close() }
    } finally { h1.close() }
}

main(args: Array<String>) {
    if (args.size != 4) { throw IllegalArgumentException("Expected CA CERT KEY SECONDS") }
    let seconds = Int64.parse(args[3])
    if (seconds != 86400 && (seconds < 10 || seconds > 300)) {
        throw IllegalArgumentException("Expected a 10..300 second preflight or 86400 seconds")
    }
    let result = spawnScoped {
        // Four steady TCP ends plus a retiring pair and its replacement during churn.
        let streams = LinuxStreamEngine(limits: EngineLimits(131072, 16, 8))
        try {
            let net = LinuxNetworkEngine(streams: streams)
            let mix = try { exercise(net, args, seconds) } finally { net.shutdown() }
            mix.snapshot("FINAL")
        } finally { streams.shutdown() }
    }.await()
    // No terminal marker before both native engines and the owning scope have retired.
    // Allow weak cleanup to finish without promoting any surviving referent between collections.
    for (_ in 0..3) { gc(heavy: true) }
    result.report()
}
