package oros.io

import oros.bytes.ByteView
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros.concurrent.*
import std.collection.ArrayList
import std.deriving.Derive
import std.sync.Monitor

func requireIOScope(): TaskScope {
    if (let Some(current) <- TaskScope.current()) { return current }
    throw IllegalStateException("No registered Oros task scope")
}

@Derive[Equatable, ToString]
public enum IOErrorKind {
    | Closed | UnexpectedEof | WriteZero | InvalidData | LimitExceeded | Interrupted
    | TimedOut | Cancelled | Busy | BrokenPipe | Faulted | Other

    /* Stable provider completion codes, independent of enum declaration order. */
    public prop statusCode: Int32 {
        get() {
            match (this) {
                case Cancelled => -1
                case TimedOut => -2
                case Closed => -3
                case Busy => -4
                case Other => -5
                case UnexpectedEof => -6
                case WriteZero => -7
                case InvalidData => -8
                case LimitExceeded => -9
                case Interrupted => -10
                case BrokenPipe => -11
                case Faulted => -12
            }
        }
    }

    /* Classify a failure, not a successful completion. Native errno and
     * unknown provider codes are Other; the completion retains the raw code. */
    public static func fromStatusCode(status: Int32): IOErrorKind {
        match (status) {
            case -1 => Cancelled
            case -2 => TimedOut
            case -3 => Closed
            case -4 => Busy
            case -5 => Other
            case -6 => UnexpectedEof
            case -7 => WriteZero
            case -8 => InvalidData
            case -9 => LimitExceeded
            case -10 => Interrupted
            case -11 => BrokenPipe
            case -12 => Faulted
            case 0 => throw IllegalArgumentException("Success is not an I/O error")
            case _ => Other
        }
    }
}

public open class IOException <: Exception {
    private let kindValue: IOErrorKind
    public prop kind: IOErrorKind { get() { kindValue } }
    public let transferred: Int64
    public let nativeStatus: Int32
    private let causeSnapshot: Array<Exception>

    public prop causes: Array<Exception> {
        get() { causeSnapshot.clone() }
    }

    public init(kind: IOErrorKind, transferred: Int64, nativeStatus!: Int32 = 0, causes!: Array<Exception> = []) {
        this(kind, transferred, nativeStatus, causes, kind.statusCode)
    }

    init(kind: IOErrorKind, transferred: Int64, nativeStatus: Int32, causes: Array<Exception>, status: Int32) {
        super("I/O status ${status}, transferred ${transferred}, native status ${nativeStatus}")
        if (transferred < 0) { throw IllegalArgumentException("Negative I/O progress") }
        this.kindValue = kind
        this.transferred = transferred
        this.nativeStatus = nativeStatus
        this.causeSnapshot = causes.clone()
    }

    /* Descriptive form used by tools and higher layers; progress is the count. */
    public init(kind: IOErrorKind, message: String, transferred!: Int64 = 0, causes!: Array<Exception> = []) {
        super("I/O status ${kind.statusCode}, transferred ${transferred}: ${message}")
        if (transferred < 0) { throw IllegalArgumentException("Negative I/O progress") }
        this.kindValue = kind
        this.transferred = transferred
        this.nativeStatus = 0
        this.causeSnapshot = causes.clone()
    }
}

/*
 * Failure of a copy tool: the target accepted `writtenBytes`, while
 * `readBytes - writtenBytes` bytes were taken from the source but not accepted.
 * `pending` holds exactly that suffix.
 */
public class CopyException <: IOException {
    public let readBytes: Int64
    public let writtenBytes: Int64
    public let pending: ByteView

    init(kind: IOErrorKind, message: String, readBytes!: Int64, writtenBytes!: Int64, pending!: ByteView,
        causes!: Array<Exception> = []) {
        super(kind, message, transferred: writtenBytes, causes: causes)
        this.readBytes = readBytes
        this.writtenBytes = writtenBytes
        this.pending = pending
    }
}

public struct IOOptions {
    public let token: CancellationToken
    public let deadline: Option<MonotonicInstant>
    private let parentStop: Option<StopContext>

    public init(token!: CancellationToken = CancellationToken.none, deadline!: Option<MonotonicInstant> = None) {
        this.token = token
        this.deadline = deadline
        this.parentStop = None
    }

    private init(token: CancellationToken, due: Option<MonotonicInstant>, stop: Option<StopContext>) {
        this.token = token
        this.deadline = due
        this.parentStop = stop
    }

    func withParentStop(parent: StopContext): IOOptions {
        IOOptions(token, deadline, Some(parent))
    }

    /* Narrow module composition: the replacement must convey the original
     * cancellation. The caller cannot manufacture or erase an inherited stop. */
    protected func withToken(replacement: CancellationToken): IOOptions {
        IOOptions(replacement, deadline, parentStop)
    }

    func inheritedStop(): Option<StopContext> { parentStop }

    protected func inheritedKind(ignoreNoDrain!: Bool = false): Int32 {
        if (let Some(parent) <- parentStop) { return inheritedStopKind(parent, ignoreNoDrain: ignoreNoDrain) }
        0
    }

