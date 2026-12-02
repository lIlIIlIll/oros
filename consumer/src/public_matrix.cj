package oros_consumer

import oros.bytes.ByteView
import oros.time.*
import oros.concurrent.*
import oros.io.*
import oros_linux.*
import std.collection.ArrayList
import std.sync.Monitor

// ---------------------------------------------------------------------------
// M18 / PR18 — a deliberately incompatible independent adapter.
//
// It is written against the public extension surface only, so it cannot read
// production host internals. It declares that it serves positioned reads and
// then executes sequential reads: the absolute offset is ignored and the shared
// cursor advances. The host is not required to introspect provider I/O; the
// violation is located by the conformance trace over the public trajectory
// (accepted prefix, delivered data, reported cursor) plus the adapter's own
// record of what it executed. It must not be reachable as Busy (capacity
// masking) and must not pass as a silent downgrade.
//
// Two controls keep the verdict falsifiable: a compliant adapter on the same
// public surface must not be flagged, and the real Linux leaf provider must
// keep the shared cursor for a positioned read.
// ---------------------------------------------------------------------------
class ConformanceTrace {
    private let gate = Monitor()
    private var entries = ArrayList<String>()

    func record(entry: String): Unit {
        synchronized(gate) { entries.add(entry) }
    }

    func admissions(): Int64 { synchronized(gate) { entries.size } }

    func defect(): Option<String> {
        synchronized(gate) {
            for (entry in entries) {
                if (entry == "declared=readAt executed=read") {
                    return Some("declared-positioned-read-executed-sequentially")
                }
            }
            None
        }
    }
}

func serveRead(destination: Array<Byte>, capacity: Int64, at: Int64, trace: ConformanceTrace,
    executed: String): Int64 {
    var count = capacity
    if (count > destination.size) { count = destination.size }
    if (count > 2) { count = 2 }
    var index: Int64 = 0
    while (index < count) {
        let value: Byte = if (at + index == 0) { 0x61 } else { 0x62 }
        destination[index] = value
        index++
    }
    trace.record("declared=readAt executed=${executed}")
    count
}

class SequentialReadAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let trace: ConformanceTrace
    private var cursor: Int64 = 0

    init(host: ProviderHost, trace: ConformanceTrace) {
        this.host = host
        this.trace = trace
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case ReadAt(_, destination, capacity) =>
                // The declared absolute offset is ignored; the shared cursor moves.
                let count = serveRead(destination, capacity, cursor, trace, "read")
                cursor += count
                host.publish(admitted.admission, Completion(0, transferred: count, value: count), true)
            case Position => host.publish(admitted.admission, Completion(0, value: cursor), true)
            case Close => host.publish(admitted.admission, Completion(0), true)
            case _ => host.publish(admitted.admission, Completion(5), true)
        }
    }

    public func shutdown(): Unit {}
}

class CompliantReadAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let trace: ConformanceTrace
    private var cursor: Int64 = 0

    init(host: ProviderHost, trace: ConformanceTrace) {
        this.host = host
        this.trace = trace
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case ReadAt(offset, destination, capacity) =>
                let count = serveRead(destination, capacity, offset, trace, "readAt")
                host.publish(admitted.admission, Completion(0, transferred: count, value: count), true)
            case ReadSeq(destination, capacity) =>
                let count = serveRead(destination, capacity, cursor, trace, "read")
                cursor += count
                host.publish(admitted.admission, Completion(0, transferred: count, value: count), true)
            case Position => host.publish(admitted.admission, Completion(0, value: cursor), true)
            case Close => host.publish(admitted.admission, Completion(0), true)
            case _ => host.publish(admitted.admission, Completion(5), true)
        }
    }

    public func shutdown(): Unit {}
}

class DeclaredPositionedBinding <: ProviderBinding {
    private let trace: ConformanceTrace
    private let compliant: Bool

    init(trace: ConformanceTrace, compliant: Bool) {
        this.trace = trace
        this.compliant = compliant
    }

