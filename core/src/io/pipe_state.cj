package oros.io

import oros.bytes.ByteView
import oros.concurrent.{CancellationRegistration, RetirementRegistration, TaskScope}
import oros.time.{Clock, MonotonicInstant, WakeToken}
import std.collection.ArrayList
import std.sync.Monitor

/*
 * Asynchronous capability interfaces for the managed pipe. They mirror the
 * synchronous ones but return a stable `Operation`; `consume` and `isClosed`
 * stay immediate because they are pure local state transitions.
 */
public interface AsyncBufferedRead <: AsyncReader {
    func peek(options!: IOOptions): Operation<ByteView>
    func readByte(options!: IOOptions): Operation<Option<Byte>>
    func consume(count: Int64): Unit
}

public interface AsyncByteWriter <: AsyncWriter {
    func writeByte(value: Byte, options!: IOOptions): Operation<Unit>
}

public interface AsyncFlusher <: ClockedIO {
    func flush(options!: IOOptions): Operation<Unit>
}

public interface AsyncWriteShutdown <: ClockedIO {
    func shutdownWrite(options!: IOOptions): Operation<Unit>
}

public interface AsyncResource <: ClockedIO {
    func close(options!: IOOptions): Operation<Unit>
    func abort(): Operation<Unit>
    func isClosed(): Bool
}

/* Direct counterparts: same semantics, the caller's task waits inline. */
public interface DirectBufferedRead <: DirectReader {
    func peek(options!: IOOptions): ByteView
    func readByte(options!: IOOptions): Option<Byte>
    func consume(count: Int64): Unit
}

public interface DirectByteWriter <: DirectWriter {
    func writeByte(value: Byte, options!: IOOptions): Unit
}

public interface DirectFlusher <: ClockedIO {
    func flush(options!: IOOptions): Unit
}

public interface DirectWriteShutdown <: ClockedIO {
    func shutdownWrite(options!: IOOptions): Unit
}

public interface DirectResource <: ClockedIO {
    func close(options!: IOOptions): Unit
    func abort(): Unit
    func isClosed(): Bool
}

/* Anything the pipe must hand back once it stops using it. */
interface Releasable {
    func release(): Unit
}

/*
 * One request's stop sources: host scope, caller token and deadline wake. All
 * three route to the same latch, which is what makes a scope drain, a token
 * cancel and `Operation.requestCancel` indistinguishable to the state machine.
 *
 * Installation and retraction share one lock, so a release that wins the race
 * cannot leave a registration behind: `open` stores its parts only while not
 * retired, and otherwise hands them straight back. The subscriptions themselves
 * run outside this lock because a callback may fire inline and re-enter the
 * pipe latch.
 */
class StopSession <: Releasable {
    private let gate = Monitor()
    private var retired = false
    private var scopePart: Option<RetirementRegistration> = None
    private var tokenPart: Option<CancellationRegistration> = None
    private var wakePart: Option<WakeToken> = None
    private var parentPart: Option<(StopContext, RegistrationToken)> = None

    /*
     * Registers all available stop sources. A scope that already rejects
     * registration has started draining; that is a stop, not a caller error.
     */
    func open(clock: Clock, options: IOOptions, onStop: (Int32) -> Unit): Unit {
        var scopeReg: Option<RetirementRegistration> = None
        var tokenReg: Option<CancellationRegistration> = None
        var wakeReg: Option<WakeToken> = None
        var parentReg: Option<(StopContext, RegistrationToken)> = None
        try {
            parentReg = watchParent(options, onStop)
            if (let Some(scope) <- TaskScope.current()) {
                try {
                    scopeReg = Some(scope.registerIORetirement({ => onStop(IOErrorKind.Cancelled) }))
                } catch (_: IllegalStateException) {
                    /* Draining: the host has already asked this task to stop. */
                    onStop(IOErrorKind.Cancelled)
                }
            }
            tokenReg = Some(options.token.subscribe({ => onStop(IOErrorKind.Cancelled) }))
            if (let Some(due) <- options.deadline) {
                wakeReg = Some(clock.scheduleWake(due, { => onStop(IOErrorKind.TimedOut) }))
            }
        } catch (failure: Exception) {
            drop(scopeReg, tokenReg, wakeReg, parent: parentReg)
            throw failure
        } catch (failure: Error) {
            /* An allocation or similar failure must not strand a registration:
             * the creator's drain would wait on it forever. */
            drop(scopeReg, tokenReg, wakeReg, parent: parentReg)
            throw failure
        }
        let stored = synchronized(gate) {
            if (retired) {
                false
            } else {
                scopePart = scopeReg
                tokenPart = tokenReg
                wakePart = wakeReg
                parentPart = parentReg
                true
            }
        }
        if (!stored) { drop(scopeReg, tokenReg, wakeReg, parent: parentReg) }
    }

    /*
     * Registers a host retirement only: the operation must finish, never abort.
     * Returns whether the host accepted the entry; a draining scope refuses it,
     * and starting work nobody waits for would break the retirement contract.
     */
    func openUnstoppable(onStop: () -> Unit): Bool {
        var scopeReg: Option<RetirementRegistration> = None
        try {
            if (let Some(scope) <- TaskScope.current()) {
                scopeReg = Some(scope.registerIORetirement(onStop))
            }
        } catch (_: IllegalStateException) {
            /* Nothing can join a draining scope; the caller decides what to do. */
            return false
        }
        let stored = synchronized(gate) {
            if (retired) {
                false
            } else {
                scopePart = scopeReg
                true
            }
        }
        if (!stored) {
            drop(scopeReg, Option<CancellationRegistration>.None, Option<WakeToken>.None)
            return false
        }
        true
    }

