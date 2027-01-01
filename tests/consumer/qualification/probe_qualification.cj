package oros_linux

import oros.io.{EngineLimits, FileViews, ProviderEngine, qualificationLogLine}
import oros.time.{Clock, SystemClock}
import std.collection.ArrayList
import std.sync.Monitor
import std.time.MonoTime

/*
 * Source-bound qualification overlay.
 *
 * Adds, as its own compilation unit, the public probe type, the public gate
 * identifiers and the `...ForProbe` engine entry points. `linux/src/probe.cj`
 * keeps only the package-internal seam, which this unit populates.
 * None of this exists in the shipping package: the adapter there only knows the
 * package-internal `Instrumentation` seam, so an ordinary consumer cannot
 * name a probe, arm a gate or read the completion queue.
 *
 * The failure-injection natives below are compiled only under `OL_TEST_PROBES`
 * (`linux/build_native.sh` omits the macro), so the shipping archive neither
 * defines nor is referenced by them.
 */
foreign {
    func ol_engine_gate_arm(engine: CPointer<Unit>, point: Int32): Int32
    func ol_engine_gate_wait(engine: CPointer<Unit>): Int32
    func ol_engine_gate_release(engine: CPointer<Unit>): Unit
    func ol_engine_hold_wake(engine: CPointer<Unit>, times: Int32): Int32
    func ol_engine_break_notify(engine: CPointer<Unit>): Int32
    func ol_engine_fail_command_wake(engine: CPointer<Unit>): Unit
    func ol_file_fail_next_request(file: CPointer<Unit>, times: Int32): Int32
    func ol_request_synthesise(engine: CPointer<Unit>, request: CPointer<Unit>, status: Int32, count: Int64): Int32
    func ol_request_gate_arm(request: CPointer<Unit>, point: Int32): Int32
    func ol_request_gate_wait(request: CPointer<Unit>, point: Int32, timeout: Int32): Int32
    func ol_request_gate_release(request: CPointer<Unit>): Unit
    func ol_request_inject_failure(request: CPointer<Unit>, status: Int32): Int32
    func ol_trace_set(level: Int32): Unit
}

/*
 * Bounded test instrumentation for the Linux provider.
 *
 * Two kinds of window are supported and can be combined in one round:
 *   - a native gate point, armed on the next staged request, which parks the
 *     worker thread inside the provider;
 *   - managed windows, which park the dispatcher inside the adapter.
 * Both are single-shot and release explicitly. A parked thread holds no engine
 * or request lock, so the scenario keeps driving the other side.
 */
public class LinuxProbe <: Instrumentation {
    public static let BeforeClaim: Int32 = 1
    public static let AfterClaim: Int32 = 2
    public static let AfterIO: Int32 = 4
    public static let BeforeDrain: Int32 = 8
    public static let AfterAck: Int32 = 16
    public static let AfterPublish: Int32 = 32
    public static let BeforeTake: Int32 = 64
    public static let BeforeNativeStop: Int32 = 128
    public static let BeforeBindCommit: Int32 = 256
    public static let BeforeStopNotification: Int32 = 512
    public static let BeforeNativeFree: Int32 = 1024
    public static let AfterEmptyDrain: Int32 = 2048

    private let badAuthentication: Bool
    private let importPosition: Int64
    private let escapeOnInvoke: Bool
    private let workerCount: Int32

    public prop invalidAuthentication: Bool { get() { badAuthentication } }
    public prop initialPosition: Int64 { get() { importPosition } }
    public prop workers: Int32 { get() { workerCount } }

    private let gate = Monitor()

    /* Native gate round. */
    private var phase: Int32 = 0
    private var target: Option<CPointer<Unit>> = None
    private var targetRetired = false
    private var nativeRound: UInt64 = 0

    /* Managed windows of this round. */
    private var points: Array<Int32> = []
    private var hits: Array<Bool> = []
    private var releases: Array<Bool> = []

    private var corrupt: Int32 = 0
    private var authorityFailure: Option<Error> = None
    private var admissionStopped = false
    private var shutdownFailure: Option<Exception> = None
    private var shutdownFailurePoint: Int32 = 0
    private var shutdownFollower = false
    private var fileNativeStopRequested = false
    private var fileNativeFreed = false
    private var streamTraceLevel: Int32 = 0
    private let streamEvents = ArrayList<String>()
    private var lastSubmittedBytes: Int64 = 0

