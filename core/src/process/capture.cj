package oros.process

import oros.bytes.ByteView
import oros.concurrent.{ScopeTask, spawnScoped}
import oros.io.{DirectReader, DirectStream, DirectStreamWriter, IOErrorKind, IOException, IOOptions,
    StreamViews}
import std.sync.Monitor

/*
 * How one standard stream actually ended.
 *
 * `Finished` is the lane's own real end: EOF for a read direction, the whole
 * input accepted for stdin, or an empty input. `IoFailure` is a terminal I/O
 * error of this lane. `EngineStopped` is the engine withdrawing the capture: it
 * is never reported as if the child had finished writing, and a real EOF that
 * already happened is never rewritten into it.
 */
public enum ProcessLaneEnd <: Equatable<ProcessLaneEnd> {
    | Finished
    | IoFailure
    | EngineStopped
    /* The lane ended on a non-I/O refusal, carried separately by its caller. */
    | RequestRefused

    /* True only for the same terminal fate, so a stopped lane is never EOF. */
    public operator func ==(other: ProcessLaneEnd): Bool {
        match ((this, other)) {
            case (ProcessLaneEnd.Finished, ProcessLaneEnd.Finished) => true
            case (ProcessLaneEnd.IoFailure, ProcessLaneEnd.IoFailure) => true
            case (ProcessLaneEnd.EngineStopped, ProcessLaneEnd.EngineStopped) => true
            case (ProcessLaneEnd.RequestRefused, ProcessLaneEnd.RequestRefused) => true
            case _ => false
        }
    }
}

/*
 * A lane's terminal non-I/O fault, kept as the object that was raised.
 *
 * The adapter may refuse a request with a program fault after earlier bytes
 * were already delivered. That is not an `IOException` and carries no progress
 * of its own, so it travels here with its identity intact while the lane's
 * trusted earlier bytes stay in `prefix`, `observedBytes` and `stdinBytes`.
 */
public enum ProcessLaneRefusal {
    | Fault(Exception)
    | Faulted(Error)
}

/*
 * Failure of releasing one local end after its lane work was over.
 *
 * It stays out of the lane's terminal failure and out of the capture's raised
 * exceptions: a release fault is separate evidence, so the lane's prefix,
 * observed count and terminal status remain exactly as they were.
 */
public enum ProcessReleaseFailure {
    | IoFailure(IOException)
    | Raised(Exception)
    | RaisedError(Error)
    /* Two real release faults for one end, kept as the objects raised. */
    | Both(ProcessReleasePair)
}

/* The two faults of one end when both its pump and the engine abort reported. */
public class ProcessReleasePair {
    public let first: ProcessReleaseFailure
    public let second: ProcessReleaseFailure

    public init(first: ProcessReleaseFailure, second: ProcessReleaseFailure) {
        this.first = first
        this.second = second
    }
}

/*
 * Independent evidence for one captured output stream.
 *
 * `prefix` is exactly the retained bytes, stored in this stream's own
 * budget-sized array, which the result owns. `observedBytes` counts every byte
 * delivered — from a failing request, and past the budget — while
 * `observedAtLeast` marks saturation at `Int64.Max` without shortening the
 * drain. `overflow` latches on the first unretained byte. `failure`, `end` and
 * `releaseFailure` keep the lane's terminal error, how it ended, and what
 * releasing the end separately reported.
 */
public struct ProcessOutput {
    public let prefix: ByteView
    public let observedBytes: Int64
    public let observedAtLeast: Bool
    public let overflow: Bool
    public let failure: Option<IOException>
    public let refusal: Option<ProcessLaneRefusal>
    public let end: ProcessLaneEnd
    public let releaseFailure: Option<ProcessReleaseFailure>

    /* Package-internal: only a real drain may publish these counts. */
    init(prefix: ByteView, observedBytes: Int64, observedAtLeast: Bool, overflow: Bool,
        failure: Option<IOException>, refusal: Option<ProcessLaneRefusal>, end: ProcessLaneEnd,
        releaseFailure: Option<ProcessReleaseFailure>) {
        this.prefix = prefix
        this.observedBytes = observedBytes
        this.observedAtLeast = observedAtLeast
        this.overflow = overflow
        this.failure = failure
        this.refusal = refusal
        this.end = end
        this.releaseFailure = releaseFailure
    }

    /* The same end with the engine's abort evidence folded into its release. */
    func withOwnerRelease(later: Option<ProcessReleaseFailure>): ProcessOutput {
        ProcessOutput(prefix, observedBytes, observedAtLeast, overflow, failure, refusal, end,
            mergedRelease(releaseFailure, later))
    }
}