    /*
     * Adds the caller's stop sources on top of the retirement entry. Kept
     * separate so ownership of the terminal policy is decided before any
     * token or deadline can influence it.
     */
    func watch(clock: Clock, options: IOOptions, onStop: (Int32) -> Unit): Unit {
        var tokenReg: Option<CancellationRegistration> = None
        var wakeReg: Option<WakeToken> = None
        var parentReg: Option<(StopContext, RegistrationToken)> = None
        try {
            parentReg = watchParent(options, onStop, closing: true)
            tokenReg = Some(options.token.subscribe({ => onStop(IOErrorKind.Cancelled) }))
            if (let Some(due) <- options.deadline) {
                wakeReg = Some(clock.scheduleWake(due, { => onStop(IOErrorKind.TimedOut) }))
            }
        } catch (failure: Exception) {
            drop(None, tokenReg, wakeReg, parent: parentReg)
            throw failure
        } catch (failure: Error) {
            drop(None, tokenReg, wakeReg, parent: parentReg)
            throw failure
        }
        let retiredNow = synchronized(gate) {
            if (retired) {
                true
            } else {
                tokenPart = tokenReg
                wakePart = wakeReg
                parentPart = parentReg
                false
            }
        }
        /* A concurrent release already ran, so these parts are ours to drop. */
        if (retiredNow) { drop(None, tokenReg, wakeReg, parent: parentReg) }
    }

    /* Cancels the wake first: it may be waiting for a callback of its own. */
    public func release(): Unit {
        let parts = synchronized(gate) {
            if (retired) { return }
            retired = true
            let saved = (wakePart, tokenPart, scopePart, parentPart)
            wakePart = None
            tokenPart = None
            scopePart = None
            parentPart = None
            saved
        }
        let (wake, token, scope, parent) = parts
        drop(scope, token, wake, parent: parent)
    }

    private func drop(scope: Option<RetirementRegistration>, token: Option<CancellationRegistration>,
        wake: Option<WakeToken>, parent!: Option<(StopContext, RegistrationToken)> = None): Unit {
        if (let Some((context, token)) <- parent) { context.unregister(token) }
        if (let Some(alarm) <- wake) { alarm.cancelWake() }
        if (let Some(registration) <- token) { registration.unsubscribe() }
        if (let Some(registration) <- scope) { registration.retired() }
    }

    private func watchParent(options: IOOptions, onStop: (Int32) -> Unit,
        closing!: Bool = false): Option<(StopContext, RegistrationToken)> {
        if (let Some(context) <- options.inheritedStop()) {
            return Some((context, context.register({ =>
                let kind = options.inheritedKind(ignoreNoDrain: closing)
                if (kind != 0) { onStop(kind) }
            })))
        }
        None
    }

    func parentKind(): Int32 {
        let link = synchronized(gate) { parentPart }
        if (let Some((context, _)) <- link) { return inheritedStopKind(context) }
        0
    }

    func parentState(): Option<StopState> {
        let link = synchronized(gate) { parentPart }
        if (let Some((context, _)) <- link) { return Some(context.state()) }
        None
    }
}

/*
 * One terminal waiter. A close reports the latched stop class; an abort that
 * upgraded a close reports the cleanup outcome, not the old close's drain
 * failure, per §8.5.
 */
class CloseWaiter {
    private let operation: Operation<Unit>
    private let fromAbort: Bool

    init(operation: Operation<Unit>, fromAbort: Bool) {
        this.operation = operation
        this.fromAbort = fromAbort
    }

    func settle(stop: Int32, endpoint: String): Unit {
        if (fromAbort || stop == 0) {
            operation.finishValue(())
        } else {
            /* §8.3: the stop reason rides in `causes`; progress stays zero. */
            let first = IOException(stop, 0)
            operation.finishFailure(IOException(stop, "${endpoint} close stopped", causes: [first]))
        }
    }
}

/*
 * Lifecycle of one endpoint: Open(0) -> Closing(1) -> Closed(2).
 * `isClosed` is true only for Closed. The first terminal call owns the policy:
 * its stop class and its stop sources are latched once and every later call
 * only adds a waiter.
 */
class Terminal {
    var state: Int32 = 0
    var stop: Int32 = 0
    /* Set once an abort owns this terminal, which is not the same as Closing. */
    var aborting = false
    let waiters = ArrayList<CloseWaiter>()
    var session: Option<StopSession> = None
    var joined: Option<ArrayList<StopContext>> = None
}

/*
 * One shared pipe state. Endpoints of both frontends are thin views over this
 * object; there is no per-call task and no operation backlog.
 *
 * Invariants under `gate`: `0 <= count <= ring.size`, `head`/`tail` in range,
 * at most one active request per direction, and every lifecycle marker moves
 * only forward. One coordinator task serves a whole pipe and retires when no
 * request or terminal waiter remains, so an idle pipe owns no task and no call
 * gets a coordinator of its own. A request carrying a deadline schedules one
 * clock wake through `Clock.scheduleWake`, exactly as the provider engine does.
 */
class PipeState {
    /* Not an IOErrorKind: only the repeated-shutdown no-op uses it. */
    private static let ShutdownFinished: Int32 = Int32.Max