    func inheritedNoDrain(): Bool {
        if (let Some(parent) <- parentStop) { return parent.state().forbidsDrain }
        false
    }

    func inheritedAbort(): Bool {
        if (let Some(parent) <- parentStop) { return isAbortStop(parent) }
        false
    }

    func checkClock(clock: Clock): Unit {
        if (let Some(due) <- deadline) {
            if (!refEq(due.domain, clock.now().domain)) {
                throw IllegalArgumentException("Deadline belongs to another clock domain")
            }
            if (let Some(chain) <- (clock as ChainClock)) { chain.checkMembers(this) }
        }
    }
}

func inheritedStopKind(parent: StopContext, ignoreNoDrain!: Bool = false): Int32 {
    let state = parent.state()
    if (let Some(kind) <- state.kind) { return kind.statusCode }
    if (!ignoreNoDrain && state.forbidsDrain) { return IOErrorKind.Closed.statusCode }
    0
}

func isAbortStop(context: StopContext): Bool {
    if (let Some(TerminationMode.Abort) <- context.state().termination) { return true }
    false
}

public enum SeekFrom {
    | Begin(Int64)
    | Current(Int64)
    | End(Int64)
}

/* Synchronous byte capabilities. Each is independent; none implies another. */
public interface Reader {
    func read(destination: Array<Byte>): Int64
}

public interface Writer {
    func write(source: ByteView): Int64
}

public interface ByteWriter <: Writer {
    func writeByte(value: Byte): Unit
}

public interface Flusher {
    func flush(): Unit
}

public interface Seekable {
    prop position: Int64
    func seek(from: SeekFrom): Int64
}

public interface Sized {
    prop length: Int64
}

public interface Resizable <: Sized {
    func setLength(length: Int64): Unit
}

public interface ReaderAt {
    func readAt(offset: Int64, destination: Array<Byte>): Int64
}

public interface WriterAt {
    func writeAt(offset: Int64, source: ByteView): Int64
}

public interface BufferedRead <: Reader {
    func peek(): ByteView
    func consume(count: Int64): Unit
    func readByte(): Option<Byte>
}

/*
 * Asynchronous byte capabilities. Same contract as the synchronous pair above,
 * but hot-started: the call returns a stable `Operation` instead of waiting.
 */
public interface ClockedIO {
    prop clock: Clock
}

public interface AsyncReader <: ClockedIO {
    func read(destination: Array<Byte>, options!: IOOptions): Operation<Int64>
}

public interface AsyncWriter <: ClockedIO {
    func write(source: ByteView, options!: IOOptions): Operation<Int64>
}

public interface DirectReader <: ClockedIO {
    func read(destination: Array<Byte>, options!: IOOptions): Int64
}

public interface DirectWriter <: ClockedIO {
    func write(source: ByteView, options!: IOOptions): Int64
}

public interface AsyncSeekable <: ClockedIO {
    func position(options!: IOOptions): Operation<Int64>
    func seek(from: SeekFrom, options!: IOOptions): Operation<Int64>
}

public interface DirectSeekable <: ClockedIO {
    func position(options!: IOOptions): Int64
    func seek(from: SeekFrom, options!: IOOptions): Int64
}

public interface AsyncSized <: ClockedIO {
    func length(options!: IOOptions): Operation<Int64>
}

public interface DirectSized <: ClockedIO {
    func length(options!: IOOptions): Int64
}

public interface AsyncResizable <: AsyncSized {
    func setLength(length: Int64, options!: IOOptions): Operation<Unit>
}

public interface DirectResizable <: DirectSized {
    func setLength(length: Int64, options!: IOOptions): Unit
}

public interface AsyncReaderAt <: ClockedIO {
    func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions): Operation<Int64>
}

public interface DirectReaderAt <: ClockedIO {
    func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions): Int64
}

public interface AsyncWriterAt <: ClockedIO {
    func writeAt(offset: Int64, source: ByteView, options!: IOOptions): Operation<Int64>
}

public interface DirectWriterAt <: ClockedIO {
    func writeAt(offset: Int64, source: ByteView, options!: IOOptions): Int64
}

/*
 * A stream's write side additionally owns the half-close. Neither interface
 * exists for a file: ending a file's write direction would mean closing it.
 */
public interface AsyncStreamWriter <: AsyncWriter & AsyncWriteShutdown {}

public interface DirectStreamWriter <: DirectWriter & DirectWriteShutdown {}

public enum OperationRequest {
    | ReadSeq(Array<Byte>, Int64)
    | ReadAt(Int64, Array<Byte>, Int64)
    | WriteSeq(ByteView)
    | WriteAt(Int64, ByteView)
    | Seek(SeekFrom)
    | Position
    | Length
    | Flush
    /* Ends the write direction only; the resource stays open for reading. */
    | ShutdownWrite
    | Close
}