/*
 * One capture's three lanes, after all three pumps retired and each local end
 * was either released by its own lane or left to the engine's ordered abort.
 * Exit observation and reaping are separate barriers owned by the process
 * engine, so a child that inherited a pipe can still be alive here.
 */
public struct ProcessStreamsCapture {
    public let stdinBytes: Int64
    public let stdinFailure: Option<IOException>
    public let stdinRefusal: Option<ProcessLaneRefusal>
    public let stdinEnd: ProcessLaneEnd
    public let stdinReleaseFailure: Option<ProcessReleaseFailure>
    public let stdout: ProcessOutput
    public let stderr: ProcessOutput

    init(stdinBytes: Int64, stdinFailure: Option<IOException>, stdinRefusal: Option<ProcessLaneRefusal>,
        stdinEnd: ProcessLaneEnd, stdinReleaseFailure: Option<ProcessReleaseFailure>,
        stdout: ProcessOutput, stderr: ProcessOutput) {
        this.stdinBytes = stdinBytes
        this.stdinFailure = stdinFailure
        this.stdinRefusal = stdinRefusal
        this.stdinEnd = stdinEnd
        this.stdinReleaseFailure = stdinReleaseFailure
        this.stdout = stdout
        this.stderr = stderr
    }

    /*
     * The same capture with the engine's ordered-abort evidence folded into each
     * release field: index 0 stdin, 1 stdout, 2 stderr. Called after stdin and
     * then both outputs were aborted, before publishing.
     *
     * Only those three fields can differ; prefixes, counts, overflow flags,
     * terminal failures and lane ends are carried over, and a pump's own release
     * fault is kept beside the abort's. Returns a value, so anything already
     * handed out is unchanged.
     */
    public func withOwnerReleases(releases: Array<Option<ProcessReleaseFailure>>): ProcessStreamsCapture {
        if (releases.size != 3) {
            throw IllegalArgumentException("A capture has exactly three local ends")
        }
        ProcessStreamsCapture(stdinBytes, stdinFailure, stdinRefusal, stdinEnd,
            mergedRelease(stdinReleaseFailure, releases[0]),
            stdout.withOwnerRelease(releases[1]), stderr.withOwnerRelease(releases[2]))
    }
}

/*
 * Combines a pump's own release evidence with the engine's abort evidence for one
 * end.
 *
 * The pump's report is own-order-first and always survives: it is what the lane
 * actually observed before the engine took the end over. When both exist, the
 * pump's fault remains the surfaced one and the abort's fault is retained beside
 * it, so neither piece of evidence is dropped. When only one exists it is
 * returned unchanged.
 */
private func mergedRelease(recorded: Option<ProcessReleaseFailure>,
    later: Option<ProcessReleaseFailure>): Option<ProcessReleaseFailure> {
    if (let Some(abort) <- later) {
        if (let Some(own) <- recorded) {
            return Some(addRelease(own, abort))
        }
        return Some(abort)
    }
    recorded
}

/*
 * Adds one observation to an existing evidence chain without duplicating a
 * physical cause. The same raised object seen again is the same evidence; two
 * distinct objects are two real faults and both are kept, in observation order.
 */
private func addRelease(recorded: ProcessReleaseFailure,
    later: ProcessReleaseFailure): ProcessReleaseFailure {
    if (retainsRelease(recorded, later)) { return recorded }
    match (later) {
        /* Flatten a pair so each component is deduplicated on its own. */
        case Both(pair) => addRelease(addRelease(recorded, pair.first), pair.second)
        case _ => ProcessReleaseFailure.Both(ProcessReleasePair(recorded, later))
    }
}

/* Whether this evidence chain already holds exactly this raised object. */
private func retainsRelease(container: ProcessReleaseFailure,
    candidate: ProcessReleaseFailure): Bool {
    if (sameReleaseFailure(container, candidate)) { return true }
    match (container) {
        case Both(pair) => retainsRelease(pair.first, candidate) ||
            retainsRelease(pair.second, candidate)
        case _ => false
    }
}

/*
 * Identity comparison for release evidence, package-internal so tests can
 * assert that a reported fault is the object that was actually raised. Value
 * equality would conflate two separately raised failures of the same status.
 */
internal func sameReleaseFailure(left: ProcessReleaseFailure,
    right: ProcessReleaseFailure): Bool {
    match ((left, right)) {
        case (IoFailure(a), IoFailure(b)) => refEq(a, b)
        case (Raised(a), Raised(b)) => refEq(a, b)
        case (RaisedError(a), RaisedError(b)) => refEq(a, b)
        case (Both(a), Both(b)) => sameReleaseFailure(a.first, b.first) &&
            sameReleaseFailure(a.second, b.second)
        case _ => false
    }
}