    private let gate = Monitor()
    private let ring: Array<Byte>
    private var head: Int64 = 0
    private var tail: Int64 = 0
    private var count: Int64 = 0

    /* Write direction: 0 open, 1 finished normally, 2 finished abnormally. */
    private var writeEnd: Int32 = 0
    private var readAbandoned = false

    private var pendingRead: Option<PendingPipeRead> = None
    private var pendingWrite: Option<PendingPipeWrite> = None
    private let readTerm = Terminal()
    private let writeTerm = Terminal()

    private let clock: Clock
    private var coordinated = false
    private var generation: Int64 = 0

    init(capacity: Int64, clock: Clock) {
        if (capacity <= 0) { throw IllegalArgumentException("Pipe capacity must be positive") }
        ring = Array<Byte>(capacity, repeat: 0)
        this.clock = clock
    }

    func clockSource(): Clock { clock }

    /* ---- coordinator ---- */

    /* Starts the single coordinator lazily; called under gate. */
    private func ensureCoordinator(): Unit {
        if (coordinated) { return }
        coordinated = true
        spawn { coordinate() }
    }

    /*
     * Progress to a stable state, release stop sources, then wait. Every pass
     * settles at most one request per direction, so the inner loop re-runs until
     * nothing moves: a committed terminal (for example a close's normal peer end)
     * therefore wakes a read examined earlier in the same pass.
     *
     * Releases happen with the pipe lock dropped, because an unsubscribe waits
     * for a callback that itself needs that lock. `generation` makes the gap
     * safe: a notify between the two lock regions forces another pass instead
     * of a lost wake.
     */
    private func coordinate(): Unit {
        while (true) {
            let settled = ArrayList<Releasable>()
            var stop = false
            var generation = 0
            synchronized(gate) {
                var moved = true
                while (moved) {
                    moved = false
                    if (progressReadLocked(settled)) { moved = true }
                    if (progressWriteLocked(settled)) { moved = true }
                    if (progressTerminalsLocked(settled)) { moved = true }
                }
                /*
                 * Nothing is outstanding, so the coordinator has no work left:
                 * it retires and `ensureCoordinator` can start a fresh one if a
                 * later close/abort or blocked request needs it. No task may
                 * outlive the work that asked for it.
                 */
                stop = pendingRead.isNone() && pendingWrite.isNone() &&
                    readTerm.waiters.size == 0 && writeTerm.waiters.size == 0
                if (stop) { coordinated = false }
                generation = this.generation
            }
            releaseAll(settled)
            if (stop) { return }
            synchronized(gate) {
                if (this.generation == generation) { gate.wait() }
            }
        }
    }

    /* Stop sources are released outside the pipe lock: unsubscribing waits for
     * a callback that itself needs this lock. */
    private func releaseAll(settled: ArrayList<Releasable>): Unit {
        for (request in settled) { request.release() }
    }

    /* Wakes the coordinator and records that state changed while it released. */
    private func bumpAndNotify(): Unit {
        generation++
        gate.notifyAll()
    }

    /* ---- shared entry checks ---- */

    /* Pure argument errors precede the execution-context check. */
    private func validateEntry(options: IOOptions): Unit {
        if (let Some(due) <- options.deadline) {
            if (!refEq(due.domain, clock.now().domain)) {
                throw IllegalArgumentException("Deadline belongs to another clock domain")
            }
        }
        requireIOScope()
    }

    /* Stop class for a request that is about to be accepted, else 0. */
    private func admissionStop(options: IOOptions, closing!: Bool = false): Int32 {
        let inherited = options.inheritedKind(ignoreNoDrain: closing)
        if (inherited != 0) { return inherited }
        if (options.token.isCancellationRequested) { return IOErrorKind.Cancelled }
        if (let Some(due) <- options.deadline) {
            if (due - clock.now() <= Duration.Zero) { return IOErrorKind.TimedOut }
        }
        0
    }

    /* ---- read side ---- */

    func submitRead(destination: Array<Byte>, options: IOOptions): Operation<Int64> {
        validateEntry(options)
        let hub = StopHub()
        let op = Operation<Int64>.reserveCarried(Some({ kind => hub.stop(kind) }), options.deadline,
            Some(clock), None)
        if (destination.size == 0) {
            /* Empty reads prove local liveness only; stops and peer fate do not apply. */
            var refusal: Int32 = 0
            synchronized(gate) { if (readTerm.state != 0) { refusal = IOErrorKind.Closed } }
            if (refusal != 0) {
                op.finishFailure(IOException(refusal, "Reader is closed"))
            } else {
                op.finishValue(0)
            }
            return op
        }
        let request = PendingPipeRead(destination.size, destination, hub, IntReadCompletion(op))
        hub.install({ kind => latchRead(request, kind) })
        admitRead(request, options)
        op
    }

    func submitPeek(options: IOOptions): Operation<ByteView> {
        validateEntry(options)
        let hub = StopHub()
        let op = Operation<ByteView>.reserveCarried(Some({ kind => hub.stop(kind) }), options.deadline,
            Some(clock), None)
        let request = PendingPipeRead(0, Array<Byte>(0, repeat: 0), hub, ViewReadCompletion(op))
        request.isPeek = true
        hub.install({ kind => latchRead(request, kind) })
        admitRead(request, options)
        op
    }

