package oros_linux

import oros.io.qualificationLogLine
import std.sync.Monitor

foreign {
    func ol_test_break_wake(engine: CPointer<Unit>): Int32
    func ol_test_stream_wait_queue(engine: CPointer<Unit>, queued: Int32, broken: Int32, timeoutMs: Int32): Int32
    func ol_test_stream_break_completion(engine: CPointer<Unit>): Int32
    func ol_test_exit_barrier_arm(engine: CPointer<Unit>): Int32
    func ol_test_exit_barrier_wait(engine: CPointer<Unit>, timeoutMs: Int32): Int32
    func ol_test_exit_barrier_resume(engine: CPointer<Unit>): Int32
    func ol_test_stream_fail_next_command(engine: CPointer<Unit>): Int32
}

const ObserveLinuxExit: Bool = true
private let exitGate = Monitor()
private var armed = false
private var followerReached = false
private var destroyStage: Int32 = 0
private var released = false
private var startupFailure: Option<Exception> = None
private var fileStartupFailure: Option<Error> = None
private var fileStartupRolledBack = false
private var authorityFailure: Option<Error> = None
private var observedAllocationFailure: Option<Exception> = None
private var streamFaultKey: Int64 = 0
private var streamEngine: Option<CPointer<Unit>> = None
private var streamNotifyStopped = false
private var streamDestroyed = false
private var streamTeardownCaller = false
private var recordFileWake = false
private var wakeFileDriver: Option<LinuxEngine> = None
private var combinedStopped = false
private var observeStreamJoin = false
private var streamJoinPending = false

public func waitStreamQueueForQualification(queued: Int32, broken: Bool): Bool {
    let engine = synchronized(exitGate) { streamEngine.getOrThrow() }
    let fault: Int32 = if (broken) { 1 } else { 0 }
    unsafe { ol_test_stream_wait_queue(engine, queued, fault, 5000) == 1 }
}

public func armStreamJoinForQualification(): Bool {
    let engine = synchronized(exitGate) {
        observeStreamJoin = true
        streamJoinPending = false
        streamEngine.getOrThrow()
    }
    unsafe { ol_test_exit_barrier_arm(engine) == 0 }
}

func noteStreamJoinPending(): Unit {
    synchronized(exitGate) {
        if (observeStreamJoin) {
            streamJoinPending = true
            exitGate.notifyAll()
        }
    }
}

public func waitStreamJoinForQualification(): Bool {
    let engine = synchronized(exitGate) { streamEngine.getOrThrow() }
    if (unsafe { ol_test_exit_barrier_wait(engine, 5000) } != 1) { return false }
    synchronized(exitGate) {
        while (!streamJoinPending) {
            if (!exitGate.wait(timeout: Duration.second * 5)) { return false }
        }
        unsafe { ol_stream_exit_stage(engine) == 1 }
    }
}

public func releaseStreamJoinForQualification(): Unit {
    let engine = synchronized(exitGate) {
        observeStreamJoin = false
        streamEngine.getOrThrow()
    }
    unsafe { ol_test_exit_barrier_resume(engine); () }
}

func noteStreamDestroyDone(): Unit {
    synchronized(exitGate) {
        streamDestroyed = true
        exitGate.notifyAll()
    }
}

public func waitStreamDestroyDoneForQualification(timeoutMs: Int64): Bool {
    synchronized(exitGate) {
        while (!streamDestroyed) {
            if (!exitGate.wait(timeout: Duration.millisecond * timeoutMs)) { return false }
        }
        true
    }
}

func noteStreamTeardownCaller(): Unit {
    synchronized(exitGate) {
        if (streamFaultKey != 0 && !streamTeardownCaller) {
            streamTeardownCaller = true
            eprintln("[qualification] stream shutdown caller waiting")
            exitGate.notifyAll()
        }
    }
}

public func waitStreamTeardownCallerForQualification(): Bool {
    synchronized(exitGate) {
        while (!streamTeardownCaller) {
            if (!exitGate.wait(timeout: Duration.second * 5)) { return false }
        }
        true
    }
}

func noteStreamNotifyFault(): Unit {
    synchronized(exitGate) {
        streamNotifyStopped = true
        /*
         * Same lock as the native traces: this marker is read as a whole line
         * next to an interleaved `[olstream]` record, so a split line would
         * misreport the stop order.
         */
        qualificationLogLine("[qualification] stream notification fault admission=stopped")
        exitGate.notifyAll()
    }
}

public func waitStreamNotifyForQualification(): Bool {
    synchronized(exitGate) {
        while (!streamNotifyStopped) {
            if (!exitGate.wait(timeout: Duration.second * 5)) { return false }
        }
        true
    }
}

public func failStreamCommandForQualification(): Bool {
    let engine = synchronized(exitGate) { streamEngine.getOrThrow() }
    unsafe { ol_test_stream_fail_next_command(engine) == 1 }
}

public func breakStreamWakeForQualification(): Int32 {
    let engine = synchronized(exitGate) { streamEngine.getOrThrow() }
    unsafe { ol_test_break_wake(engine) }
}

public func disconnectStreamCompletionForQualification(): Int32 {
    let engine = synchronized(exitGate) { streamEngine.getOrThrow() }
    unsafe { ol_test_stream_break_completion(engine) }
}