    public func attach(host: ProviderHost): AttachedProvider {
        if (compliant) { CompliantReadAdapter(host, trace) } else { SequentialReadAdapter(host, trace) }
    }
}

// A non-zero native-byte reservation would let capacity pressure masquerade as
// the contract verdict, so the reservation stays at zero for this fixture.
func m18Negative(clock: Clock): Unit {
    let trace = ConformanceTrace()
    let engine = ProviderEngine(EngineLimits(2048, 2, 2), clock)
    try {
        let views = engine.bindFile(DeclaredPositionedBinding(trace, false),
            CapabilitySet(CapabilitySet.FileOperations, 4096, 0))
        let destination = Array<Byte>(2, repeat: 0x58)
        let first = spawnScoped {
            let before = views.direct.position()
            var transferred: Int64 = -1
            try {
                transferred = views.direct.readAt(3, destination)
            } catch (e: IOException) {
                require(e.kind != IOErrorKind.Busy, "assembly defect was masked by Busy")
                throw e
            }
            (before, transferred, views.direct.position())
        }.await()
        require(first[1] == 2, "declared positioned read did not report its accepted prefix")
        require(destination[0] == 0x61 && destination[1] == 0x62, "declared positioned read did not deliver its data")
        require(first[0] == 0 && first[2] == 2, "a declared positioned read moved the shared cursor")
        let defect = trace.defect()
        require(defect.isSome(), "declared positioned read was not located as sequential")
        require(defect.getOrThrow() == "declared-positioned-read-executed-sequentially", "wrong defect identity")
        let second = Array<Byte>(1, repeat: 0x58)
        let again = spawnScoped {
            let before = views.direct.position()
            var transferred: Int64 = -1
            try {
                transferred = views.direct.readAt(5, second)
            } catch (e: IOException) {
                require(e.kind != IOErrorKind.Busy, "second admission was refused for capacity")
                throw e
            }
            (before, transferred, views.direct.position())
        }.await()
        require(again[1] == 1, "second positioned read was not served")
        require(again[0] == 2 && again[2] == 3, "second positioned read did not advance the shared cursor")
        require(trace.admissions() == 2 && trace.defect().isSome(),
            "assembly violation was not located on every admission")
        println("[public] m18 case=incompatible declared=positioned executed=sequential " +
            "cursor=${first[0]}->${first[2]} transferred=${first[1]} defect=${defect.getOrThrow()} " +
            "locatedBy=conformance-trace maskedByBusy=false admissions=${trace.admissions()}")
    } finally {
        engine.shutdown()
    }
}

func m18Positive(clock: Clock): Unit {
    let trace = ConformanceTrace()
    let engine = ProviderEngine(EngineLimits(2048, 2, 2), clock)
    try {
        let views = engine.bindFile(DeclaredPositionedBinding(trace, true),
            CapabilitySet(CapabilitySet.FileOperations, 4096, 0))
        let destination = Array<Byte>(2, repeat: 0x58)
        let observed = spawnScoped {
            let before = views.direct.position()
            views.direct.readAt(3, destination)
            (before, views.direct.position())
        }.await()
        require(destination[0] == 0x62 && destination[1] == 0x62, "compliant positioned read lost its data")
        require(observed[0] == 0 && observed[1] == 0, "compliant positioned read moved the shared cursor")
        require(trace.defect().isNone(), "conformance trace flagged a compliant adapter")
        println("[public] m18 case=compliant cursor=${observed[0]}->${observed[1]} defect=none")
    } finally {
        engine.shutdown()
    }
}