public struct Completion {
    /*
     * Outside both the Oros kind range and positive errno values, so a real
     * kind such as UnexpectedEof (-6) can never be mistaken for this one.
     */
    private static let SeekRangeError: Int32 = Int32.Min
    private var seekRangeFailure = false

    public let status: Int32
    public let transferred: Int64
    public let value: Int64
    public let wakeError: Int32
    public let raised: Option<Exception>
    public let raisedError: Option<Error>
    private var closeStop: Option<Int32> = None
    // Actual I/O thrown by the two post-record terminal steps: deadline
    // retirement and adapter teardown. Preserve the objects until observation.
    private var firstCloseCleanup: ?IOException = None
    private var secondCloseCleanup: ?IOException = None
    /*
     * Later I/O causes, held inline. Three fixed slots rather than an array:
     * the retirement path writes these without allocating, and observation
     * materializes them into `IOException.causes` only if someone looks.
     */
    private var firstCauseNative: Int32 = 0
    private var laterCount: Int64 = 0
    private var laterKind1: Int32 = 0
    private var laterNative1: Int32 = 0
    private var laterBytes1: Int64 = 0
    private var laterKind2: Int32 = 0
    private var laterNative2: Int32 = 0
    private var laterBytes2: Int64 = 0
    private var laterKind3: Int32 = 0
    private var laterNative3: Int32 = 0
    private var laterBytes3: Int64 = 0

    public init(status: Int32, transferred!: Int64 = 0, value!: Int64 = 0, raised!: Option<Exception> = None,
        raisedError!: Option<Error> = None, wakeError!: Int32 = 0) {
        this.status = status
        this.transferred = transferred
        this.value = value
        this.raised = raised
        this.raisedError = raisedError
        this.wakeError = wakeError
    }

    /*
     * An I/O failure with the first cause plus up to three later ones, in the
     * order they were recorded (§5.1). `kind` and `nativeStatus` describe the
     * first cause; `transferred` is the request's final exact amount. Later
     * causes each carry their own progress and are never added to it.
     */
    public static func forIOFailure(kind: Int32, transferred: Int64, nativeStatus!: Int32 = 0,
        later1!: Option<(Int32, Int32, Int64)> = None, later2!: Option<(Int32, Int32, Int64)> = None,
        later3!: Option<(Int32, Int32, Int64)> = None): Completion {
        /*
         * §5.1: the slots are filled in order with no gaps, and a child's
         * progress is never negative or larger than the record's own amount.
         * Rejecting here keeps a malformed record from reaching `publish`,
         * where the only remaining option would be a protocol fault.
         */
        if (kind == 0 || transferred < 0) {
            throw IllegalArgumentException("A failure requires a nonzero status and nonnegative progress")
        }
        if (later1.isNone() && (later2.isSome() || later3.isSome())) {
            throw IllegalArgumentException("Later causes must be filled without a gap")
        }
        if (later2.isNone() && later3.isSome()) {
            throw IllegalArgumentException("Later causes must be filled without a gap")
        }
        var result = Completion(kind, transferred: transferred)
        result.firstCauseNative = nativeStatus
        if (let Some((laterKind, laterNative, laterBytes)) <- later1) {
            validateLaterCause(laterKind, laterBytes, transferred)
            result.laterCount = 1
            result.laterKind1 = laterKind
            result.laterNative1 = laterNative
            result.laterBytes1 = laterBytes
        }
        if (let Some((laterKind, laterNative, laterBytes)) <- later2) {
            validateLaterCause(laterKind, laterBytes, transferred)
            result.laterCount = 2
            result.laterKind2 = laterKind
            result.laterNative2 = laterNative
            result.laterBytes2 = laterBytes
        }
        if (let Some((laterKind, laterNative, laterBytes)) <- later3) {
            validateLaterCause(laterKind, laterBytes, transferred)
            result.laterCount = 3
            result.laterKind3 = laterKind
            result.laterNative3 = laterNative
            result.laterBytes3 = laterBytes
        }
        result
    }

    private static func validateLaterCause(kind: Int32, bytes: Int64, total: Int64): Unit {
        if (kind == 0) { throw IllegalArgumentException("Success is not a later failure") }
        if (bytes < 0 || bytes > total) {
            throw IllegalArgumentException("Later cause progress is out of range")
        }
    }

    /* A release I/O status is not a program error. Report the first program
     * object across all cleanup steps, or keep the first I/O failure. */
    private func hasProgramFailure(): Bool {
        if (let Some(error) <- raised) { return !(error is IOException) }
        raisedError.isSome() || seekRangeFailure
    }

    func withCleanupFailure(error: Exception, closing!: Bool = false): Completion {
        if (hasProgramFailure()) { return this }
        if (let Some(io) <- (error as IOException)) {
            if (closing) {
                if (let Some(original) <- raised) { if (refEq(original, io)) { return this } }
                var recorded = this
                if (let Some(first) <- firstCloseCleanup) {
                    if (refEq(first, io)) { return this }
                    recorded.secondCloseCleanup = Some(io)
                } else { recorded.firstCloseCleanup = Some(io) }
                return recorded
            }
            // Ordinary records keep their native result and file wakeError policy.
            if (status != 0 || raised.isSome()) { return this }
        }
        Completion(0, raised: Some(error))
    }

