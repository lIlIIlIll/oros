package oros_linux

import std.collection.ArrayList
import std.sync.Monitor

foreign {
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
public class LinuxProbe {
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

    public let invalidAuthentication: Bool
    public let initialPosition: Int64
    public let escapeInvoke: Bool
    let workers: Int32

    private let gate = Monitor()

    /* Native gate round. */
    private var phase: Int32 = 0
    private var target: Option<CPointer<Unit>> = None

    /* Managed windows of this round. */
    private var points: Array<Int32> = []
    private var hits: Array<Bool> = []
    private var releases: Array<Bool> = []

    private var corrupt: Int32 = 0
    private var authorityFailure: Option<Error> = None
    private var completionAllocationFailure: Option<Exception> = None
    private var completionAllocationBlocked = false
    private var completionAllocationCheckCount: Int64 = 0
    private var admissionStopped = false
    private var streamTraceLevel: Int32 = 0
    private let streamEvents = ArrayList<String>()

    public init(invalidAuthentication!: Bool = false, initialPosition!: Int64 = 0, escapeInvoke!: Bool = false,
        workers!: Int32 = 1) {
        this.invalidAuthentication = invalidAuthentication
        this.initialPosition = initialPosition
        this.escapeInvoke = escapeInvoke
        this.workers = workers
    }

    func recordStreamEvent(key: Int64, stage: String, bytes: Int64, iterations: Int64): Unit {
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
                }
            }
        }
    }

    func submitStream(key: Int64, size: Int64, native: CPointer<Unit>, request: CPointer<Unit>): Int32 {
        synchronized(gate) {
            let submitted = unsafe { ol_stream_submit(native, request) }
            if (submitted == 0 && streamTraceLevel > 0) {
                streamEvents.add("${key}:enqueue:bytes=${size}:iterations=0")
            }
            submitted
        }
    }

    public func rejectNextCompletion(mode: Int32): Unit {
        synchronized(gate) { corrupt = mode }
    }

    func takeCorruption(): Int32 {
        synchronized(gate) {
            let mode = corrupt
            corrupt = 0
            mode
        }
    }

    public func failNextAuthority(error: Error): Unit {
        synchronized(gate) { authorityFailure = Some(error) }
    }

    func takeAuthorityFailure(): Option<Error> {
        synchronized(gate) {
            let failure = authorityFailure
            authorityFailure = None
            failure
        }
    }

    /* Refuses every later completion-storage reservation until cleared. */
    public func refuseFutureCompletionAllocations(error: Exception): Unit {
        synchronized(gate) {
            completionAllocationFailure = Some(error)
            completionAllocationBlocked = true
        }
    }

    public func failCompletionAllocationAfterNativeFailure(error: Exception): Unit {
        synchronized(gate) { completionAllocationFailure = Some(error) }
    }

    func nativeAllocationFailed(): Unit {
        synchronized(gate) { completionAllocationBlocked = completionAllocationFailure.isSome() }
    }

    func checkCompletionAllocation(): Unit {
        let failure = synchronized(gate) {
            completionAllocationCheckCount++
            if (completionAllocationBlocked) { completionAllocationFailure } else { Option<Exception>.None }
        }
        if (let Some(error) <- failure) { throw error }
    }

    public prop completionAllocationChecks: Int64 {
        get() { synchronized(gate) { completionAllocationCheckCount } }
    }

    public func clearCompletionAllocationFailure(): Unit {
        synchronized(gate) {
            completionAllocationBlocked = false
            completionAllocationFailure = None
        }
    }

    func markAdmissionStopped(): Unit {
        synchronized(gate) {
            admissionStopped = true
            gate.notifyAll()
        }
    }

    func waitAdmissionStopped(): Unit {
        synchronized(gate) {
            while (!admissionStopped) {
                if (!gate.wait(timeout: Duration.second * 5)) {
                    throw IllegalStateException("Notification disconnect did not stop admission")
                }
            }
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
            points = windows.toArray()
            hits = Array<Bool>(points.size, repeat: false)
            releases = Array<Bool>(points.size, repeat: false)
            gate.notifyAll()
        }
    }

    /* Arms the native gate on the first staged request of this round. */
    func stage(req: CPointer<Unit>): Unit {
        synchronized(gate) {
            if (phase > 0 && phase <= AfterIO && target.isNone()) {
                if (unsafe { ol_request_gate_arm(req, phase) } != 0) { throw IllegalStateException("Gate arm failed") }
                target = Some(req)
                gate.notifyAll()
            }
        }
    }

    /* Managed window: parks the calling thread until this window is released. */
    func pause(point: Int32): Unit {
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

    /* Waits for the native gate point of this round to be reached. */
    public func waitHit(): Unit {
        let point = synchronized(gate) { phase }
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
            let req = synchronized(gate) {
                while (target.isNone()) {
                    if (!gate.wait(timeout: Duration.second * 5)) { throw IllegalStateException("No request reached the native gate") }
                }
                target.getOrThrow()
            }
            for (_ in 0..5000) {
                if (unsafe { ol_request_gate_wait(req, point, 0) } == 1) { return }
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
        if (let Some(req) <- target) { unsafe { ol_request_gate_release(req) } }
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
        let req = synchronized(gate) { target.getOrThrow() }
        if (unsafe { ol_request_inject_failure(req, status) } != 1) {
            throw IllegalStateException("Failure injection did not win")
        }
    }
}