    public prop submittedStreamBytes: Int64 {
        get() { synchronized(gate) { lastSubmittedBytes } }
    }

    public init(invalidAuthentication!: Bool = false, initialPosition!: Int64 = 0, escapeInvoke!: Bool = false,
        workers!: Int32 = 1) {
        this.badAuthentication = invalidAuthentication
        this.importPosition = initialPosition
        this.escapeOnInvoke = escapeInvoke
        this.workerCount = workers
    }

    public func recordFileTrace(message: String): Unit { qualificationLogLine(message) }

    public func recordStreamEvent(key: Int64, stage: String, bytes: Int64, iterations: Int64): Unit {
        synchronized(gate) {
            if (streamTraceLevel > 0) {
                streamEvents.add("${key}:${stage}:bytes=${bytes}:iterations=${iterations}")
                if (stage == "public-complete") {
                    let trace = StringBuilder()
                    for (i in 0..streamEvents.size) {
                        if (i > 0) { trace.append(",") }
                        trace.append(streamEvents[i])
                    }
                    println("[stream] copy-trace events=${trace.toString()}")
                    gate.notifyAll()
                }
            }
        }
    }

    /* A caller can return from Operation.await before the provider's witness
     * has been recorded. Serial trace scenarios must wait for the witness, not
     * use the await timestamp as a surrogate for this callback. */
    public func awaitStreamPublicCompletion(key: Int64): Unit {
        let limit = MonoTime.now() + 5 * Duration.second
        let prefix = "${key}:public-complete:"
        synchronized(gate) {
            while (true) {
                for (event in streamEvents) {
                    if (event.startsWith(prefix)) { return }
                }
                let remaining = limit - MonoTime.now()
                if (remaining <= Duration.Zero) { throw IllegalStateException("Missing stream completion witness") }
                gate.wait(timeout: remaining)
            }
        }
    }

    public func submitStream(key: Int64, size: Int64, native: CPointer<Unit>, request: CPointer<Unit>): Int32 {
        synchronized(gate) {
            let submitted = unsafe { ol_stream_submit(native, request) }
            if (submitted == 0) { lastSubmittedBytes = size }
            if (submitted == 0 && streamTraceLevel > 0) {
                streamEvents.add("${key}:enqueue:bytes=${size}:iterations=0")
            }
            submitted
        }
    }

    public func rejectNextCompletion(mode: Int32): Unit {
        synchronized(gate) { corrupt = mode }
    }

    public func takeCorruption(): Int32 {
        synchronized(gate) {
            let mode = corrupt
            corrupt = 0
            mode
        }
    }

    public func failNextAuthority(error: Error): Unit {
        synchronized(gate) { authorityFailure = Some(error) }
    }

    public func takeAuthorityFailure(): Option<Error> {
        synchronized(gate) {
            let failure = authorityFailure
            authorityFailure = None
            failure
        }
    }

    public func markAdmissionStopped(): Unit {
        synchronized(gate) {
            admissionStopped = true
            gate.notifyAll()
        }
    }

    public func waitAdmissionStopped(): Unit {
        synchronized(gate) {
            while (!admissionStopped) {
                if (!gate.wait(timeout: Duration.second * 5)) {
                    throw IllegalStateException("Notification disconnect did not stop admission")
                }
            }
        }
    }

    public func failFileShutdown(failure: Exception, point: Int32): Unit {
        synchronized(gate) {
            if (shutdownFailure.isSome()) { throw IllegalStateException("File shutdown failure is already armed") }
            shutdownFailure = Some(failure)
            shutdownFailurePoint = point
            shutdownFollower = false
        }
    }

    public func takeFileShutdownFailure(point: Int32): Option<Exception> {
        synchronized(gate) {
            if (point != shutdownFailurePoint) { return None }
            let original = shutdownFailure
            shutdownFailure = None
            original
        }
    }

    public func markFileShutdownFollower(): Unit {
        synchronized(gate) { shutdownFollower = true; gate.notifyAll() }
    }

    public func waitFileShutdownFollower(): Bool {
        synchronized(gate) {
            while (!shutdownFollower) {
                if (!gate.wait(timeout: Duration.second * 5)) { return false }
            }
            true
        }
    }

