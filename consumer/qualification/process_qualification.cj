package oros_linux

import oros.io.{EngineLimits, IOException}
import std.net.TcpSocket
import std.sync.Monitor

foreign {
    func ol_test_stream_fail_after_prefix(fd: Int32): Int32
    func ol_test_stream_fail_release(fd: Int32): Int32
    func ol_test_proc_wait_wake_error(engine: CPointer<Unit>): Int32
}

/*
 * Qualification build only. Every hook here observes or parks the engine's own
 * callers; none changes what the engine does, and none is reachable from a
 * shipping artifact (see `linux/src/process_qualification.cj`).
 */
const ObserveProcess: Bool = true
private let processGate = Monitor()
private var armed = false
private var toolBeforeSubmit: ?() -> Unit = None

public func beforeToolSubmission(callback: () -> Unit): Unit {
    synchronized(processGate) { toolBeforeSubmit = Some(callback) }
}

func noteToolBeforeSubmit(): Unit {
    let callback = synchronized(processGate) {
        let taken = toolBeforeSubmit
        toolBeforeSubmit = None
        taken
    }
    if (let Some(action) <- callback) { action() }
}
private var armedFailure: Option<Exception> = None
private var armedStreamFault = false
private let descriptors = Array<Int32>(3, repeat: -1)
private var reaped: Int64 = 0
private var pendingCapacity: Option<EngineLimits> = None
private var snapshotCallback: Option<() -> Unit> = None
private var beforeCommitCallback: Option<(Bool) -> Unit> = None
private var afterCommitCallback: Option<(Bool) -> Unit> = None
private var admissionFenced = false
private var shutdownCallers = 0
private var captureTaskExits = 0
/* One-shot injected allocation failure for the per-stage children array. */
private var childrenAllocationFailure: Option<Exception> = None
/* Rollback ledger: what the engine really kept after a refused admission. */
private var rollbackRetained: Int64 = -1
private var rollbackSlots: Int64 = -1
private var rollbackActive = true
private var attachmentFailureCallback: Option<() -> Unit> = None
/* Its own gate: this barrier parks the retiring supervisor, never under the engine gate. */
private let referenceReturnGate = Monitor()
private var holdReferenceReturn = false
private var referenceReturnParked = false
private var referenceReturnReleased = false
/* Its own gate: this barrier parks a coordinator while callers observe it. */
private let captureExitGate = Monitor()
private var holdCaptureExit = false
private var captureExitHeld = false
private var captureExitReleased = false
private var afterWakeSample: Option<(Int32) -> Unit> = None
private var atDispatchEnd: Option<() -> Unit> = None

public func parkProcessWakeFailure(sampled: (Int32) -> Unit, ended: () -> Unit): Unit {
    synchronized(processGate) { afterWakeSample = Some(sampled); atDispatchEnd = Some(ended) }
}

func noteProcessWakeSample(native: CPointer<Unit>, bridge: TcpSocket): Unit {
    let callback = synchronized(processGate) {
        let taken = afterWakeSample
        afterWakeSample = None
        taken
    }
    if (let Some(sample) <- callback) {
        bridge.close()
        sample(unsafe { ol_test_proc_wait_wake_error(native) })
    }
}

func noteProcessDispatchEnded(): Unit {
    let callback = synchronized(processGate) {
        let taken = atDispatchEnd
        atDispatchEnd = None
        taken
    }
    if (let Some(ended) <- callback) { ended() }
}

public func armProcessQualification(failure!: Option<Exception> = None, streamFault!: Bool = false): Unit {
    synchronized(processGate) {
        armed = true
        armedFailure = failure
        armedStreamFault = streamFault
        for (i in 0..descriptors.size) { descriptors[i] = -1 }
        reaped = 0
        admissionFenced = false
        shutdownCallers = 0
        captureTaskExits = 0
        snapshotCallback = None
        beforeCommitCallback = None
        afterCommitCallback = None
        childrenAllocationFailure = None
        rollbackRetained = -1
        rollbackSlots = -1
        rollbackActive = true
        attachmentFailureCallback = None
    }
}

/*
 * One-shot: the next validated snapshot of the caller's stage array runs
 * `callback` on the admitting thread, outside this gate, so a test may replace
 * the source array before submission without changing engine behaviour.
 */
public func afterProcessStageSnapshot(callback: () -> Unit): Unit {
    synchronized(processGate) { snapshotCallback = Some(callback) }
}

/* One-shot: the next admission entering its final commit runs `callback`. */
public func afterProcessBeforeCommit(callback: (Bool) -> Unit): Unit {
    synchronized(processGate) { beforeCommitCallback = Some(callback) }
}

/* One-shot: the next admission that completed its final commit runs `callback`. */
public func afterProcessAfterCommit(callback: (Bool) -> Unit): Unit {
    synchronized(processGate) { afterCommitCallback = Some(callback) }
}

/*
 * One-shot stream-authority replacement. The engine asks for its required
 * `EngineLimits` once per construction, so a test can supply an exact capacity
 * that would be illegal to publish as a tuning knob.
 */