    func submitReadByte(options: IOOptions): Operation<Option<Byte>> {
        validateEntry(options)
        let hub = StopHub()
        let op = Operation<Option<Byte>>.reserveCarried(Some({ kind => hub.stop(kind) }), options.deadline,
            Some(clock), None)
        let request = PendingPipeRead(0, Array<Byte>(0, repeat: 0), hub, ByteReadCompletion(op))
        request.isByte = true
        hub.install({ kind => latchRead(request, kind) })
        admitRead(request, options)
        op
    }

    /*
     * Stop sources are opened before the slot is taken, so a host cancel or an
     * exhausted deadline that arrives while the pipe has data ready still
     * decides the result. Entry order is preserved by what admission checks,
     * not by when it subscribes: Closed, then Busy, then the stop, then data.
     */
    private func admitRead(request: PendingPipeRead, options: IOOptions): Unit {
        let session = StopSession()
        session.open(clock, options, { kind => request.hub.stop(kind) })
        let settled = ArrayList<Releasable>()
        var refusal: Int32 = 0
        synchronized(gate) {
            if (readTerm.state != 0) {
                refusal = IOErrorKind.Closed
            } else if (pendingRead.isSome()) {
                refusal = IOErrorKind.Busy
            } else {
                refusal = admissionStop(options)
                if (refusal == 0 && request.stopped != 0) { refusal = request.stopped }
                if (refusal == 0) {
                    request.session = Some(session)
                    pendingRead = Some(request)
                    if (!progressReadLocked(settled)) { ensureCoordinator() }
                    bumpAndNotify()
                }
            }
        }
        if (refusal != 0) {
            request.markSettled()
            session.release()
            request.fail(IOException(refusal, "Read refused"))
        }
        releaseAll(settled)
    }

    /* Settles the active read if it can progress; true when state changed. */
    private func progressReadLocked(settled: ArrayList<Releasable>): Bool {
        if (let Some(request) <- pendingRead) {
            if (request.stopped == 0) { request.stopped = request.session.getOrThrow().parentKind() }
            if (request.stopped != 0) {
                pendingRead = None
                request.markSettled()
                settled.add(request)
                bumpAndNotify()
                request.fail(IOException(request.stopped, "Read stopped"))
                return true
            }
            if (count == 0) {
                if (writeEnd == 2) {
                    pendingRead = None
                    request.markSettled()
                    settled.add(request)
                    bumpAndNotify()
                    request.fail(IOException(IOErrorKind.BrokenPipe, "Writer ended abnormally"))
                    return true
                }
                if (writeEnd == 1) {
                    pendingRead = None
                    request.markSettled()
                    settled.add(request)
                    bumpAndNotify()
                    request.complete(0, ByteView.empty, None)
                    return true
                }
                return false
            }
            if (request.isPeek) {
                /*
                 * Zero-copy: producers only append into free space and a
                 * discarded queue stops accepting writes, so this segment stays
                 * intact until the reader's own invalidation action.
                 */
                let run = ring.size - head
                let size = if (count < run) { count } else { run }
                pendingRead = None
                request.markSettled()
                settled.add(request)
                bumpAndNotify()
                request.complete(size, ByteView(ring).slice(head, size), None)
                return true
            }
            if (request.isByte) {
                let value = ring[head]
                advanceHead(1)
                pendingRead = None
                request.markSettled()
                settled.add(request)
                bumpAndNotify()
                request.complete(1, ByteView.empty, Some(value))
                return true
            }
            let want = if (request.destinationSize < count) { request.destinationSize } else { count }
            for (i in 0..want) { request.destination[i] = ring[(head + i) % ring.size] }
            advanceHead(want)
            pendingRead = None
            request.markSettled()
            settled.add(request)
            bumpAndNotify()
            request.complete(want, ByteView.empty, None)
            return true
        }
        false
    }

    /* Latches a stop onto the request that owns this hub, admitted or not. */
    private func latchRead(request: PendingPipeRead, kind: Int32): Unit {
        synchronized(gate) {
            if (request.stopped == 0) {
                request.stopped = kind
                bumpAndNotify()
            }
        }
    }

    private func advanceHead(amount: Int64): Unit {
        head = (head + amount) % ring.size
        count -= amount
        if (count == 0) {
            head = 0
            tail = 0
        }
    }

    func consume(amount: Int64): Unit {
        synchronized(gate) {
            if (amount < 0) { throw IllegalArgumentException("Negative consume") }
            if (readTerm.state != 0) { throw IOException(IOErrorKind.Closed, "Reader is closed") }
            if (amount == 0) { return }
            if (pendingRead.isSome()) { throw IOException(IOErrorKind.Busy, "Read slot is busy") }
            /* Peer fate precedes the exposed-interval check for a real consume. */
            if (writeEnd == 2 || readAbandoned) {
                throw IOException(IOErrorKind.BrokenPipe, "Writer ended abnormally")
            }
            let run = ring.size - head
            let exposed = if (count < run) { count } else { run }
            if (amount > exposed) { throw IllegalArgumentException("Consume past the exposed interval") }
            advanceHead(amount)
            bumpAndNotify()
        }
    }

    /* ---- write side ---- */

    func submitWrite(source: ByteView, options: IOOptions): Operation<Int64> {
        validateEntry(options)
        let hub = StopHub()
        let op = Operation<Int64>.reserveCarried(Some({ kind => hub.stop(kind) }), options.deadline,
            Some(clock), None)
        if (source.size == 0) {
            var refusal: Int32 = 0
            /* A finished write direction rejects even an empty write. */
            synchronized(gate) {
                if (writeTerm.state != 0 || writeEnd != 0) { refusal = IOErrorKind.Closed }
            }
            if (refusal != 0) {
                op.finishFailure(IOException(refusal, "Writer is closed"))
            } else {
                op.finishValue(0)
            }
            return op
        }
        let request = PendingPipeWrite(source, hub, IntWriteCompletion(op))
        hub.install({ kind => latchWrite(request, kind) })
        admitWrite(request, options)
        op
    }