    public func markFileNativeStopRequested(): Unit {
        synchronized(gate) { fileNativeStopRequested = true; gate.notifyAll() }
    }

    public func waitFileNativeStopRequested(): Bool {
        synchronized(gate) {
            while (!fileNativeStopRequested) {
                if (!gate.wait(timeout: Duration.second * 5)) { return false }
            }
            true
        }
    }

    public func markFileNativeFreed(): Unit {
        synchronized(gate) { fileNativeFreed = true; gate.notifyAll() }
    }

    public func wasFileNativeFreed(): Bool { synchronized(gate) { fileNativeFreed } }

    public func waitFileNativeFreed(): Bool {
        synchronized(gate) {
            while (!fileNativeFreed) {
                if (!gate.wait(timeout: Duration.second * 5)) { return false }
            }
            true
        }
    }

    public func trace(level: Int32): Unit {
        synchronized(gate) { streamTraceLevel = level }
        unsafe { ol_trace_set(level) }
    }

    /* Starts a fresh round with one native gate point. */
    public func arm(point: Int32): Unit {
        startRound(point, [])
    }

    /* Starts a fresh round with one managed window. */
    public func armManaged(point: Int32): Unit {
        startRound(0, [point])
    }

    /* Starts a fresh round with several managed windows, released separately. */
    public func armPoints(wanted: Array<Int32>): Unit {
        startRound(0, wanted)
    }

    /* Starts a fresh round with one native gate point and several managed windows. */
    public func armMixed(nativePoint: Int32, managed: Array<Int32>): Unit {
        startRound(nativePoint, managed)
    }

    /*
     * Points at or below AfterIO park the worker inside the provider; the rest
     * park the dispatcher. A single point of the latter kind is just a managed
     * round of one window, so `arm(point)` and `waitHit()` keep working for the
     * simple cases.
     */
    private func startRound(nativePoint: Int32, managed: Array<Int32>): Unit {
        synchronized(gate) {
            let workerPoint = nativePoint > 0 && nativePoint <= AfterIO
            var windows = ArrayList<Int32>()
            if (nativePoint > AfterIO) { windows.add(nativePoint) }
            for (point in managed) { windows.add(point) }
            phase = if (workerPoint) { nativePoint } else { 0 }
            target = None
            targetRetired = false
            nativeRound++
            points = windows.toArray()
            hits = Array<Bool>(points.size, repeat: false)
            releases = Array<Bool>(points.size, repeat: false)
            gate.notifyAll()
        }
    }

    /* Arms the native gate on the first staged request of this round. */
    public func stage(request: CPointer<Unit>): Unit {
        synchronized(gate) {
            if (phase > 0 && phase <= AfterIO && target.isNone() && !targetRetired) {
                if (unsafe { ol_request_gate_arm(request, phase) } != 0) {
                    throw IllegalStateException("Gate arm failed")
                }
                target = Some(request)
                gate.notifyAll()
            }
        }
    }

    public func retire(request: CPointer<Unit>): Unit {
        synchronized(gate) {
            if (let Some(current) <- target) {
                if (unsafe { ol_pointer_equal(request, current) } == 1) {
                    target = None
                    targetRetired = true
                    gate.notifyAll()
                }
            }
        }
    }

    /* Managed window: parks the calling thread until this window is released. */
    public func pause(point: Int32): Unit {
        synchronized(gate) {
            var index = -1
            for (i in 0..points.size) {
                if (points[i] == point) { index = i }
            }
            if (index < 0 || hits[index]) { return }
            hits[index] = true
            gate.notifyAll()
            while (!releases[index]) {
                if (!gate.wait(timeout: Duration.second * 5)) { throw IllegalStateException("Probe timed out") }
            }
        }
    }

    public func afterFileHandoff(): Unit {
        if (!escapeOnInvoke) { return }
        // M25: the sole worker must own A before fault shutdown can enqueue B's higher-priority close.
        waitHit()
        throw IllegalStateException("Injected escape after native handoff")
    }