/*
 * The memory one capture may use, allocated up front and consumed once.
 *
 * The engine reserves it before constructing this, so only the accounted copies
 * happen here: one stdin snapshot, an exact store per output, and one scratch
 * per drain. Nothing later grows or re-reserves. A caller that abandons the
 * buffers must `clear()` them; consuming them empties this object, so no
 * long-lived handle keeps a capture's memory alive.
 */
public class ProcessCaptureBuffers {
    private var memory: ?CaptureMemory

    public init(input: ByteView, limits: ProcessCaptureLimits, chunkBytes: Int64) {
        memory = Some(CaptureMemory(input, limits, chunkBytes, None))
    }

    private init(input: ByteView, limits: ToolLimits, chunkBytes: Int64, onLimit: (ToolEnd) -> Unit) {
        memory = Some(CaptureMemory(input, limits.retain, chunkBytes, Some(ToolBudget(limits, onLimit))))
    }

    /// Notifies once outside the accounting lock, including failure prefixes.
    /// The callback must not block. A tie selects the combined output limit.
    public static func forTool(input: ByteView, limits: ToolLimits, chunkBytes: Int64,
        onLimit: (ToolEnd) -> Unit): ProcessCaptureBuffers {
        ProcessCaptureBuffers(input, limits, chunkBytes, onLimit)
    }

    public func clear(): Unit { memory = None }

    internal func fetch(): CaptureMemory {
        if (let Some(owned) <- memory) {
            clear()
            return owned
        }
        throw IllegalStateException("Capture buffers were already consumed")
    }
}

internal struct CaptureOutput {
    let store: Array<Byte>
    let scratch: Array<Byte>
    let accepted: ?((Int64) -> Unit)

    init(capacity: Int64, chunkBytes: Int64, budget: ?ToolBudget, stdout: Bool) {
        store = Array<Byte>(capacity, repeat: 0)
        scratch = Array<Byte>(chunkBytes, repeat: 0)
        accepted = if (let Some(meter) <- budget) {
            Some({ count: Int64 => meter.accept(count, stdout) })
        } else { None }
    }
}

internal struct CaptureMemory {
    let input: ByteView
    let stdout: CaptureOutput
    let stderr: CaptureOutput
    let chunkBytes: Int64
    let budget: ?ToolBudget

    init(input: ByteView, limits: ProcessCaptureLimits, chunkBytes: Int64, budget: ?ToolBudget) {
        if (chunkBytes <= 0) { throw IllegalArgumentException("Capture scratch must not be empty") }
        this.input = if (input.size == 0) { ByteView.empty } else { ByteView(input.toArray()) }
        this.budget = budget
        stdout = CaptureOutput(limits.stdoutBytes, chunkBytes, budget, true)
        stderr = CaptureOutput(limits.stderrBytes, chunkBytes, budget, false)
        this.chunkBytes = chunkBytes
    }
}

/*
 * The start gate shared by one capture's three pumps.
 *
 * Pumps wait here before their first read or write, so a capture that is never
 * activated performs no I/O at all. Activation is nonallocating and only takes
 * this gate, which keeps it safe while the caller still holds its own admission
 * gate. Discarding wakes prestart pumps so they retire without touching a stream.
 */
private class PumpGate {
    private static let Prestart: Int64 = 0
    private static let Activated: Int64 = 1
    private static let Discarded: Int64 = 2

    private let gate = Monitor()
    private var phase: Int64 = PumpGate.Prestart

    func activate(): Unit {
        synchronized(gate) {
            if (phase == PumpGate.Prestart) { phase = PumpGate.Activated }
            gate.notifyAll()
        }
    }

    func discard(): Unit {
        synchronized(gate) {
            if (phase == PumpGate.Prestart) { phase = PumpGate.Discarded }
            gate.notifyAll()
        }
    }

    /* True only when the capture was activated; a discarded pump must do nothing. */
    func awaitStart(): Bool {
        synchronized(gate) {
            while (phase == PumpGate.Prestart) { gate.wait() }
            phase == PumpGate.Activated
        }
    }

    func isActivated(): Bool { synchronized(gate) { phase == PumpGate.Activated } }
}