    func submitWriteByte(value: Byte, options: IOOptions): Operation<Unit> {
        validateEntry(options)
        let hub = StopHub()
        let op = Operation<Unit>.reserveCarried(Some({ kind => hub.stop(kind) }), options.deadline,
            Some(clock), None)
        /* One byte rides in the request: writeByte never allocates an array. */
        let request = PendingPipeWrite(ByteView.empty, hub, UnitWriteCompletion(op), byte: Some(value))
        request.isByte = true
        hub.install({ kind => latchWrite(request, kind) })
        admitWrite(request, options)
        op
    }

    func submitFlush(options: IOOptions): Operation<Unit> {
        validateEntry(options)
        let hub = StopHub()
        let op = Operation<Unit>.reserveCarried(Some({ kind => hub.stop(kind) }), options.deadline,
            Some(clock), None)
        let request = PendingPipeWrite(ByteView.empty, hub, UnitWriteCompletion(op))
        request.isFlush = true
        hub.install({ kind => latchWrite(request, kind) })
        admitWrite(request, options)
        op
    }

    private func admitWrite(request: PendingPipeWrite, options: IOOptions): Unit {
        let session = StopSession()
        session.open(clock, options, { kind => request.hub.stop(kind) })
        let settled = ArrayList<Releasable>()
        var refusal: Int32 = 0
        synchronized(gate) {
            /* A finished direction still accepts a no-op flush. */
            if (writeTerm.state != 0 || (writeEnd != 0 && !request.isFlush)) {
                refusal = IOErrorKind.Closed
            } else if (pendingWrite.isSome()) {
                refusal = IOErrorKind.Busy
            } else {
                /* Slot first, then stop; peer fate is checked with the data. */
                refusal = admissionStop(options)
                if (refusal == 0 && request.stopped != 0) { refusal = request.stopped }
                if (refusal == 0 && !request.isFlush && readAbandoned) {
                    refusal = IOErrorKind.BrokenPipe
                }
                if (refusal == 0) {
                    request.session = Some(session)
                    pendingWrite = Some(request)
                    if (!progressWriteLocked(settled)) { ensureCoordinator() }
                    bumpAndNotify()
                }
            }
        }
        if (refusal != 0) {
            request.markSettled()
            session.release()
            request.fail(IOException(refusal, "Write refused"))
        }
        releaseAll(settled)
    }

    private func progressWriteLocked(settled: ArrayList<Releasable>): Bool {
        if (let Some(request) <- pendingWrite) {
            if (request.stopped == 0) { request.stopped = request.session.getOrThrow().parentKind() }
            if (request.stopped != 0) {
                pendingWrite = None
                request.markSettled()
                settled.add(request)
                bumpAndNotify()
                request.fail(IOException(request.stopped, "Write stopped"))
                return true
            }
            /* A finished direction's flush is a no-op and owes nothing to the peer. */
            if (request.isFlush) {
                pendingWrite = None
                request.markSettled()
                settled.add(request)
                bumpAndNotify()
                request.complete(0)
                return true
            }
            if (readAbandoned) {
                pendingWrite = None
                request.markSettled()
                settled.add(request)
                bumpAndNotify()
                request.fail(IOException(IOErrorKind.BrokenPipe, "Reader abandoned"))
                return true
            }
            if (request.isByte) {
                if (count == ring.size) { return false }
                ring[tail] = request.byte.getOrThrow()
                tail = (tail + 1) % ring.size
                count++
                pendingWrite = None
                request.markSettled()
                settled.add(request)
                bumpAndNotify()
                request.complete(1)
                return true
            }
            let room = ring.size - count
            if (room == 0) { return false }
            let accepted = if (request.source.size < room) { request.source.size } else { room }
            for (i in 0..accepted) { ring[(tail + i) % ring.size] = request.source[i] }
            tail = (tail + accepted) % ring.size
            count += accepted
            pendingWrite = None
            request.markSettled()
            settled.add(request)
            bumpAndNotify()
            request.complete(accepted)
            return true
        }
        false
    }

    private func latchWrite(request: PendingPipeWrite, kind: Int32): Unit {
        synchronized(gate) {
            if (request.stopped == 0) {
                request.stopped = kind
                bumpAndNotify()
            }
        }
    }

    /* ---- terminals ---- */