// Positive Linux candidate: the real leaf provider must serve a positioned read
// without moving the shared cursor. This is the same rule the incompatible
// fixture violates, evaluated against production code rather than a fake.
func m18LinuxPositive(aPath: String, clock: Clock): Unit {
    let engine = LinuxEngine(EngineLimits(2048, 2, 2), 2, 2048, clock: clock)
    try {
        let views = engine.openExisting(aPath)
        let before = spawnScoped { views.direct.position() }.await()
        let destination = Array<Byte>(1, repeat: 0x58)
        let transferred = spawnScoped { views.direct.readAt(0, destination) }.await()
        let after = spawnScoped { views.direct.position() }.await()
        require(transferred == 1, "Linux positioned read did not transfer")
        require(before == after, "Linux positioned read moved the shared cursor")
        println("[public] m18 case=linux-leaf cursor=${before}->${after} transferred=${transferred} defect=none")
    } finally {
        engine.shutdown()
    }
}

func runM18(aPath: String, clock: Clock): Unit {
    m18Negative(clock)
    m18Positive(clock)
    m18LinuxPositive(aPath, clock)
}

// ---------------------------------------------------------------------------
// M26 / PR28 — the production BufferedWriter must drain, then close the owned
// target, and prefer the original program error over an earlier I/O failure.
// Counters and exception identity prove single release and error precedence.
//
// The sink is an ordinary public Writer/Flusher/Resource implementation; no
// closure-injected wrapper or Linux provider is involved.
// ---------------------------------------------------------------------------
class DoubleFaultSink <: Writer & Flusher & Resource {
    private let gate = Monitor()
    private var writes: Int64 = 0
    private var releases: Int64 = 0
    private var closed = false
    private let fault: Exception

    init(fault: Exception) { this.fault = fault }

    public func write(source: ByteView): Int64 {
        synchronized(gate) { writes++ }
        throw IOException(IOErrorKind.Other, 0)
    }

    public func flush(): Unit {}

    public func isClosed(): Bool { synchronized(gate) { closed } }

    public func close(): Unit {
        synchronized(gate) {
            releases++
            closed = true
        }
        throw fault
    }

    func writeAttempts(): Int64 { synchronized(gate) { writes } }

    func releaseCount(): Int64 { synchronized(gate) { releases } }
}

class DrainProgramFaultSink <: Writer & Flusher & Resource {
    private let gate = Monitor()
    private var releases: Int64 = 0
    private var closed = false
    private let fault: Exception

    init(fault: Exception) { this.fault = fault }

    public func write(source: ByteView): Int64 { throw fault }

    public func flush(): Unit {}

    public func isClosed(): Bool { synchronized(gate) { closed } }

    public func close(): Unit {
        synchronized(gate) {
            releases++
            closed = true
        }
    }
    func releaseCount(): Int64 { synchronized(gate) { releases } }
}

func m26DoubleFault(): Unit {
    let fault = IllegalArgumentException("owned target release failed")
    let sink = DoubleFaultSink(fault)
    let writer = BufferedWriter(sink, capacity: 4, leaveOpen: false)
    let body: Array<Byte> = [0x61, 0x62]
    require(writer.write(ByteView(body)) == 2, "wrapper did not accept buffered bytes")
    require(writer.bufferedBytes == 2, "wrapper did not retain the accepted bytes")
    var observed: Option<Exception> = None
    try {
        writer.close()
    } catch (e: Exception) {
        observed = Some(e)
    }
    require(observed.isSome(), "close published no result")
    require(refEq(observed.getOrThrow(), fault), "close did not publish the original program exception")
    require(sink.releaseCount() == 1, "close did not release the owned target exactly once")
    require(sink.writeAttempts() == 1, "close replayed the failed drain")
    require(writer.isClosed() && writer.bufferedBytes == 0, "close did not end in Closed with empty pending")
    expectIO(IOErrorKind.Closed, 0, { => writer.write(ByteView(body)); () })
    writer.close()
    require(sink.releaseCount() == 1, "second close released the owned target again")
    println("[public] m26 case=double-fault drain=io-failure release=program-error released=${sink.releaseCount()} " +
        "drain-attempts=${sink.writeAttempts()} raised=original-identity closed=true")
}