/*
 * The engine's stop latch, shared by one capture's three pumps.
 *
 * It only carries intent: `stop()` runs before the engine aborts stdin and then
 * the outputs, so that order stays the engine's. A pump checks it before its
 * next request (retiring `EngineStopped`) and before releasing its own end (so
 * it cannot race the abort); `stop()` shares that gate with both checks. Not a
 * syscall barrier — a request already with the provider may still complete, and
 * the engine's fence handles cross-session submission. A lane that already
 * reached EOF or recorded a terminal I/O error keeps its own result.
 */
private class LaneStop {
    private let gate = Monitor()
    private var latched = false
    var supervised = false

    // A tool's private endpoints cannot be closed by an outside observer.
    // Withdrawal reports Closed, while a peer exit produces EOF or BrokenPipe.
    func ownerWithdrawal(): Bool { supervised || isLatched() }

    /* Nonallocating and nonthrowing; safe before, during, or after activation. */
    func stop(): Unit {
        synchronized(gate) {
            latched = true
            gate.notifyAll()
        }
    }

    /* Cheap pre-submission check, taken before every request. */
    func isLatched(): Bool { synchronized(gate) { latched } }

    /*
     * True when this pump may release its own end. A latched stop means the
     * engine owns that release, so the pump must not close the end itself.
     */
    func claimSelfRelease(): Bool {
        synchronized(gate) { !latched }
    }
}

/* What the feeder lane reports. */
private struct StdinReport {
    let bytes: Int64
    let failure: Option<IOException>
    let refusal: Option<ProcessLaneRefusal>
    let end: ProcessLaneEnd
    let release: Option<ProcessReleaseFailure>

    init(bytes: Int64, failure: Option<IOException>, refusal: Option<ProcessLaneRefusal>,
        end: ProcessLaneEnd, release: Option<ProcessReleaseFailure>) {
        this.bytes = bytes
        this.failure = failure
        this.refusal = refusal
        this.end = end
        this.release = release
    }
}

/*
 * Joins every task that was actually started, even after one of them raised, so
 * a still-running sibling is never abandoned behind a fault. The earliest fault
 * in join order is kept together with whether it was raised as an `Exception` or
 * an `Error`, so a later fault of the other class cannot displace it.
 */
private class JoinLatch {
    private var firstException: Option<Exception> = None
    private var firstError: Option<Error> = None
    private var firstIsError = false
    private var recorded = false

    func join<T>(task: ScopeTask<T>): Option<T> {
        var value: Option<T> = Option<T>.None
        try {
            value = Some(task.await())
        } catch (e: Exception) {
            if (!recorded) {
                recorded = true
                firstIsError = false
            }
            if (firstException.isNone()) { firstException = Some(e) }
        } catch (e: Error) {
            if (!recorded) {
                recorded = true
                firstIsError = true
            }
            if (firstError.isNone()) { firstError = Some(e) }
        }
        value
    }

    /* Throws the earliest original fault, in the class it was raised as. */
    func raise(): Unit {
        if (recorded && firstIsError) {
            if (let Some(error) <- firstError) { throw error }
        }
        if (let Some(error) <- firstException) { throw error }
        if (let Some(error) <- firstError) { throw error }
    }
}

private func joinQuietly<T>(task: Option<ScopeTask<T>>): Unit {
    if (let Some(started) <- task) {
        try {
            started.await()
        } catch (_: Exception) {
            ()
        } catch (_: Error) {
            ()
        }
    }
}

/*
 * Retires pumps without any I/O: wakes prestart pumps and joins those that were
 * started, so no task is left waiting on a capture that never became usable.
 */
private func retirePumps(gate: PumpGate, stdout: Option<ScopeTask<Option<ProcessOutput>>>,
    stderr: Option<ScopeTask<Option<ProcessOutput>>>,
    stdin: Option<ScopeTask<Option<StdinReport>>>): Unit {
    gate.discard()
    joinQuietly(stdout)
    joinQuietly(stderr)
    joinQuietly(stdin)
}

/* A short result must fit the request that produced it; anything else is a fault. */
private func requireProgress(count: Int64, requested: Int64, side: String): Int64 {
    if (count < 0 || count > requested) {
        throw IllegalStateException("${side} reported an invalid byte count")
    }
    count
}

/*
 * Saturating observation counter.
 *
 * Exactly Int64.Max is representable. Only a further byte latches "at least";
 * neither case ends the drain.
 */
internal struct ObservedCount {
    private var total: Int64
    private var saturated: Bool

    /* A value accumulator: tests may start it at any representable count. */
    init(initial!: Int64 = 0) {
        if (initial < 0) { throw IllegalArgumentException("Negative observed count") }
        this.total = initial
        this.saturated = false
    }

    mut func add(count: Int64): Unit {
        if (count <= 0) { return }
        if (saturated || count > Int64.Max - total) {
            total = Int64.Max
            saturated = true
        } else {
            total += count
        }
    }