    /*
     * shutdownWrite takes the ordinary write slot: an in-flight write makes it
     * Busy. Acceptance commits a normal end and keeps queued bytes for readers.
     * The host scope participates so a drain cannot lose this call.
     */
    func shutdownWrite(options: IOOptions): Operation<Unit> {
        validateEntry(options)
        let hub = StopHub()
        let session = StopSession()
        session.open(clock, options, { kind => hub.stop(kind) })
        let op = try {
            Operation<Unit>.reserveCarried(Some({ kind => hub.stop(kind) }),
                options.deadline, Some(clock), None)
        } catch (failure: Exception) {
            session.release()
            throw failure
        } catch (failure: Error) {
            session.release()
            throw failure
        }
        var refusal: Int32 = 0
        synchronized(gate) {
            if (writeTerm.state != 0) {
                refusal = IOErrorKind.Closed
            } else if (pendingWrite.isSome()) {
                refusal = IOErrorKind.Busy
            } else if (writeEnd != 0) {
                /* Repeated shutdown is a no-op success. A private sentinel keeps
                 * it distinct from every real kind, including Cancelled (-1). */
                refusal = ShutdownFinished
            } else {
                refusal = admissionStop(options)
                if (refusal == 0) { refusal = hub.latched() }
                if (refusal == 0) {
                    writeEnd = 1
                    bumpAndNotify()
                }
            }
        }
        session.release()
        if (refusal == ShutdownFinished) {
            op.finishValue(())
        } else if (refusal != 0) {
            op.finishFailure(IOException(refusal, "Shutdown refused"))
        } else {
            op.finishValue(())
        }
        op
    }

    /*
     * Writer close: reject new writes, stop the in-flight one, keep the queue.
     * The first call owns the policy; later calls only add a waiter.
     */
    func closeWriter(options: IOOptions): Operation<Unit> {
        validateEntry(options)
        let session = StopSession()
        return terminate(writeTerm, options, session, false, "Writer")
    }

    func closeReader(options: IOOptions): Operation<Unit> {
        validateEntry(options)
        let session = StopSession()
        return terminate(readTerm, options, session, false, "Reader")
    }

    func abortWriter(): Operation<Unit> {
        requireIOScope()
        let session = StopSession()
        return terminate(writeTerm, IOOptions(), session, true, "Writer")
    }

    func abortReader(): Operation<Unit> {
        requireIOScope()
        let session = StopSession()
        return terminate(readTerm, IOOptions(), session, true, "Reader")
    }

    /*
     * Shared terminal entry. `fromAbort` distinguishes the two policies:
     * close latches its own stop class and performs a normal peer end; abort
     * upgrades a live close, latches Cancelled once, and ends abnormally while
     * no normal end has been committed.
     */
    private func terminate(term: Terminal, options: IOOptions, session: StopSession, fromAbort: Bool,
        endpoint: String): Operation<Unit> {
        /*
         * Ownership of the terminal policy is decided inside one critical
         * section, and the stop routing is armed only after winning it. A call
         * that loses the race therefore cannot influence the shared result just
         * because its token fired in between (§8.5).
         */
        let hub = StopHub()
        /*
         * close honours the host's stop (§8.3): a cancelled scope must make the
         * drain report Cancelled while still performing the release. abort is
         * not cancellable (§8.4), so its entry only keeps the creator's drain
         * waiting; routing it into `term.stop` would make a joining close report
         * Cancelled for a cleanup that never failed.
         */
        let accepted = session.openUnstoppable(
            if (fromAbort) { { => () } } else { { => hub.stop(IOErrorKind.Cancelled) } })
        if (!accepted && fromAbort) {
            /*
             * §8.4: abort must be completed before its creator retires. A
             * draining scope refuses the registration, so the ordering cannot
             * be honoured; refuse before changing any endpoint state.
             */
            throw IllegalStateException("Cannot start an abort in a draining scope")
        }
        if (!fromAbort) {
            try {
                session.watch(clock, options, { kind => hub.stop(kind) })
            } catch (failure: Exception) {
                session.release()
                throw failure
            } catch (failure: Error) {
                session.release()
                throw failure
            }
        }
        let op = try {
            Operation<Unit>.reserveCarried(
                if (fromAbort) { None } else { Some({ kind => stopSharedClose(term, kind) }) },
                None, None, None)
        } catch (failure: Exception) {
            session.release()
            throw failure
        } catch (failure: Error) {
            session.release()
            throw failure
        }
        var role: Int32 = 0  /* 0 = owner, 1 = joined, 2 = already closed */
        var abortView = fromAbort
        try { synchronized(gate) {
            if (term.state == 2) {
                role = 2
            } else if (term.state == 0) {
                abortView = fromAbort || options.inheritedAbort()
                /*
                 * Arm the stop latch before the state change becomes visible to
                 * the coordinator, so a stop that arrived during registration is
                 * replayed while this operation is still pending.
                 */
                if (!abortView) { hub.install({ kind => latchTerminal(term, kind) }) }
                term.state = 1
                term.aborting = abortView
                term.session = Some(session)
                /* A closing call that cannot drain still completes the release. */
                if (!abortView) {
                    /* Only the owner's own options can refuse its drain. */
                    let entryStop = admissionStop(options, closing: true)
                    if (entryStop != 0 && term.stop == 0) { term.stop = entryStop }
                }
                if (refEq(term, readTerm)) {
                    readAbandoned = true
                    discardQueueLocked()
                } else if (!abortView) {
                    /* A close requests the in-flight write with Closed. */
                    if (let Some(request) <- pendingWrite) {
                        if (request.stopped == 0) { request.stopped = IOErrorKind.Closed }
                    }
                }
            } else {
                role = 1
                refreshTerminalParentsLocked(term)
                if (fromAbort || options.inheritedAbort()) {
                    abortView = true
                    if (!term.aborting) {
                        /* Upgrading a live close: this abort is what stopped it. */
                        term.aborting = true
                        if (term.stop == 0) {
                            let inherited = options.inheritedKind(ignoreNoDrain: true)
                            term.stop = if (inherited == 0) { IOErrorKind.Cancelled } else { inherited }
                        }
                    }
                    /* A repeated abort only joins; it never invents a reason. */
                } else if (term.aborting) {
                    abortView = true
                } else {
                    let kind = options.inheritedKind(ignoreNoDrain: true)
                    if (term.stop == 0 && kind != 0) { term.stop = kind }
                    joinParentClose(term, options)
                }
            }
            if (role != 2) {
                if (term.aborting) { abnormalEndLocked(term) }
                term.waiters.add(CloseWaiter(op, abortView))
                bumpAndNotify()
                ensureCoordinator()
            }
        } } catch (failure: Exception) {
            session.release()
            throw failure
        } catch (failure: Error) {
            session.release()
            throw failure
        }
        if (!accepted) {
            /*
             * No host will wait for this cleanup, so it must not be handed to
             * the coordinator: drive it here to completion before returning.
             * §8.3 requires the release even when the scope is finishing.
             */
            driveInline(term)
        }
        if (role != 0) {
            session.release()
            if (role == 2) { op.finishValue(()) }
        }
        op
    }