func m26DrainProgramFault(): Unit {
    let fault = IllegalArgumentException("drain raised a program error")
    let sink = DrainProgramFaultSink(fault)
    let writer = BufferedWriter(sink, capacity: 4, leaveOpen: false)
    let body: Array<Byte> = [0x61, 0x62]
    require(writer.write(ByteView(body)) == 2, "wrapper did not accept buffered bytes")
    var observed: Option<Exception> = None
    try {
        writer.close()
    } catch (e: Exception) {
        observed = Some(e)
    }
    require(observed.isSome(), "close published no result")
    require(refEq(observed.getOrThrow(), fault), "close did not publish the drain's original program exception")
    require(sink.releaseCount() == 1, "close skipped or repeated the release after a drain program error")
    require(writer.isClosed(), "close did not end in Closed after a drain program error")
    println("[public] m26 case=drain-program-error released=${sink.releaseCount()} " +
        "raised=original-identity closed=true")
}

func runM26(): Unit {
    m26DoubleFault()
    m26DrainProgramFault()
}

// ---------------------------------------------------------------------------
// M33 / PR35 — pre-cancelled close, healthy abort, and abort upgrading a close
// with no latched cause or an already latched cause, through both facades.
//
// Each cohort uses its own two-binding engine (a and b opened from the given
// fixture paths) and runs the async facade against the first binding and the
// direct facade against the second, so no binding slot is reused while a
// retired request may still be settling. Each resource is released once; the
// actual count is read from the native `bound file released` trace (eight
// lines for four cohorts), never from a fixture-side constant.
// ---------------------------------------------------------------------------
func expectClosed(target: FileViews): Unit {
    require(target.direct.isClosed() && target.async.isClosed(), "resource did not reach Closed")
}

func afterClosed(target: FileViews): Unit {
    spawnScoped {
        target.direct.close()
        target.async.close().await()
        target.direct.abort()
        target.async.abort().await()
    }.await()
    require(target.direct.isClosed(), "calls after Closed reopened the resource")
}

func m33Line(stage: String, facade: String, published: String, old: String): Unit {
    println("[public] m33 case=${stage} facade=${facade} published=${published} old=${old} " +
        "closed=true newclose=unit newabort=unit release=native-bound-file-release")
}

func m33PreCancel(target: FileViews, usingAsync: Bool): String {
    let source = CancellationSource()
    source.cancel()
    let options = IOOptions(token: source.token)
    if (usingAsync) {
        let old = spawnScoped {
            let op = target.async.close(options: options)
            expectIO(IOErrorKind.Cancelled, 0, { => op.await() })
            op
        }.await()
        expectClosed(target)
        afterClosed(target)
        expectIO(IOErrorKind.Cancelled, 0, { => old.await() })
    } else {
        spawnScoped { expectIO(IOErrorKind.Cancelled, 0, { => target.direct.close(options: options) }) }.await()
        expectClosed(target)
        afterClosed(target)
    }
    "cancelled:0"
}

func m33HealthyAbort(target: FileViews, usingAsync: Bool): String {
    spawnScoped {
        if (usingAsync) {
            let old = target.async.abort()
            old.await()
            afterClosed(target)
            old.await()
        } else {
            target.direct.abort()
            afterClosed(target)
        }
    }.await()
    expectClosed(target)
    "success:0"
}