    prop bytes: Int64 { get() { total } }
    prop atLeast: Bool { get() { saturated } }
}

/* One output drain's outcome before any stream is released. */
internal struct OutputDrain {
    let retained: Int64
    let overflow: Bool
    let stopped: Bool
    let failure: Option<IOException>
    let refusal: Option<ProcessLaneRefusal>
    let observed: ObservedCount

    init(retained: Int64, overflow: Bool, stopped: Bool, failure: Option<IOException>,
        refusal: Option<ProcessLaneRefusal>, observed: ObservedCount) {
        this.retained = retained
        this.overflow = overflow
        this.stopped = stopped
        this.failure = failure
        this.refusal = refusal
        this.observed = observed
    }
}

/* One stdin feed's outcome before the parent write end is collapsed. */
internal struct InputFeed {
    let accepted: Int64
    let failure: Option<IOException>
    let refusal: Option<ProcessLaneRefusal>
    let stopped: Bool

    init(accepted: Int64, failure: Option<IOException>, refusal: Option<ProcessLaneRefusal>,
        stopped: Bool) {
        this.accepted = accepted
        this.failure = failure
        this.refusal = refusal
        this.stopped = stopped
    }
}

/*
 * The drain itself, independent of any stream type.
 *
 * `read` fills the scratch and returns a short count, or throws the terminal
 * `IOException` carrying the bytes that same request already delivered. The
 * scratch size bounds one request, retention stops at the store but draining
 * does not, and counting saturates without shortening the drain.
 */
internal func drainOutputInto(store: Array<Byte>, scratch: Array<Byte>, observed: ObservedCount,
    shouldStop: () -> Bool, read: (Array<Byte>) -> Int64, accepted!: ?((Int64) -> Unit) = None): OutputDrain {
    var counter = observed
    var retained: Int64 = 0
    var overflow = false
    var stopped = false
    var failure: Option<IOException> = None
    var refusal: Option<ProcessLaneRefusal> = None
    var draining = true
    while (draining) {
        if (shouldStop()) {
            stopped = true
            break
        }
        var count: Int64 = 0
        var problem: Option<IOException> = None
        try {
            count = read(scratch)
        } catch (e: IOException) {
            /* The failing request still delivers its prefix into the scratch. */
            count = requireProgress(e.transferred, scratch.size, "Reader")
            problem = Some(e)
        } catch (e: Exception) {
            /*
             * A refusal is not an I/O result and carries no progress of its own.
             * Bytes it delivered are not trusted, so nothing is counted here;
             * the lane keeps exactly what earlier successful requests yielded.
             */
            refusal = Some(ProcessLaneRefusal.Fault(e))
            draining = false
        } catch (e: Error) {
            refusal = Some(ProcessLaneRefusal.Faulted(e))
            draining = false
        }
        if (problem.isNone()) { count = requireProgress(count, scratch.size, "Reader") }
        if (count > 0) {
            counter.add(count)
            if (let Some(record) <- accepted) { record(count) }
            /* Past the budget the bytes are counted and dropped; overflow latches. */
            if (!overflow) {
                let room = store.size - retained
                let take = if (count <= room) { count } else { room }
                if (take > 0) {
                    ByteView(scratch).slice(0, take).copyTo(store, destinationOffset: retained)
                    retained += take
                }
                if (take < count) { overflow = true }
            }
        }
        if (let Some(e) <- problem) {
            failure = Some(e)
            draining = false
        } else if (count == 0) {
            draining = false
        }
    }
    OutputDrain(retained, overflow, stopped, failure, refusal, counter)
}

/*
 * The stdin feed itself, independent of any stream type.
 *
 * `write` accepts a prefix of the request, or throws the terminal `IOException`
 * carrying what that request accepted. A nonempty request that accepts nothing
 * is this call's `WriteZero` with progress 0, while `accepted` stays the lane's
 * aggregate.
 */