public func armProcessIOCapacity(limits: EngineLimits): Unit {
    synchronized(processGate) {
        if (pendingCapacity.isSome()) {
            throw IllegalStateException("Process I/O capacity is already armed")
        }
        pendingCapacity = Some(limits)
    }
}

func processIOCapacity(defaults: EngineLimits): EngineLimits {
    var selected: Option<EngineLimits> = None
    synchronized(processGate) {
        selected = pendingCapacity
        pendingCapacity = None
    }
    selected.getOrDefault({ => defaults })
}

/*
 * Breaks the completion wake socket of whichever stream driver most recently
 * started. The process engine constructs its own driver, so this reaches the
 * process pipes; the shipping core has no such entry point at all.
 */
public func breakProcessStreamCompletionForQualification(): Int32 {
    disconnectStreamCompletionForQualification()
}

/*
 * Called under the real engine gate immediately after a refused admission
 * released its session, and before the original setup failure is re-raised.
 * The three values are what the engine actually holds; nothing is invented.
 */
func noteProcessRollback(retainedBytes: Int64, slots: Int64, resultActive: Bool): Unit {
    synchronized(processGate) {
        rollbackRetained = retainedBytes
        rollbackSlots = slots
        rollbackActive = resultActive
        processGate.notifyAll()
    }
}

public func processRollbackLedger(): (Int64, Int64, Bool) {
    synchronized(processGate) { (rollbackRetained, rollbackSlots, rollbackActive) }
}

/*
 * Waits for real reaps to be reported by the dispatcher. This is the only
 * timing-free proof that a direct child actually exited, so a test may gate a
 * shutdown on it instead of racing the child's own writes.
 */
public func waitProcessReaps(count: Int64): Bool {
    synchronized(processGate) {
        while (reaped < count) {
            if (!processGate.wait(timeout: Duration.second * 5)) { return false }
        }
        true
    }
}

/* Reaps observed so far; reading does not disarm the count the way finish does. */
public func processReapCount(): Int64 {
    synchronized(processGate) { reaped }
}

/* Observed descriptors so far; reading them does not disarm the reap count. */
public func processObservedDescriptors(): Array<Int32> {
    synchronized(processGate) { descriptors.clone() }
}

/* One-shot: runs in `checkProcessAttachment` just before the supplied original is thrown. */
public func afterProcessAttachmentFailure(callback: () -> Unit): Unit {
    synchronized(processGate) { attachmentFailureCallback = Some(callback) }
}

func noteProcessDescriptor(channel: Int64, fd: Int32): Unit {
    synchronized(processGate) { if (armed) { descriptors[channel] = fd } }
}

func noteProcessDiscard(fd: Int32, status: Int32): Unit {
    synchronized(processGate) {
        if (armed) { println("[process] raw-close fd=${fd} status=${status}") }
    }
}

/*
 * Channel 1 is where a reading lane starts. A plain arm only proves rollback;
 * an explicit stream-fault arm also makes this file the one place that arms the
 * terminal read and the separate release faults, so no other scenario inherits
 * them.
 */
func checkProcessAttachment(channel: Int64, fd: Int32): Unit {
    if (channel != 1) { return }
    var failure: Option<Exception> = None
    var streamFault = false
    synchronized(processGate) {
        if (armed) {
            failure = armedFailure
            streamFault = armedStreamFault
        }
    }
    if (let Some(error) <- failure) {
        let callback = synchronized(processGate) {
            let taken = attachmentFailureCallback
            attachmentFailureCallback = None
            taken
        }
        if (let Some(action) <- callback) { action() }
        throw error
    }
    if (!streamFault) { return }
    if (unsafe { ol_test_stream_fail_after_prefix(fd) } != 0) {
        throw IllegalStateException("Could not inject the real stdout read failure")
    }
    if (unsafe { ol_test_stream_fail_release(fd) } != 0) {
        throw IllegalStateException("Could not inject the real stdout release failure")
    }
}

func noteProcessReap(): Unit {
    synchronized(processGate) {
        if (armed) {
            reaped++
            processGate.notifyAll()
        }
    }
}

func noteProcessStagesSnapshotted(): Unit {
    let callback = synchronized(processGate) {
        let taken = snapshotCallback
        snapshotCallback = None
        taken
    }
    if (let Some(action) <- callback) { action() }
}

func noteProcessBeforeCommit(capturing: Bool): Unit {
    let callback = synchronized(processGate) {
        let taken = beforeCommitCallback
        beforeCommitCallback = None
        taken
    }
    if (let Some(action) <- callback) { action(capturing) }
}

func noteProcessAfterCommit(capturing: Bool): Unit {
    let callback = synchronized(processGate) {
        let taken = afterCommitCallback
        afterCommitCallback = None
        taken
    }
    if (let Some(action) <- callback) { action(capturing) }
}

/* Called with the engine gate held: it may only count and wake waiters. */
func noteProcessCaptureTaskExited(): Unit {
    synchronized(processGate) {
        captureTaskExits++
        processGate.notifyAll()
    }
}

/*
 * Outside the engine gate, on every `completeCapture` path, between publishing
 * the caller's result and the coordinator's last action. Only an armed test
 * parks here, which is what separates "the result is visible" from "the task
 * actually exited" and from "the session reference was dropped".
 */