    /* Waits for the native gate point of this round to be reached. */
    public func waitHit(): Unit {
        let (point, round) = synchronized(gate) { (phase, nativeRound) }
        if (point <= 0) {
            /* A managed-only round: wait for its single window. */
            let first = synchronized(gate) {
                if (points.size == 0) { throw IllegalStateException("No gate is armed") }
                points[0]
            }
            if (!waitHitAt(first)) { throw IllegalStateException("Managed gate timed out") }
            return
        }
        if (point <= AfterIO) {
            synchronized(gate) {
                while (target.isNone() && !targetRetired && nativeRound == round && phase == point) {
                    if (!gate.wait(timeout: Duration.second * 5)) {
                        throw IllegalStateException("No request reached the native gate")
                    }
                }
            }
            for (_ in 0..5000) {
                let hit = synchronized(gate) {
                    if (targetRetired || nativeRound != round || phase != point || target.isNone()) {
                        throw IllegalStateException("The native gate target retired or its round ended")
                    }
                    unsafe { ol_request_gate_wait(target.getOrThrow(), point, 0) } == 1
                }
                if (hit) { return }
                sleep(Duration.millisecond)
            }
            throw IllegalStateException("Native gate timed out")
        }
    }

    /* Waits for one armed managed window; false when the bound expired. */
    public func waitHitAt(point: Int32): Bool {
        synchronized(gate) {
            var index = -1
            for (i in 0..points.size) { if (points[i] == point) { index = i } }
            if (index < 0) { throw IllegalStateException("Point ${point} is not armed") }
            while (!hits[index]) {
                if (!gate.wait(timeout: Duration.second * 5)) { return false }
            }
            true
        }
    }

    /*
     * Releases the whole round: the native gate point (when the round has one)
     * and every managed window of it. This is the single-step form used by the
     * callers that arm one point and release it once.
     */
    public func release(): Unit {
        synchronized(gate) {
            releaseNativeLocked()
            for (i in 0..releases.size) { releases[i] = true }
            gate.notifyAll()
        }
    }

    /*
     * Releases only the native gate point, leaving the managed windows of the
     * round held for their own releaseStep() calls.
     */
    public func releaseNative(): Unit {
        synchronized(gate) { releaseNativeLocked() }
    }

    private func releaseNativeLocked(): Unit {
        if (let Some(request) <- target) { unsafe { ol_request_gate_release(request) } }
        target = None
        phase = 0
        gate.notifyAll()
    }

    /* Releases one managed window and lets its thread continue. */
    public func releaseStep(point: Int32): Unit {
        synchronized(gate) {
            for (i in 0..points.size) {
                if (points[i] == point) {
                    releases[i] = true
                    gate.notifyAll()
                    return
                }
            }
            throw IllegalStateException("Point ${point} is not armed")
        }
    }

    public func injectFailure(status: Int32): Unit {
        synchronized(gate) {
            if (let Some(request) <- target) {
                if (unsafe { ol_request_inject_failure(request, status) } == 1) { return }
            }
            throw IllegalStateException("Failure injection did not win on a live request")
        }
    }
}

/* Qualification-only gate identifiers; the shipping package exports none. */
public class LinuxGate {
    public static let BeforeTake: Int32 = 1
    public static let AfterTake: Int32 = 2
    public static let BeforeWake: Int32 = 4
}

/* Option<LinuxProbe> is not an Option<Instrumentation>; convert explicitly. */
func asInstrument(probe: Option<LinuxProbe>): Option<Instrumentation> {
    match (probe) {
        case Some(p) => Some(p)
        case None => None
    }
}

/* Qualified construction: the shipping constructor has no probe parameter. */
public func linuxEngineWithProbe(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64,
    probe!: Option<LinuxProbe> = None, clock!: Clock = SystemClock()): LinuxEngine {
    LinuxEngine(limits, maxPayloadBytes, nativeBytes, clock, asInstrument(probe),
        ProviderEngine(limits, clock), Option<LinuxTeardown>.None)
}

public func linuxCombinedWithProbe(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64,
    probe!: Option<LinuxProbe> = None, clock!: Clock = SystemClock()): LinuxCombined {
    LinuxCombined(limits, maxPayloadBytes, nativeBytes, clock, asInstrument(probe))
}

/*
 * Qualification entry points attached to the real engines. They reuse the same
 * fields and natives the shipping adapter uses; nothing here is a stand-in, and
 * the shipping package has no equivalent member.
 */