internal func feedInputInto(input: ByteView, chunkBytes: Int64, shouldStop: () -> Bool,
    write: (ByteView) -> Int64): InputFeed {
    var accepted: Int64 = 0
    var failure: Option<IOException> = None
    var refusal: Option<ProcessLaneRefusal> = None
    var stopped = false
    var feeding = true
    while (feeding && accepted < input.size) {
        if (shouldStop()) {
            stopped = true
            break
        }
        let left = input.size - accepted
        let request = input.slice(accepted, if (left < chunkBytes) { left } else { chunkBytes })
        var count: Int64 = 0
        var problem: Option<IOException> = None
        try {
            count = write(request)
        } catch (e: IOException) {
            count = requireProgress(e.transferred, request.size, "Writer")
            problem = Some(e)
        } catch (e: Exception) {
            /* No progress is trusted from a refused request; earlier stays. */
            refusal = Some(ProcessLaneRefusal.Fault(e))
            feeding = false
        } catch (e: Error) {
            refusal = Some(ProcessLaneRefusal.Faulted(e))
            feeding = false
        }
        /* A refusal is not a completed request, so it cannot be WriteZero. */
        if (problem.isNone() && refusal.isNone()) {
            count = requireProgress(count, request.size, "Writer")
            if (count == 0) {
                problem = Some(IOException(IOErrorKind.WriteZero, "Writer accepted no bytes",
                    transferred: 0))
            }
        }
        accepted += count
        if (let Some(e) <- problem) {
            failure = Some(e)
            feeding = false
        }
    }
    InputFeed(accepted, failure, refusal, stopped)
}

/*
 * The lane's terminal fate, from the strongest evidence it actually has.
 *
 * A recorded `IOException` stays an I/O failure unless it is `Closed` under a
 * latched stop, which is the engine withdrawing its end rather than EOF. A
 * refusal is its own fate and is never reported as either. A lane the engine
 * stopped before it reached any real end is `EngineStopped`: a stop is never
 * rewritten into the lane's own EOF.
 */
internal func laneEndOf(failure: Option<IOException>, refusal: Option<ProcessLaneRefusal>,
    stopped: Bool): ProcessLaneEnd {
    if (refusal.isSome()) { return ProcessLaneEnd.RequestRefused }
    if (let Some(error) <- failure) {
        if (error.kind == IOErrorKind.Closed && stopped) { ProcessLaneEnd.EngineStopped } else {
            ProcessLaneEnd.IoFailure
        }
    } else if (stopped) {
        ProcessLaneEnd.EngineStopped
    } else {
        ProcessLaneEnd.Finished
    }
}

/*
 * Classifies one lane's end without letting a late latch rewrite a real end.
 *
 * The lane's own `stopped` observation is authoritative when it produced no
 * terminal fault: a drain that already saw EOF stays `Finished` even if the
 * engine latched a stop immediately afterwards. Only a `Closed` fault is judged
 * against the shared latch, because that is how the engine withdraws an end.
 */
internal func laneEndAfter(failure: Option<IOException>, refusal: Option<ProcessLaneRefusal>,
    observedStop: Bool, latchedStop: Bool): ProcessLaneEnd {
    laneEndOf(failure, refusal, observedStop || (failure.isSome() && latchedStop))
}

/*
 * Releases one local end after its lane work is over.
 *
 * All three process pipe ends use the same idempotent abort the engine's own
 * shutdown uses: no end here buffers data, and the abort still releases the
 * descriptor, so a clean stdin release delivers exactly the same EOF to the
 * child as a close would while a repeated release stays a no-op. The fault is
 * returned, never raised: a release is separate evidence from the lane's own
 * outcome. Default options carry no token or deadline, so a superseded release
 * is classified by `releaseOutcomeOf` and a real fault keeps its identity.
 */
private func releaseOwned(end: DirectStream): Option<ProcessReleaseFailure> {
    try {
        end.abort()
    } catch (e: IOException) {
        return releaseOutcomeOf(e)
    } catch (e: Exception) {
        return Some(ProcessReleaseFailure.Raised(e))
    } catch (e: Error) {
        return Some(ProcessReleaseFailure.RaisedError(e))
    }
    Option<ProcessReleaseFailure>.None
}

/*
 * How a release's `IOException` counts as evidence.
 *
 * `Closed` means the end was already released and `Cancelled` means the owner
 * upgraded this close into an abort. The engine reports either one as a bare
 * status whose only causes are the same bare supersession, so that shape is not
 * damage and is not reported. The classification is by what the error actually
 * carries: a superseding status that still carries a native code, progress, or
 * any genuine cause holds a real release fault and is retained with its
 * identity instead of being swallowed. Every other status, including a native
 * `EIO`, is retained exactly once.
 */
internal func releaseOutcomeOf(error: IOException): Option<ProcessReleaseFailure> {
    if (isPlainSupersession(error)) { return Option<ProcessReleaseFailure>.None }
    Some(ProcessReleaseFailure.IoFailure(error))
}

/*
 * True only for a release withdrawn by its owner: a negative supersession kind
 * with no native code, no progress, and no cause that is anything else.
 */
