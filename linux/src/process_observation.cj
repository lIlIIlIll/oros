package oros_linux

import oros.io.{IOException, IOErrorKind, IOOptions}
@When[orosProcess == "enabled"]
import oros.process.{ProcessChild, ProcessExit, ProcessStageOutcome, ProcessWaitError}
import oros.time.{Clock, WakeToken}
import std.sync.Monitor

@When[orosProcess == "enabled"]
private class ProcessObserverStop {
    var kind: Int32 = 0
}

@When[orosProcess == "enabled"]
class ProcessObservation<T> {
    private let gate = Monitor()
    private var value: Option<T> = None
    private var failure: Option<Exception> = None
    private var fatal: Option<Error> = None
    private var decided = false

    func succeed(result: T): Unit { settle(Some(result), None, None) }
    func fail(error: Exception): Unit { settle(None, Some(error), None) }
    func fail(error: Error): Unit { settle(None, None, Some(error)) }

    private func settle(value: Option<T>, failure: Option<Exception>, fatal: Option<Error>): Unit {
        synchronized(gate) {
            this.value = value
            this.failure = failure
            this.fatal = fatal
            decided = true
            gate.notifyAll()
        }
    }

    func snapshot(): Option<T> { synchronized(gate) { value } }

    func awaitOwner(): T {
        synchronized(gate) {
            while (!decided) { gate.wait() }
            result()
        }
    }

    func awaitObserver(options: IOOptions, clock: Clock): T {
        let due = options.deadline
        if (let Some(at) <- due) {
            if (!refEq(at.domain, clock.now().domain)) {
                throw IllegalArgumentException("Process deadline belongs to another clock domain")
            }
        }
        synchronized(gate) { if (decided) { return result() } }
        let stopped = ProcessObserverStop()
        let stop: (Int32) -> Unit = { kind =>
            synchronized(gate) {
                if (!decided && stopped.kind == 0) {
                    stopped.kind = kind
                    gate.notifyAll()
                }
            }
        }
        let unregister = options.token.subscribe({ => stop(IOErrorKind.Cancelled) })
        var wake: Option<WakeToken> = None
        try {
            if (let Some(at) <- due) {
                if (clock.now() - at >= Duration.Zero) { stop(IOErrorKind.TimedOut) }
                else { wake = Some(clock.scheduleWake(at, { => stop(IOErrorKind.TimedOut) })) }
            }
            synchronized(gate) {
                while (!decided && stopped.kind == 0) { gate.wait() }
                if (stopped.kind != 0) { throw IOException(stopped.kind, 0) }
                result()
            }
        } finally {
            unregister.unsubscribe()
            if (let Some(active) <- wake) { active.cancelWake() }
        }
    }

    /* All callers hold gate. */
    private func result(): T {
        if (let Some(error) <- failure) { throw error }
        if (let Some(error) <- fatal) { throw error }
        value.getOrThrow()
    }
}

/* Allocated with the stage, before pipe2/spawn. The dispatcher can seal a
 * wait failure without allocating an exception after consuming its record. */
@When[orosProcess == "enabled"]
class ProcessWaitCause {
    private let gate = Monitor()
    private var status: Int32 = 0
    private var failure: Option<ProcessWaitError> = None

    func record(code: Int32): Unit { synchronized(gate) { status = code } }

    func error(): ProcessWaitError {
        synchronized(gate) {
            if (let Some(existing) <- failure) { return existing }
            let original = ProcessWaitError(status)
            failure = Some(original)
            original
        }
    }
}

@When[orosProcess == "enabled"]
class LinuxProcessChild <: ProcessChild {
    let waitCause = ProcessWaitCause()
    private let exit = ProcessObservation<Option<ProcessExit>>()
    private let reapResult = ProcessObservation<Bool>()
    private let clock: Clock
    private var exitSeen = false

    init(clock: Clock) { this.clock = clock }

    public func waitExit(): ProcessExit { requireExit(exit.awaitOwner()) }
    public func waitExit(options!: IOOptions): ProcessExit { requireExit(exit.awaitObserver(options, clock)) }
    public func isReaped(): Bool {
        if (let Some(confirmed) <- reapResult.snapshot()) { confirmed } else { false }
    }
    public func waitReaped(): Unit { if (!reapResult.awaitOwner()) { throw waitCause.error() } }
    public func waitReaped(options!: IOOptions): Unit {
        if (!reapResult.awaitObserver(options, clock)) { throw waitCause.error() }
    }
    func awaitOutcome(): ProcessStageOutcome {
        if (let Some(observed) <- exit.awaitOwner()) { ProcessStageOutcome.Observed(observed) }
        else { ProcessStageOutcome.WaitFailed(waitCause.error()) }
    }

    private func requireExit(outcome: Option<ProcessExit>): ProcessExit {
        if (let Some(observed) <- outcome) { observed } else { throw waitCause.error() }
    }

    func observe(result: ProcessExit): Unit {
        exit.succeed(Some(result))
        exitSeen = true
    }

    func reap(): Unit { reapResult.succeed(true) }

    func loseWait(): Unit {
        if (!exitSeen) { exit.succeed(None) }
        reapResult.succeed(false)
    }
}