    func withCleanupFailure(error: Error): Completion {
        if (hasProgramFailure()) { return this }
        Completion(0, raisedError: Some(error))
    }

    /* Native status of the first cause; 0 for a host-side stop with no errno. */
    public prop causeNativeStatus: Int32 {
        get() { firstCauseNative }
    }

    /* Only the filled prefix is observable, in recording order. */
    public prop laterCauseCount: Int64 {
        get() { laterCount }
    }

    /* One later cause by index, in recording order. */
    public func laterCause(index: Int64): (Int32, Int32, Int64) {
        if (index < 0 || index >= laterCount) { throw IndexOutOfBoundsException("No recorded I/O cause at that index") }
        if (index == 0) { return (laterKind1, laterNative1, laterBytes1) }
        if (index == 1) { return (laterKind2, laterNative2, laterBytes2) }
        (laterKind3, laterNative3, laterBytes3)
    }

    // A dynamic range error is raised at observation, not while retiring provider state.
    public static func seekOutOfRange(): Completion {
        var record = Completion(SeekRangeError)
        record.seekRangeFailure = true
        record
    }

    // Carry raw causes to the observer without allocating on the release path.
    func forClose(stop: Int32): Completion {
        if (stop == 0 && status == 0 && raised.isNone() && firstCloseCleanup.isNone()) { return this }
        var result = this
        result.closeStop = Some(stop)
        result
    }

    func get(): Int64 {
        if (let Some(e) <- raised) { if (closeStop.isNone() || !(e is IOException)) { throw e } }
        if (let Some(e) <- raisedError) { throw e }
        if (seekRangeFailure) { throw IllegalArgumentException("Seek target out of range") }
        if (let Some(stop) <- closeStop) {
            let release = if (let Some(io) <- raised) { io as IOException }
                else if (status != 0) { Some(ioFailure()) } else { None<IOException> }
            let first = if (stop != 0) { IOException(IOErrorKind.fromStatusCode(stop), 0) }
                else if (let Some(io) <- release) { io } else { firstCloseCleanup.getOrThrow() }
            var index: Int64 = if (stop != 0) { 1 } else { 0 }
            let size = index + (if (release.isSome()) { 1 } else { 0 }) +
                (if (firstCloseCleanup.isSome()) { 1 } else { 0 }) + (if (secondCloseCleanup.isSome()) { 1 } else { 0 })
            let causes = Array<Exception>(size, repeat: first)
            if (let Some(io) <- release) { causes[index] = io; index++ }
            if (let Some(io) <- firstCloseCleanup) { causes[index] = io; index++ }
            if (let Some(io) <- secondCloseCleanup) { causes[index] = io }
            throw IOException(first.kind, 0, nativeStatus: first.nativeStatus, causes: causes)
        }
        if (status != 0) {
            throw ioFailure()
        }
        value
    }

    /*
     * The first cause, carrying its own native code, and — when the record was
     * built by `forIOFailure` — the later causes in recording order. Later
     * causes keep their own progress and are never added to `transferred`.
     */
    private func ioFailure(): IOException {
        let kind = IOErrorKind.fromStatusCode(status)
        let native = if (firstCauseNative != 0) {
            firstCauseNative
        } else if (status > 0) {
            status
        } else {
            wakeError
        }
        if (laterCount == 0) {
            return IOException(kind, transferred, native, [], status)
        }
        let causes = ArrayList<Exception>()
        var index: Int64 = 0
        while (index < laterCount) {
            let (laterKind, laterNative, laterBytes) = laterCause(index)
            causes.add(IOException(IOErrorKind.fromStatusCode(laterKind), laterBytes, laterNative, [], laterKind))
            index++
        }
        IOException(kind, transferred, native, causes.toArray(), status)
    }
}

/* Execution-local wait dependencies of an external callback. A prepared frame
 * belongs to one call at a time. Nesting adds a link, never an allocated list;
 * leaving clears all references even when the outward call throws. */
private let callbackWaitStack = ThreadLocal<CallbackWaitFrame>()

/* Membership can change after a clock callback starts: a result sealed on
 * another execution no longer needs that callback's terminal stop. */
interface CallbackWaitSet { func blocks(key: Object): Bool }

class CallbackWaitFrame {
    private var previous: ?CallbackWaitFrame = None
    private var own: ?Object = None
    private var relatedKey: ?Object = None
    private var hostKey: ?Object = None
    private var pendingSet: ?CallbackWaitSet = None

    func enter(key: Object, related!: ?Object = None, host!: ?Object = None, pending!: ?CallbackWaitSet = None): Unit {
        previous = callbackWaitStack.get()
        own = Some(key)
        relatedKey = related
        hostKey = host
        pendingSet = pending
        callbackWaitStack.set(Some(this))
    }

    func leave(): Unit {
        callbackWaitStack.set(previous)
        previous = None
        own = None
        relatedKey = None
        hostKey = None
        pendingSet = None
    }