private func isPlainSupersession(error: IOException): Bool {
    if (error.kind != IOErrorKind.Closed && error.kind != IOErrorKind.Cancelled) { return false }
    if (error.nativeStatus != 0 || error.transferred != 0) { return false }
    for (cause in error.causes) {
        match (cause) {
            case nested: IOException =>
                if (!isPlainSupersession(nested)) { return false }
            case _ => return false
        }
    }
    true
}

/* The pump's own end release, skipped once the engine's stop latch owns it. */
private func releaseUnlessStopped(end: DirectStream,
    stop: LaneStop): Option<ProcessReleaseFailure> {
    if (!stop.claimSelfRelease()) { return Option<ProcessReleaseFailure>.None }
    releaseOwned(end)
}

/*
 * Supplies the whole input, then collapses the parent write end so the child
 * sees EOF. The end is collapsed whether the input was empty, fully accepted or
 * failed, unless the engine's stop already owns that release.
 */
private func pumpInput(writer: DirectStreamWriter, end: DirectStream, input: ByteView,
    chunkBytes: Int64, gate: PumpGate, stop: LaneStop): Option<StdinReport> {
    if (!gate.awaitStart()) { return Option<StdinReport>.None }
    let lane = IOOptions()
    let fed = feedInputInto(input, chunkBytes, { => stop.isLatched() },
        { request => writer.write(request, options: lane) })
    /* Asked once, after the lane's own work, so one owner decides the release. */
    let release = releaseUnlessStopped(end, stop)
    /*
     * A stop the lane itself observed before its work was over ends it as
     * stopped; a completed feed stays finished even if the latch moved later.
     */
    let endKind = laneEndAfter(fed.failure, fed.refusal, fed.stopped, stop.ownerWithdrawal())
    Some(StdinReport(fed.accepted, fed.failure, fed.refusal, endKind, release))
}

/*
 * Drains one output end through the shared drain, then releases its own end
 * unless the engine's stop latch already owns that release.
 */
private func pumpOutput(reader: DirectReader, end: DirectStream, output: CaptureOutput,
    gate: PumpGate, stop: LaneStop): Option<ProcessOutput> {
    if (!gate.awaitStart()) { return Option<ProcessOutput>.None }
    let lane = IOOptions()
    var release: ?ProcessReleaseFailure = None
    let drained = try {
        drainOutputInto(output.store, output.scratch, ObservedCount(),
            { => stop.isLatched() }, { target => reader.read(target, options: lane) }, accepted: output.accepted)
    } finally {
        release = releaseUnlessStopped(end, stop)
    }
    /*
     * A drain that already reached its real EOF stays finished; only a stop
     * the drain itself observed, or the engine's withdrawal of the end,
     * reports `EngineStopped`.
     */
    let endKind = laneEndAfter(drained.failure, drained.refusal, drained.stopped, stop.ownerWithdrawal())
    /* The retained store is the prefix storage; the result owns it from here. */
    Some(ProcessOutput(ByteView(output.store).slice(0, drained.retained), drained.observed.bytes,
        drained.observed.atLeast, drained.overflow, drained.failure, drained.refusal, endKind,
        release))
}

/*
 * A capture whose three standard-stream pumps exist but have not started.
 *
 * Each pump waits on the shared start gate and does no I/O before `activate`, so
 * construction can precede the caller's final commit. Buffer ownership moves
 * here, emptying the caller's `ProcessCaptureBuffers`.
 *
 * Lifecycle: `activate()` then `awaitStreams()`, or `discard()` for prestart
 * rollback; `stop()` may be called at any point by the engine's shutdown path,
 * before it aborts stdin and then the outputs.
 */
public class PreparedProcessCapture {
    private let gate: PumpGate
    private let laneStop: LaneStop
    private var stdoutTask: Option<ScopeTask<Option<ProcessOutput>>> = None
    private var stderrTask: Option<ScopeTask<Option<ProcessOutput>>> = None
    private var stdinTask: Option<ScopeTask<Option<StdinReport>>> = None
    private let settleGate = Monitor()
    private let latch = JoinLatch()
    private var settled = false