    private func joinParentClose(term: Terminal, options: IOOptions): Unit {
        if (let Some(parent) <- options.inheritedStop()) {
            /* No drain to wake. Retain the owner snapshot until the arbiter
             * publishes the shared close; never replace its public options. */
            if (term.joined.isNone()) { term.joined = Some(ArrayList<StopContext>()) }
            term.joined.getOrThrow().add(parent)
        }
    }

    private func stopSharedClose(term: Terminal, kind: Int32): Unit {
        synchronized(gate) {
            if (term.state == 1 && !term.aborting && term.stop == 0) {
                term.stop = kind
                bumpAndNotify()
            }
        }
    }

    /*
     * Drives one terminal to Closed on the calling task. Used only when the host
     * refused the retirement entry, so no coordinator may outlive the call.
     *
     * Progress is made under the lock and every release happens outside it, as
     * in the coordinator. When nothing can move the loop waits on the monitor
     * instead of spinning: a peer task may still be feeding the other direction,
     * and the requests this close owns are already stopped by the entry above.
     */
    private func driveInline(term: Terminal): Unit {
        while (true) {
            let settled = ArrayList<Releasable>()
            var done = false
            var moved = false
            var generation = 0
            synchronized(gate) {
                moved = true
                while (moved) {
                    moved = false
                    if (progressReadLocked(settled)) { moved = true }
                    if (progressWriteLocked(settled)) { moved = true }
                    if (progressTerminalsLocked(settled)) { moved = true }
                }
                done = term.state == 2 && pendingRead.isNone() && pendingWrite.isNone()
                generation = this.generation
            }
            releaseAll(settled)
            if (done) { return }
            synchronized(gate) {
                if (term.state != 2 && this.generation == generation) { gate.wait() }
            }
        }
    }

    /* Latches the first stop class onto a terminal; later calls never reset it. */
    private func latchTerminal(term: Terminal, kind: Int32): Unit {
        synchronized(gate) {
            if (term.stop == 0) {
                term.stop = kind
                bumpAndNotify()
            }
        }
    }

    /*
     * Abnormal write end: only effective before a normal end is committed.
     * Discards the queue, fails pending readers, and stops an in-flight write.
     */
    private func abnormalEndLocked(term: Terminal): Unit {
        if (!refEq(term, writeTerm)) { return }
        if (writeEnd == 0) {
            writeEnd = 2
            count = 0
            head = 0
            tail = 0
            if (let Some(request) <- pendingRead) {
                if (request.stopped == 0) { request.stopped = IOErrorKind.BrokenPipe }
            }
        }
        if (let Some(request) <- pendingWrite) {
            if (request.stopped == 0) { request.stopped = IOErrorKind.Closed }
        }
    }

    /* Discards the logical queue; published peek views keep their own bytes. */
    private func discardQueueLocked(): Unit {
        count = 0
        head = 0
        tail = 0
        if (let Some(request) <- pendingRead) {
            if (request.stopped == 0) { request.stopped = IOErrorKind.Closed }
        }
        if (let Some(request) <- pendingWrite) {
            if (request.stopped == 0) { request.stopped = IOErrorKind.BrokenPipe }
        }
    }

    /* Publishes every terminal waiter once their own requests have retired. */
    private func progressTerminalsLocked(settled: ArrayList<Releasable>): Bool {
        var moved = false
        if (readTerm.state == 1 && pendingRead.isNone() && readTerm.waiters.size > 0) {
            refreshTerminalParentsLocked(readTerm)
            readTerm.state = 2
            for (waiter in readTerm.waiters) { waiter.settle(readTerm.stop, "Reader") }
            readTerm.waiters.clear()
            if (let Some(session) <- readTerm.session) {
                readTerm.session = None
                settled.add(session)
            }
            readTerm.joined = None
            moved = true
        }
        if (writeTerm.state == 1 && pendingWrite.isNone() && writeTerm.waiters.size > 0) {
            refreshTerminalParentsLocked(writeTerm)
            if (writeTerm.aborting) { abnormalEndLocked(writeTerm) }
            /* Commit the normal peer end unless an abort already did. */
            if (writeEnd == 0) { writeEnd = 1 }
            writeTerm.state = 2
            for (waiter in writeTerm.waiters) { waiter.settle(writeTerm.stop, "Writer") }
            writeTerm.waiters.clear()
            if (let Some(session) <- writeTerm.session) {
                writeTerm.session = None
                settled.add(session)
            }
            writeTerm.joined = None
            moved = true
        }
        moved
    }