    private func matches(key: Object, candidate: ?Object): Bool {
        if (let Some(other) <- candidate) { return refEq(key, other) }
        false
    }

    func check(key: Object): Unit {
        var cursor: ?CallbackWaitFrame = Some(this)
        while (let Some(frame) <- cursor) {
            if (matches(key, frame.own) || matches(key, frame.relatedKey) || matches(key, frame.hostKey)) {
                throw IllegalStateException("A callback cannot wait for its own retirement")
            }
            if (let Some(pending) <- frame.pendingSet) {
                if (pending.blocks(key)) { throw IllegalStateException("A callback cannot wait for its own retirement") }
            }
            cursor = frame.previous
        }
    }
}

func rejectCallbackWait(key: Object): Unit {
    if (let Some(frame) <- callbackWaitStack.get()) { frame.check(key) }
}

/*
 * A stable, repeatable operation result. It normally projects an `Int64`
 * completion into `T`, but a pipe can also commit an already-typed value such
 * as a `ByteView` or `Option<Byte>`, and a failure that must be thrown at
 * observation. `await` never replays I/O: it returns the committed value.
 */
public class Operation<T> {
    private let gate = Monitor()
    private let project: Option<(Int64) -> T>
    private var result: Option<Completion> = None
    private var value: Option<T> = None
    private var failure: Option<Exception> = None
    private var programError: Option<Error> = None
    private var stopAction: Option<(Int32) -> Unit>
    private var waitKey: ?Object = None
    private let deadline: Option<MonotonicInstant>
    private let clock: Option<Clock>

    private init(project: Option<(Int64) -> T>, stopAction: Option<(Int32) -> Unit>,
        deadline: Option<MonotonicInstant>, clock: Option<Clock>) {
        this.project = project
        this.stopAction = stopAction
        this.deadline = deadline
        this.clock = clock
    }

    static func reserve(project: (Int64) -> T, cancel: Option<() -> Unit>,
        beforeAllocation: Option<() -> Unit>): Operation<T> {
        if (let Some(check) <- beforeAllocation) { check() }
        let stop: Option<(Int32) -> Unit> = match (cancel) {
            case Some(action) => Some({ kind: Int32 => if (kind == IOErrorKind.Cancelled.statusCode) { action() } })
            case None => Option<(Int32) -> Unit>.None
        }
        Operation<T>(Some(project), stop, Option<MonotonicInstant>.None, Option<Clock>.None)
    }

    /*
     * Timer-free reservation: an absolute deadline is honoured by a timed wait
     * on this operation's own monitor, so no extra task is created per call.
     */
    static func reserveCarried(cancel: Option<(Int32) -> Unit>, deadline: Option<MonotonicInstant>,
        clock: Option<Clock>, beforeAllocation: Option<() -> Unit>): Operation<T> {
        if (let Some(check) <- beforeAllocation) { check() }
        Operation<T>(None, cancel, deadline, clock)
    }

    // Only during host admission, before registration, dispatch or publication.
    // finish drops the reference to the original admission.
    func bindReservedStop(action: (Int32) -> Unit): Unit {
        stopAction = Some(action)
    }

    // Bound once before exposure. Completion drops this ownership link.
    func bindWaitKey(key: Object): Unit { waitKey = Some(key) }

    static func completed(value: T): Operation<T> {
        let op = Operation<T>.reserveCarried(None, None, None, None)
        op.finishValue(value)
        op
    }

    public prop isCompleted: Bool {
        get() {
            synchronized(gate) { completedLocked() }
        }
    }

    public func requestCancel(): Unit {
        let action = synchronized(gate) { stopAction }
        if (let Some(stop) <- action) { stop(IOErrorKind.Cancelled.statusCode) }
    }

    public func await(): T {
        /*
         * Waiting on an unsettled operation requires a registered host scope.
         * A settled one stays observable from anywhere, which is what lets an
         * abandoned handle be awaited after completion.
         */
        let (settled, key) = synchronized(gate) { (completedLocked(), waitKey) }
        if (!settled) {
            // A dynamic dependency reads the owning host's slots. Never hold
            // the operation monitor while acquiring that host's monitor.
            if (let Some(owner) <- key) { rejectCallbackWait(owner) }
            requireIOScope()
        }
        while (true) {
            var timedOut = false
            synchronized(gate) {
                while (!completedLocked()) {
                    match (deadline) {
                        case Some(due) =>
                            let left = due - clock.getOrThrow().now()
                            if (left <= Duration.Zero) {
                                timedOut = true
                                break
                            }
                            gate.wait(timeout: left)
                        case None => gate.wait()
                    }
                }
            }
            if (timedOut) {
                /* Latch the timeout, then wait for the arbiter to settle it. */
                let action = synchronized(gate) { stopAction }
                if (let Some(stop) <- action) { stop(IOErrorKind.TimedOut.statusCode) }
                synchronized(gate) {
                    while (!completedLocked()) { gate.wait() }
                }
            }
            let raw = synchronized(gate) {
                if (let Some(e) <- failure) { throw e }
                if (let Some(e) <- programError) { throw e }
                if (let Some(v) <- value) { return v }
                /* Materialize native failure on observation, not retirement.
                 * All observers of this one operation share its original fault. */
                try { result.getOrThrow().get() }
                catch (e: IOException) { failure = Some(e); throw e }
            }
            return project.getOrThrow()(raw)
        }
        /* Unreachable: the loop returns above. */
        throw IllegalStateException("Operation settled without a result")
    }