func noteStreamFault(key: Int64): Unit {
    synchronized(exitGate) {
        streamFaultKey = key
        eprintln("[qualification] stream protocol fault key=${key} admission=stopped")
        exitGate.notifyAll()
    }
}

public func waitStreamFaultForQualification(): Int64 {
    synchronized(exitGate) {
        while (streamFaultKey == 0) {
            if (!exitGate.wait(timeout: Duration.second * 5)) { return 0 }
        }
        streamFaultKey
    }
}

func recordStreamAllocationFailure(failure: Exception): Unit {
    synchronized(exitGate) { observedAllocationFailure = Some(failure) }
}

public func takeStreamAllocationFailureForQualification(): Exception {
    synchronized(exitGate) {
        let failure = observedAllocationFailure.getOrThrow()
        observedAllocationFailure = None
        failure
    }
}

public func armStreamAuthorityForQualification(failure: Error): Unit {
    synchronized(exitGate) {
        if (authorityFailure.isSome()) { throw IllegalStateException("Stream authority failure is already armed") }
        authorityFailure = Some(failure)
    }
}

func checkStreamAuthorityPreparation(): Unit {
    let failure = synchronized(exitGate) {
        let stored = authorityFailure
        authorityFailure = None
        stored
    }
    if (let Some(error) <- failure) { throw error }
}

public func armStreamStartupForQualification(failure: Exception): Unit {
    synchronized(exitGate) {
        if (startupFailure.isSome()) { throw IllegalStateException("Stream startup failure is already armed") }
        startupFailure = Some(failure)
    }
}

func noteFileDriverReady(driver: LinuxEngine): Unit {
    synchronized(exitGate) {
        if (startupFailure.isSome()) { eprintln("[qualification] file driver authenticated") }
        if (recordFileWake) { wakeFileDriver = Some(driver) }
    }
}

public func armMixedFileWakeForQualification(): Unit {
    synchronized(exitGate) {
        recordFileWake = true
        wakeFileDriver = None
        streamNotifyStopped = false
        combinedStopped = false
    }
}

public func disconnectMixedFileWakeForQualification(): Unit {
    let file = synchronized(exitGate) {
        let captured = wakeFileDriver
        wakeFileDriver = None
        recordFileWake = false
        captured
    }
    file.getOrThrow().disconnectForProbe()
}

func noteCombinedStopped(): Unit {
    synchronized(exitGate) {
        combinedStopped = true
        exitGate.notifyAll()
    }
}

public func waitCombinedStopForQualification(): Bool {
    synchronized(exitGate) {
        while (!combinedStopped) {
            if (!exitGate.wait(timeout: Duration.second * 5)) { return combinedStopped }
        }
        true
    }
}

public func armFileStartupForQualification(failure: Error): Unit {
    synchronized(exitGate) {
        if (fileStartupFailure.isSome()) { throw IllegalStateException("File startup failure is already armed") }
        fileStartupFailure = Some(failure)
        fileStartupRolledBack = false
    }
}

func checkFileDispatcherStart(): Unit {
    let failure = synchronized(exitGate) {
        let stored = fileStartupFailure
        fileStartupFailure = None
        stored
    }
    if (let Some(error) <- failure) { throw error }
}

func noteFileStartupRolledBack(): Unit {
    synchronized(exitGate) { fileStartupRolledBack = true }
}

public func fileStartupRolledBackForQualification(): Bool {
    synchronized(exitGate) { fileStartupRolledBack }
}

func checkStreamDispatcherStart(engine: CPointer<Unit>): Unit {
    let failure = synchronized(exitGate) {
        let stored = startupFailure
        startupFailure = None
        streamEngine = Some(engine)
        streamDestroyed = false
        stored
    }
    if (let Some(error) <- failure) { throw error }
}

public func armLinuxExitForQualification(): Unit {
    synchronized(exitGate) {
        if (armed) { throw IllegalStateException("Linux exit gate is already armed") }
        armed = true
        followerReached = false
        destroyStage = 0
        released = false
    }
}

func noteCombinedShutdownFollower(): Unit {
    synchronized(exitGate) {
        if (armed) {
            followerReached = true
            exitGate.notifyAll()
        }
    }
}

func holdStreamDestroy(stage: Int32): Unit {
    synchronized(exitGate) {
        if (!armed) { return }
        destroyStage = stage
        exitGate.notifyAll()
        while (!released) {
            if (!exitGate.wait(timeout: Duration.second * 5)) {
                throw IllegalStateException("Timed out waiting to release stream destroy")
            }
        }
        armed = false
    }
}

public func waitCombinedFollowerForQualification(): Bool {
    synchronized(exitGate) {
        while (!followerReached) {
            if (!exitGate.wait(timeout: Duration.second * 5)) { return false }
        }
        true
    }
}

public func waitStreamDestroyForQualification(): Int32 {
    synchronized(exitGate) {
        while (destroyStage == 0) {
            if (!exitGate.wait(timeout: Duration.second * 5)) { return 0 }
        }
        destroyStage
    }
}

public func releaseStreamDestroyForQualification(): Unit {
    synchronized(exitGate) { released = true; exitGate.notifyAll() }
}