func m33Upgrade(target: FileViews, usingAsync: Bool, hasCause: Bool, p: LinuxProbe, clock: ManualClock): String {
    let started = Latch()
    let observed = Array<Option<Operation<Unit>>>(1, repeat: None)
    p.arm(LinuxProbe.BeforeClaim)
    let closer = spawnScoped {
        let options = if (hasCause) { IOOptions(deadline: Some(clock.now() - Duration.second)) } else { IOOptions() }
        let expected = if (hasCause) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }
        if (usingAsync) {
            let old = target.async.close(options: options)
            observed[0] = Some(old)
            started.open()
            expectIO(expected, 0, { => old.await() })
        } else {
            started.open()
            expectIO(expected, 0, { => target.direct.close(options: options) })
        }
    }
    started.wait()
    p.waitHit()
    let abortInvoked = Latch()
    let abortObservers = Array<Option<Thread>>(1, repeat: None)
    let aborter = spawnScoped {
        if (usingAsync) {
            let op = target.async.abort()
            abortInvoked.open()
            op.await()
        } else {
            abortObservers[0] = Some(Thread.currentThread)
            abortInvoked.open()
            target.direct.abort()
        }
    }
    try {
        abortInvoked.wait()
        if (!usingAsync) { waitUntilObserving(abortObservers) }
    } finally { p.release() }
    closer.await()
    aborter.await()
    expectClosed(target)
    afterClosed(target)
    let expected = if (hasCause) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }
    if (let Some(old) <- observed[0]) {
        // Closed must not rewrite what the old asynchronous observer already saw.
        expectIO(expected, 0, { => old.await() })
    }
    if (hasCause) { "timedout:0" } else { "cancelled:0" }
}

func runM33(aPath: String, bPath: String, p: LinuxProbe, clock: ManualClock): Unit {
    m33PreCancelCohort(aPath, bPath, p, clock)
    m33HealthyAbortCohort(aPath, bPath, p, clock)
    m33UpgradeCohort(aPath, bPath, p, clock, false)
    m33UpgradeCohort(aPath, bPath, p, clock, true)
}

func m33PreCancelCohort(aPath: String, bPath: String, p: LinuxProbe, clock: ManualClock): Unit {
    let engine = linuxEngineWithProbe(EngineLimits(2048, 2, 2), 2, 2048, probe: Some(p), clock: clock)
    try {
        let first = engine.openExisting(aPath)
        let second = engine.openExisting(bPath)
        for (usingAsync in [true, false]) {
            let target = if (usingAsync) { first } else { second }
            let facade = if (usingAsync) { "async" } else { "direct" }
            let published = m33PreCancel(target, usingAsync)
            m33Line("pre-cancel", facade, published, if (usingAsync) { "unchanged" } else { "not-observed" })
        }
    } finally {
        engine.shutdown()
    }
}

func m33HealthyAbortCohort(aPath: String, bPath: String, p: LinuxProbe, clock: ManualClock): Unit {
    let engine = linuxEngineWithProbe(EngineLimits(2048, 2, 2), 2, 2048, probe: Some(p), clock: clock)
    try {
        let first = engine.openExisting(aPath)
        let second = engine.openExisting(bPath)
        for (usingAsync in [true, false]) {
            let target = if (usingAsync) { first } else { second }
            let facade = if (usingAsync) { "async" } else { "direct" }
            let published = m33HealthyAbort(target, usingAsync)
            m33Line("healthy-abort", facade, published, if (usingAsync) { "unchanged" } else { "not-observed" })
        }
    } finally {
        engine.shutdown()
    }
}

func m33UpgradeCohort(aPath: String, bPath: String, p: LinuxProbe, clock: ManualClock, hasCause: Bool): Unit {
    let engine = linuxEngineWithProbe(EngineLimits(2048, 2, 2), 2, 2048, probe: Some(p), clock: clock)
    try {
        let first = engine.openExisting(aPath)
        let second = engine.openExisting(bPath)
        for (usingAsync in [true, false]) {
            let target = if (usingAsync) { first } else { second }
            let facade = if (usingAsync) { "async" } else { "direct" }
            let published = m33Upgrade(target, usingAsync, hasCause, p, clock)
            m33Line(if (hasCause) { "close-upgrade-cause" } else { "close-upgrade" }, facade, published,
                if (usingAsync) { "unchanged" } else { "not-observed" })
        }
    } finally {
        engine.shutdown()
    }
}

func runPublicMatrix(scenario: String, aPath: String, bPath: String, p: LinuxProbe, clock: ManualClock): Bool {
    match (scenario) {
        case "m18" =>
            runM18(aPath, clock)
            true
        case "m26" =>
            runM26()
            true
        case "m33" =>
            runM33(aPath, bPath, p, clock)
            true
        case _ => false
    }
}