    func finish(value: Completion): Unit {
        synchronized(gate) {
            result = Some(value)
            stopAction = None
            waitKey = None
            gate.notifyAll()
        }
    }

    func finishValue(value: T): Unit {
        synchronized(gate) {
            this.value = Some(value)
            stopAction = None
            waitKey = None
            gate.notifyAll()
        }
    }

    func finishFailure(error: Exception): Unit {
        synchronized(gate) {
            failure = Some(error)
            stopAction = None
            waitKey = None
            gate.notifyAll()
        }
    }

    private func completedLocked(): Bool {
        result.isSome() || value.isSome() || failure.isSome() || programError.isSome()
    }

    func finishError(error: Error): Unit {
        synchronized(gate) {
            programError = Some(error)
            stopAction = None
            waitKey = None
            gate.notifyAll()
        }
    }
}

public interface RequestAuthority {
    func install(initialStop: Option<IOErrorKind>): Unit
    func offerStop(kind: IOErrorKind): Bool
}

/*
 * One subscription to a stop signal. Unlike a one-shot cancellation entry it
 * survives a first delivery, because Close -> Abort is a second, stricter
 * state that registrants must also observe (§3.4).
 */
class StopEntry {
    private let gate = Monitor()
    private let action: () -> Unit
    private var running = false
    private var pending = false
    private var detached = false
    /*
     * A delivery that arrives while one is running is coalesced into a single
     * re-run instead of a concurrent second callback: one registration sees one
     * serial stream (§5), and `quiet` can only return once all of it finished.
     */
    private var draining = false

    init(action: () -> Unit) { this.action = action }

    func deliver(): Unit {
        synchronized(gate) {
            if (detached) { return }
            if (draining) {
                pending = true
                return
            }
            draining = true
        }
        while (true) {
            synchronized(gate) {
                if (detached) {
                    draining = false
                    gate.notifyAll()
                    return
                }
                pending = false
                running = true
            }
            try {
                action()
            } finally {
                let again = synchronized(gate) {
                    running = false
                    gate.notifyAll()
                    if (pending && !detached) { true } else {
                        draining = false
                        gate.notifyAll()
                        false
                    }
                }
                if (!again) { return }
            }
        }
    }

    /* Suppresses later deliveries and waits for an entered one to return. */
    func quiet(): Unit {
        synchronized(gate) {
            detached = true
            pending = false
            gate.notifyAll()
            while (running || draining) { gate.wait() }
        }
    }
}
class StopNode {
    let entry: StopEntry
    var next: Option<StopNode> = None
    var detached = false

    init(entry: StopEntry) { this.entry = entry }
}

struct StopDelivery {
    let first: Option<StopNode>
    let last: Option<StopNode>

    init(first: Option<StopNode>, last: Option<StopNode>) {
        this.first = first
        this.last = last
    }
}

/*
 * The authoritative stop view of one admission. Latching the stop class,
 * withdrawing drain permission and capturing a linked-list boundary happen
 * under one lock. Delivery walks the prepared nodes without copying a snapshot.
 */
class StopNotifier {
    private let gate = Monitor()
    private var latched: Int32 = 0
    private var forbids = false
    private var termination: Option<TerminationMode> = None
    private var first: Option<StopNode> = None
    private var last: Option<StopNode> = None
    private var activeDeliveries: Int64 = 0

    func snapshot(): StopState {
        synchronized(gate) {
            let kind: Option<IOErrorKind> = if (latched == 0) { None } else { Some(IOErrorKind.fromStatusCode(latched)) }
            StopState(kind, forbids, termination)
        }
    }

    /* Records the terminal intent before dispatch; a stopped close may not drain. */
    func configure(mode: TerminationMode, stopped: Bool): Unit {
        synchronized(gate) {
            termination = Some(mode)
            if (stopped) { forbids = true }
        }
    }

    /*
     * First stop class wins and always withdraws drain permission. Commit runs
     * under the caller's arbitration lock; delivery happens after it is
     * released, because a provider callback may re-enter the engine.
     */
    func commit(kind: Int32, abort!: Bool = false): StopDelivery {
        synchronized(gate) {
            if (abort) { termination = Some(TerminationMode.Abort) }
            if (latched == 0) { latched = kind }
            forbids = true
            activeDeliveries++
            StopDelivery(first, last)
        }
    }

    func prohibitDrain(): Option<StopDelivery> {
        synchronized(gate) {
            if (forbids) { return None }
            forbids = true
            activeDeliveries++
            Some(StopDelivery(first, last))
        }
    }