    public init(stdin: StreamViews, stdout: StreamViews, stderr: StreamViews,
        buffers: ProcessCaptureBuffers) {
        let pumpGate = PumpGate()
        this.gate = pumpGate
        let stopLatch = LaneStop()
        this.laneStop = stopLatch
        let stdinEnd = stdin.direct
        let stdoutEnd = stdout.direct
        let stderrEnd = stderr.direct
        /*
         * Every direction is resolved before anything is spawned or taken from
         * the buffers. A profile that does not carry the expected side is an
         * argument error that leaves both the caller's ends and buffers intact.
         */
        let inputWriter = stdinEnd.writer.getOrThrow()
        let stdoutReader = stdoutEnd.reader.getOrThrow()
        let stderrReader = stderrEnd.reader.getOrThrow()
        /*
         * `fetch` clears the caller's buffers in the same step, so ownership can
         * never be duplicated. Each pump then captures only its own store,
         * scratch and chunk bound.
         */
        let memory = buffers.fetch()
        if (let Some(meter) <- memory.budget) {
            stopLatch.supervised = true
            // A failed notification must unblock siblings before awaitStreams
            // can join them and rethrow the original callback failure.
            meter.onFailure = Some({ =>
                stopLatch.stop()
                _ = releaseOwned(stdinEnd)
                _ = releaseOwned(stdoutEnd)
                _ = releaseOwned(stderrEnd)
            })
        }
        /*
         * Pumps that start must always be woken and joined, so the cleanup runs
         * on both paths: it retires them without I/O and rethrows the original
         * refusal, after every started sibling has actually exited.
         */
        try {
            this.stdoutTask = Some(spawnScoped { pumpOutput(stdoutReader, stdoutEnd,
                memory.stdout, pumpGate, stopLatch) })
            this.stderrTask = Some(spawnScoped { pumpOutput(stderrReader, stderrEnd,
                memory.stderr, pumpGate, stopLatch) })
            this.stdinTask = Some(spawnScoped { pumpInput(inputWriter, stdinEnd, memory.input,
                memory.chunkBytes, pumpGate, stopLatch) })
        } catch (e: Exception) {
            retirePumps(pumpGate, this.stdoutTask, this.stderrTask, this.stdinTask)
            throw e
        } catch (e: Error) {
            retirePumps(pumpGate, this.stdoutTask, this.stderrTask, this.stdinTask)
            throw e
        }
    }

    /*
     * Starts all three pumps. Nonallocating, nonthrowing, and lock-short: it
     * only takes the gate, so it may be called under the caller's admission gate.
     */
    public func activate(): Unit { gate.activate() }

    /*
     * Latches the engine's stop; it never closes an end, so the engine's own
     * ordering (stdin, then both outputs) stays authoritative. Afterwards no
     * pump issues another request or self-closes, which removes the race with
     * cross-session shutdown. Local decision barrier only, not a syscall fence.
     * Idempotent, nonthrowing, safe at any point.
     */
    public func stop(): Unit { laneStop.stop() }

    /*
     * Wakes and joins prestart pumps. Performs no I/O, closes no stream and
     * reports nothing: the caller's rollback owns the ends and delivers its own
     * original failure. Idempotent and nonthrowing.
     */
    public func discard(): Unit {
        synchronized(settleGate) {
            if (settled) { return }
            settled = true
        }
        retirePumps(gate, stdoutTask, stderrTask, stdinTask)
        stdoutTask = None
        stderrTask = None
        stdinTask = None
    }

    /*
     * Joins the three activated pumps and publishes their evidence.
     *
     * Every started pump is joined before anything is reported, so a fault in one
     * direction never abandons a sibling still draining. The earliest original
     * fault, in join order, is rethrown as this capture's failure; lane failures
     * themselves are results, not exceptions.
     */
    public func awaitStreams(): ProcessStreamsCapture {
        synchronized(settleGate) {
            if (settled) { throw IllegalStateException("Capture was already settled") }
            if (!gate.isActivated()) {
                throw IllegalStateException("Capture streams must be activated before they are awaited")
            }
            settled = true
        }
        let stdoutReport = if (let Some(task) <- stdoutTask) { latch.join(task) } else {
            Option<Option<ProcessOutput>>.None
        }
        let stderrReport = if (let Some(task) <- stderrTask) { latch.join(task) } else {
            Option<Option<ProcessOutput>>.None
        }
        let stdinReport = if (let Some(task) <- stdinTask) { latch.join(task) } else {
            Option<Option<StdinReport>>.None
        }
        stdoutTask = None
        stderrTask = None
        stdinTask = None
        latch.raise()
        let input = requireJoined(stdinReport)
        ProcessStreamsCapture(input.bytes, input.failure, input.refusal, input.end, input.release,
            requireJoined(stdoutReport), requireJoined(stderrReport))
    }
}

/*
 * A joined pump always has a report once the capture was activated: the outer
 * option says the pump was joined, the inner one says it ran past its gate.
 */
private func requireJoined<T>(report: Option<Option<T>>): T {
    if (let Some(joined) <- report) {
        if (let Some(value) <- joined) { return value }
    }
    throw IllegalStateException("A capture pump retired without a result")
}