extend LinuxEngine {
    private func onLiveFileProbe<T>(action: (CPointer<Unit>) -> T): T {
        if (let Some(result) <- withLiveFileProbe(action)) { return result }
        throw IllegalStateException("No live Linux file probe")
    }

    public func exitCauseForProbe(): Int32 {
        if (probe.isNone()) { throw IllegalStateException("No Linux probe attached") }
        nativeExitCause().getOrThrow()
    }

    public func waitQueuedForProbe(count: Int32): Unit {
        if (probe.isNone()) { throw IllegalStateException("No Linux probe attached") }
        for (_ in 0..5000) {
            if (metric(LinuxEngineMetric.PendingDone) >= Int64(count)) { return }
            sleep(Duration.millisecond)
        }
        throw IllegalStateException("Completed records did not reach the notification queue")
    }

    public func disconnectForProbe(): Unit {
        if (let Some(p) <- probe) {
            onLiveFileProbe({ _ => () })
            socket.close()
            p.waitAdmissionStopped()
        } else {
            throw IllegalStateException("No Linux probe attached")
        }
    }

    /*
     * Breaks the notification channel at its next wake attempt. Queued
     * completion records are untouched, so the engine must take its documented
     * hard-error path instead of dropping work.
     */
    public func breakNotificationForProbe(): Unit {
        if (onLiveFileProbe({ native => unsafe { ol_engine_break_notify(native) } }) != 0) {
            throw IllegalStateException("Could not break wake channel")
        }
    }

    /* Makes the next `times` wake rounds behave as if the channel were not writable. */
    public func deferWakeForProbe(times: Int32): Unit {
        if (onLiveFileProbe({ native => unsafe { ol_engine_hold_wake(native, times) } }) != 0) {
            throw IllegalStateException("Could not defer wake")
        }
    }

    public func failCommandWakeForProbe(): Unit {
        onLiveFileProbe({ native => unsafe { ol_engine_fail_command_wake(native) } })
    }

    /* Refuses the next `times` native request allocations on this engine's file binding. */
    public func failRequestAllocationForProbe(views: FileViews, times: Int32): Unit {
        let status = onLiveFileProbe({ _ => unsafe { ol_file_fail_next_request(fileFor(views), times) } })
        if (status != 0) {
            throw IllegalStateException("Could not arm request allocation failure")
        }
    }

    /*
     * Enqueues one synthetic completion record for `views` under an arbitrary
     * key. The record is a real native request with a real lifetime but no
     * system call, so the dispatcher must reject it by identity before it reads
     * any count, payload or destination buffer.
     */
    public func synthesiseRecordForProbe(views: FileViews, key: Int64, status: Int32, count: Int64): Unit {
        let size: Int64 = if (count > 0) { count } else { 1 }
        onLiveFileProbe({ native =>
            let request = unsafe { ol_request_new(fileFor(views), 1, 0, size, key) }
            if (unsafe { request.isNull() }) { throw IllegalStateException("Could not create synthetic request") }
            /* On success the completion path owns and destroys the record. */
            if (unsafe { ol_request_synthesise(native, request, status, count) } != 0) {
                unsafe { ol_request_free(request) }
                throw IllegalStateException("Could not synthesise record")
            }
        })
    }

    /*
     * Fixes an engine-level interleaving: the dispatcher's empty-check window
     * or the wake write. The gated native thread does not hold the engine lock,
     * so producers keep running while the scenario drives its own state.
     */
    public func armEngineGate(point: Int32): Unit {
        if (onLiveFileProbe({ native => unsafe { ol_engine_gate_arm(native, point) } }) != 0) {
            throw IllegalStateException("Engine gate already armed")
        }
    }

    /* Waits until the armed engine gate is hit; false when the bound expired. */
    public func awaitEngineGate(): Bool {
        for (_ in 0..5000) {
            let hit = withLiveFileProbe({ native => unsafe { ol_engine_gate_wait(native) } })
            if (hit.isNone()) { return false }
            if (hit.getOrThrow() == 1) { return true }
            sleep(Duration.millisecond)
        }
        false
    }

    public func releaseEngineGate(): Unit {
        withLiveFileProbe({ native => unsafe { ol_engine_gate_release(native) } })
        ()
    }
}