    func deliver(targets: StopDelivery): Unit { deliverAll(targets) }

    /* Latched stop class, for the one arbitration state the host publishes. */
    func stopKind(): Int32 { synchronized(gate) { latched } }

    /* Close -> Abort: a second, stricter state for live registrants. */
    func escalate(): StopDelivery {
        synchronized(gate) {
            termination = Some(TerminationMode.Abort)
            forbids = true
            activeDeliveries++
            StopDelivery(first, last)
        }
    }

    func register(action: () -> Unit): RegistrationToken {
        let entry = StopEntry(action)
        let node = StopNode(entry)
        let registration = RegistrationToken({ => detach(entry) })
        var alreadyStopped = false
        synchronized(gate) {
            if (let Some(tail) <- last) { tail.next = Some(node) } else { first = Some(node) }
            last = Some(node)
            alreadyStopped = latched != 0 || forbids
        }
        /* A stop that is already latched is delivered before returning. */
        if (alreadyStopped) {
            var delivered = false
            try { entry.deliver(); delivered = true }
            finally { if (!delivered) { detach(entry) } }
        }
        registration
    }

    private func detach(entry: StopEntry): Unit {
        synchronized(gate) {
            var previous: Option<StopNode> = None
            var current = first
            while (let Some(node) <- current) {
                if (refEq(node.entry, entry)) {
                    if (activeDeliveries > 0) {
                        node.detached = true
                    } else {
                        if (let Some(before) <- previous) { before.next = node.next } else { first = node.next }
                        if (let Some(tail) <- last) {
                            if (refEq(tail, node)) { last = previous }
                        }
                        node.next = None
                    }
                    break
                }
                previous = Some(node)
                current = node.next
            }
        }
        entry.quiet()
    }

    private func deliverAll(targets: StopDelivery): Unit {
        try {
            var current = targets.first
            while (let Some(node) <- current) {
                let shouldDeliver = synchronized(gate) { !node.detached }
                if (shouldDeliver) { node.entry.deliver() }
                if (let Some(boundary) <- targets.last) {
                    if (refEq(node, boundary)) { break }
                } else {
                    break
                }
                current = synchronized(gate) { node.next }
            }
        } finally {
            synchronized(gate) {
                activeDeliveries--
                if (activeDeliveries == 0) { compactDetached() }
            }
        }
    }

    /* Called under gate, after every captured boundary has finished walking. */
    private func compactDetached(): Unit {
        var keptFirst: Option<StopNode> = None
        var keptLast: Option<StopNode> = None
        var current = first
        while (let Some(node) <- current) {
            let next = node.next
            if (!node.detached) {
                if (let Some(tail) <- keptLast) { tail.next = Some(node) } else { keptFirst = Some(node) }
                keptLast = Some(node)
            }
            current = next
        }
        if (let Some(tail) <- keptLast) { tail.next = None }
        first = keptFirst
        last = keptLast
    }
}

public class Admission {
    private var sequenceValue: Int64
    private var ownerValue: Int64
    private var terminalIdentityInitialized: Bool
    public prop sequence: Int64 { get() { sequenceValue } }
    public prop owner: Int64 { get() { ownerValue } }
    let resource: FileState
    let deliver: (Completion) -> Unit
    let stopNotifier = StopNotifier()
    var stops: Int32 = 0
    /* The caller's suspendability verdict, captured where the call was made. */
    var suspendable = false
    var termination: Option<TerminationMode> = None
    var admitting = true
    var settling = false
    var published = false
    var authority: Option<RequestAuthority> = None
    var delegated = false
    var decided: Option<Completion> = None
    /* Intrusive, allocation-free ProviderEngine shutdown work queue. */
    var shutdownNext: Option<Admission> = None
    /*
     * A delegated request's result, sealed by `publish` and committed by
     * `authorityRetired` in the same step that returns its resources (§3.9).
     * A terminal request also seals here until its binding worker detaches.
     */
    var sealed: Option<Completion> = None
    var tokenRegistration: Option<CancellationRegistration> = None
    var clockFrame: ?CallbackWaitFrame = None
    var scopeRegistration: Option<RetirementRegistration> = None
    var parentStop: Option<StopContext> = None
    var parentRegistration: Option<RegistrationToken> = None
    var closingParents: Option<ArrayList<(StopContext, RegistrationToken)>> = None
    var parentOffer: Option<(CompositeCall, InheritedStopOffer)> = None
    var earlyStop = false
    var wake: Option<WakeToken> = None
    let terminal: Bool
    let payloadLimit: Int64
    let isWrite: Bool

    init(sequence: Int64, owner: Int64, resource: FileState, deliver: (Completion) -> Unit,
        terminal!: Bool = false, payloadLimit!: Int64 = 0, isWrite!: Bool = false) {
        this.sequenceValue = sequence
        this.ownerValue = owner
        this.terminalIdentityInitialized = !terminal
        this.resource = resource
        this.deliver = deliver
        this.terminal = terminal
        this.payloadLimit = payloadLimit
        this.isWrite = isWrite
    }