    private func refreshTerminalParentsLocked(term: Terminal): Unit {
        if (term.aborting) { return }
        if (let Some(session) <- term.session) {
            if (let Some(state) <- session.parentState()) { sampleTerminalParentLocked(term, state) }
        }
        if (let Some(links) <- term.joined) {
            for (link in links) { sampleTerminalParentLocked(term, link.state()) }
        }
    }

    private func sampleTerminalParentLocked(term: Terminal, state: StopState): Unit {
        if (term.stop == 0) {
            if (let Some(kind) <- state.kind) { term.stop = kind }
        }
        if (let Some(TerminationMode.Abort) <- state.termination) {
            term.aborting = true
            if (term.stop == 0) { term.stop = IOErrorKind.Cancelled }
        }
    }

    /* ---- endpoint visibility ---- */

    func readerIsClosed(): Bool { synchronized(gate) { readTerm.state == 2 } }
    func writerIsClosed(): Bool { synchronized(gate) { writeTerm.state == 2 } }
}

/* Routes a stop to one request and remembers one that arrives first. */
class StopHub {
    private let gate = Monitor()
    private var pending: Int32 = 0
    private var action: Option<(Int32) -> Unit> = None

    func install(latch: (Int32) -> Unit): Unit {
        let replay = synchronized(gate) {
            action = Some(latch)
            pending
        }
        if (replay != 0) { latch(replay) }
    }

    func latched(): Int32 { synchronized(gate) { pending } }

    func stop(kind: Int32): Unit {
        let target = synchronized(gate) {
            if (pending == 0) { pending = kind }
            action
        }
        if (let Some(latch) <- target) { latch(kind) }
    }
}

/* One accepted read request; mutable fields change only under the pipe lock. */
class PendingPipeRead <: Releasable {
    let destinationSize: Int64
    let destination: Array<Byte>
    let hub: StopHub
    var session: Option<StopSession> = None
    var isPeek = false
    var isByte = false
    var stopped: Int32 = 0

    private let result: PipeReadCompletion
    private let gate = Monitor()
    private var settled = false

    init(destinationSize: Int64, destination: Array<Byte>, hub: StopHub, result: PipeReadCompletion) {
        this.destinationSize = destinationSize
        this.destination = destination
        this.hub = hub
        this.result = result
    }

    func isSettled(): Bool { synchronized(gate) { settled } }
    func markSettled(): Unit { synchronized(gate) { settled = true } }

    public func release(): Unit {
        if (let Some(active) <- synchronized(gate) { let s = session; session = None; s }) { active.release() }
    }

    func fail(error: IOException): Unit { result.fail(error) }
    func complete(n: Int64, view: ByteView, byte: Option<Byte>): Unit { result.complete(n, view, byte) }
}

/* One accepted write request. */
class PendingPipeWrite <: Releasable {
    let source: ByteView
    let byte: Option<Byte>
    let hub: StopHub
    var session: Option<StopSession> = None
    var isByte = false
    var isFlush = false
    var stopped: Int32 = 0

    private let result: PipeWriteCompletion
    private let gate = Monitor()
    private var settled = false

    init(source: ByteView, hub: StopHub, result: PipeWriteCompletion, byte!: Option<Byte> = None) {
        this.source = source
        this.byte = byte
        this.hub = hub
        this.result = result
    }

    func isSettled(): Bool { synchronized(gate) { settled } }
    func markSettled(): Unit { synchronized(gate) { settled = true } }

    public func release(): Unit {
        if (let Some(active) <- synchronized(gate) { let s = session; session = None; s }) { active.release() }
    }

    func fail(error: IOException): Unit { result.fail(error) }
    func complete(n: Int64): Unit { result.complete(n) }
}

/*
 * Result adapters: each owns one public Operation and forwards only the shape
 * its caller asked for, so `await` never recomputes anything from live state.
 */
interface PipeReadCompletion {
    func complete(n: Int64, view: ByteView, byte: Option<Byte>): Unit
    func fail(error: IOException): Unit
}

class IntReadCompletion <: PipeReadCompletion {
    private let operation: Operation<Int64>
    init(operation: Operation<Int64>) { this.operation = operation }
    public func complete(n: Int64, view: ByteView, byte: Option<Byte>): Unit { operation.finishValue(n) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
}

class ViewReadCompletion <: PipeReadCompletion {
    private let operation: Operation<ByteView>
    init(operation: Operation<ByteView>) { this.operation = operation }
    public func complete(n: Int64, view: ByteView, byte: Option<Byte>): Unit { operation.finishValue(view) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
}

class ByteReadCompletion <: PipeReadCompletion {
    private let operation: Operation<Option<Byte>>
    init(operation: Operation<Option<Byte>>) { this.operation = operation }
    public func complete(n: Int64, view: ByteView, byte: Option<Byte>): Unit { operation.finishValue(byte) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
}

interface PipeWriteCompletion {
    func complete(n: Int64): Unit
    func fail(error: IOException): Unit
}

class IntWriteCompletion <: PipeWriteCompletion {
    private let operation: Operation<Int64>
    init(operation: Operation<Int64>) { this.operation = operation }
    public func complete(n: Int64): Unit { operation.finishValue(n) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
}

class UnitWriteCompletion <: PipeWriteCompletion {
    private let operation: Operation<Unit>
    init(operation: Operation<Unit>) { this.operation = operation }
    public func complete(n: Int64): Unit { operation.finishValue(()) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
}