func noteProcessBeforeCaptureExit(): Unit {
    synchronized(captureExitGate) {
        if (!holdCaptureExit) { return }
        holdCaptureExit = false
        captureExitHeld = true
        captureExitGate.notifyAll()
        while (!captureExitReleased) {
            if (!captureExitGate.wait(timeout: Duration.second * 30)) { return }
        }
    }
}

/*
 * One-shot: the next admission that already reserved its real buffers and its
 * native arena throws `error` instead of allocating the per-stage children.
 * The object identity is preserved, so the caller can prove nothing rewrote it.
 */
public func failNextProcessChildrenAllocation(error: Exception): Unit {
    synchronized(processGate) {
        if (childrenAllocationFailure.isSome()) {
            throw IllegalStateException("Process children allocation failure is already armed")
        }
        childrenAllocationFailure = Some(error)
    }
}

func checkProcessChildrenAllocation(): Unit {
    var failure: Option<Exception> = None
    synchronized(processGate) {
        failure = childrenAllocationFailure
        childrenAllocationFailure = None
    }
    if (let Some(error) <- failure) { throw error }
}

/*
 * Outside the engine gate, in the retiring supervisor after the real capture
 * task join and before the session reference is dropped. Only an armed test
 * parks here, which separates "capture task exited" from "session reusable".
 */
func noteProcessBeforeReferenceReturn(): Unit {
    synchronized(referenceReturnGate) {
        if (!holdReferenceReturn) { return }
        holdReferenceReturn = false
        referenceReturnParked = true
        referenceReturnGate.notifyAll()
        while (!referenceReturnReleased) {
            if (!referenceReturnGate.wait(timeout: Duration.second * 30)) { return }
        }
    }
}

public func armProcessReferenceReturnHold(): Unit {
    synchronized(referenceReturnGate) {
        holdReferenceReturn = true
        referenceReturnParked = false
        referenceReturnReleased = false
    }
}

/* True once the supervisor is parked there, holding no engine gate. */
public func waitProcessReferenceReturnHeld(): Bool {
    synchronized(referenceReturnGate) {
        while (!referenceReturnParked) {
            if (!referenceReturnGate.wait(timeout: Duration.second * 5)) { return false }
        }
        true
    }
}

public func resumeProcessReferenceReturn(): Unit {
    synchronized(referenceReturnGate) {
        referenceReturnReleased = true
        referenceReturnGate.notifyAll()
    }
}

public func armProcessCaptureExitHold(): Unit {
    synchronized(captureExitGate) {
        holdCaptureExit = true
        captureExitHeld = false
        captureExitReleased = false
    }
}

/* True once the coordinator is parked at that barrier, holding no engine gate. */
public func waitProcessCaptureExitHeld(): Bool {
    synchronized(captureExitGate) {
        while (!captureExitHeld) {
            if (!captureExitGate.wait(timeout: Duration.second * 5)) { return false }
        }
        true
    }
}

public func resumeProcessCaptureExit(): Unit {
    synchronized(captureExitGate) {
        captureExitReleased = true
        captureExitGate.notifyAll()
    }
}

func noteProcessShutdownCaller(): Unit {
    synchronized(processGate) {
        shutdownCallers++
        processGate.notifyAll()
    }
}

func noteProcessAdmissionFenced(): Unit {
    synchronized(processGate) {
        admissionFenced = true
        processGate.notifyAll()
    }
}

public func waitProcessAdmissionFenced(): Bool {
    synchronized(processGate) {
        while (!admissionFenced) {
            if (!processGate.wait(timeout: Duration.second * 5)) { return false }
        }
        true
    }
}

public func waitProcessShutdownCallers(count: Int64): Bool {
    synchronized(processGate) {
        while (shutdownCallers < count) {
            if (!processGate.wait(timeout: Duration.second * 5)) { return false }
        }
        true
    }
}

/* Non-disarming: how many capture task joins have been observed so far. */
public func processCaptureTaskExitCount(): Int64 {
    synchronized(processGate) { captureTaskExits }
}

public func waitProcessCaptureTaskExits(count: Int64): Bool {
    synchronized(processGate) {
        while (captureTaskExits < count) {
            if (!processGate.wait(timeout: Duration.second * 5)) { return false }
        }
        true
    }
}

/* Release faults are armed per descriptor; a stale arm would poison the next case. */
public func clearProcessStreamFaults(): Unit {
    synchronized(processGate) { armedStreamFault = false }
}

public func finishProcessQualification(): (Array<Int32>, Int64) {
    synchronized(processGate) {
        let result = (descriptors.clone(), reaped)
        armed = false
        armedFailure = None
        armedStreamFault = false
        result
    }
}

/*
 * The last observed fault, for a test that must compare two shutdown callers.
 * The engine never reads this; it exists so a caller can name what it saw.
 */
public func processShutdownFaultOf(error: Exception): (Int32, Int32, Int64) {
    if (let Some(io) <- (error as IOException)) { return (io.kind.statusCode, io.nativeStatus, io.transferred) }
    (0, 0, 0)
}