    func initializeTerminalIdentity(sequence: Int64, owner: Int64): Unit {
        if (!terminal || terminalIdentityInitialized) {
            throw IllegalStateException("Terminal admission identity already initialized")
        }
        sequenceValue = sequence
        ownerValue = owner
        terminalIdentityInitialized = true
    }
}

/* Why a terminal request exists. A host may upgrade Close to Abort, never back. */
public enum TerminationMode {
    | Close
    | Abort
}

/*
 * What the provider can observe about stopping (§3.4). Progress and drain
 * permission are separate from the failure kind: a pre-cancelled close still
 * performs the release while drain is forbidden.
 */
public struct StopState {
    public let kind: Option<IOErrorKind>
    public let forbidsDrain: Bool
    public let termination: Option<TerminationMode>

    init(kind: Option<IOErrorKind>, forbidsDrain: Bool, termination: Option<TerminationMode>) {
        this.kind = kind
        this.forbidsDrain = forbidsDrain
        this.termination = termination
    }
}

/* Returned by `register`; opaque so a provider cannot forge a subscription. */
public class RegistrationToken {
    private let action: () -> Unit

    init(action: () -> Unit) { this.action = action }

    func fire(): Unit { action() }
}

/*
 * The provider's view of stopping. Registration may notify before it returns,
 * and unregister waits for a callback that already took effect to exit, so a
 * provider never treats "unregistered" as "not running".
 */
public interface StopContext {
    func state(): StopState
    func register(onStop: () -> Unit): RegistrationToken
    func unregister(token: RegistrationToken): Unit
}

/* The direction the receiving resource instance owns; provider cannot rewrite it. */
public enum Direction {
    | Read
    | Write
    | Control
}

/*
 * Slot identity for the exclusivity rules: one resource instance plus the
 * direction whose slot this request occupies. `owner` is the resource's
 * host-owned identity, never the calling scope: aliases of one file share it,
 * and two files in one scope never do.
 */
public struct SlotKey {
    public let owner: Int64
    public let direction: Direction

    init(owner: Int64, direction: Direction) {
        this.owner = owner
        this.direction = direction
    }
}

/*
 * Everything the provider needs about the caller, built by the host and never
 * constructed, replaced or reused by a provider (§3.3). `suspendable` is the
 * host's own verdict: a context it would judge non-suspendable is refused
 * before admission, so a dispatched context always says `true`.
 */
public struct CallContext {
    public let owner: Int64
    public let stop: StopContext
    public let slot: SlotKey
    public let direction: Direction
    public let suspendable: Bool

    /* Internal on purpose: a provider must never mint a caller context. */
    init(owner: Int64, stop: StopContext, slot: SlotKey, direction: Direction, suspendable: Bool) {
        this.owner = owner
        this.stop = stop
        this.slot = slot
        this.direction = direction
        this.suspendable = suspendable
    }
}

public struct AdmittedRequest {
    public let admission: Admission
    public let context: CallContext
    public let request: OperationRequest
    public let nativeBytes: Int64

    init(admission: Admission, context: CallContext, request: OperationRequest, nativeBytes: Int64) {
        this.admission = admission
        this.context = context
        this.request = request
        this.nativeBytes = nativeBytes
    }
}

public interface AttachedProvider {
    func invoke(admitted: AdmittedRequest): Unit
    func shutdown(): Unit
}

public interface ProviderBinding {
    func attach(host: ProviderHost): AttachedProvider
}

public interface ProviderHost {
    func delegate(admission: Admission, authority: RequestAuthority): Unit
    func decideBeforeDelegation(admission: Admission, candidate: Completion): Completion
    func publish(admission: Admission, completion: Completion, retired: Bool): Unit
    func authorityRetired(admission: Admission): Unit
}

public struct CapabilitySet {
    public let operations: UInt64
    public let maxPayloadBytes: Int64
    public let maxNativeBytes: Int64
    public static let FileOperations: UInt64 = 511
    /* OS pipe read end: ReadSeq and Close. */
    public static let StreamReadOperations: UInt64 = 1 | 256
    /* OS pipe write end: WriteSeq, ShutdownWrite and Close. */
    public static let StreamWriteOperations: UInt64 = 4 | 512 | 256
    /* Connected TCP: both directions plus the shared close. */
    public static let StreamDuplexOperations: UInt64 = 1 | 4 | 512 | 256

    public init(operations: UInt64, maxPayloadBytes: Int64, maxNativeBytes: Int64) {
        this.operations = operations
        this.maxPayloadBytes = maxPayloadBytes
        this.maxNativeBytes = maxNativeBytes
    }
}

public struct EngineLimits {
    public let ordinaryNativeBytes: Int64
    public let ordinaryCompletions: Int64
    public let maxBindings: Int64

    public init(ordinaryNativeBytes: Int64, ordinaryCompletions: Int64, maxBindings: Int64) {
        this.ordinaryNativeBytes = ordinaryNativeBytes
        this.ordinaryCompletions = ordinaryCompletions
        this.maxBindings = maxBindings
    }
}
