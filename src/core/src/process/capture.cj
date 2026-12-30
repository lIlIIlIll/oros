package oros.process

import oros.bytes.ByteView
import oros.concurrent.{ScopeTask, spawnScoped}
import oros.io.{DirectReader, DirectStream, DirectStreamWriter, IOErrorKind, IOException, IOOptions,
    StreamViews}
import std.sync.Monitor

/**
 * 区分单路传输实际结束的原因。引擎撤回不能冒充 EOF，也不会改写已发生的正常结束。
 */
public enum ProcessLaneEnd <: Equatable<ProcessLaneEnd> {
    /**
     * 输出已读到 EOF，或标准输入已全部被接受，包括空输入。
     */
    | Finished
    /**
     * 本路因终止性 I/O 错误结束。
     */
    | IoFailure
    /**
     * 引擎停止了本路，未观察到正常结束。
     */
    | EngineStopped
    /**
     * 本路请求被非 I/O 故障拒绝，原始对象另行保存。
     */
    | RequestRefused

    /**
     * 按终态种类比较，不把引擎停止等同于正常完成。
     * @param other 另一传输终态。
     * @return 仅在两者属于同一分支时为真。
     */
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

/**
 * 保留拒绝请求的非 I/O 故障对象。该请求不提供额外进度，之前确认的传输量仍有效。
 */
public enum ProcessLaneRefusal {
    /**
     * 以 Exception 抛出的原始拒绝对象。
     */
    | Fault(Exception)
    /**
     * 以 Error 抛出的原始拒绝对象。
     */
    | Faulted(Error)
}

/**
 * 单独记录本地端点释放失败，不覆盖本路传输的前缀、计数或终态。
 */
public enum ProcessReleaseFailure {
    /**
     * 释放端点时报出的原始 I/O 异常。
     */
    | IoFailure(IOException)
    /**
     * 释放端点时抛出的其他 Exception 对象。
     */
    | Raised(Exception)
    /**
     * 释放端点时抛出的 Error 对象。
     */
    | RaisedError(Error)
    /**
     * 同一端点存在多项释放故障，以有序对保留。
     */
    | Both(ProcessReleasePair)
}

/**
 * 按观察先后组合同一端点的释放故障，例如传输任务释放失败后引擎中止又失败。
 */
public class ProcessReleasePair {
    /**
     * 保留先前的释放记录。
     * @return 先观察到的故障或故障组合。
     */
    public let first: ProcessReleaseFailure
    /**
     * 补充后续释放记录。
     * @return 后观察到的故障或故障组合。
     */
    public let second: ProcessReleaseFailure

    /**
     * 按给定顺序保存两项记录，不改写原始异常。
     * @param first 先前的释放故障。
     * @param second 随后观察到的释放故障。
     */
    public init(first: ProcessReleaseFailure, second: ProcessReleaseFailure) {
        this.first = first
        this.second = second
    }
}

/**
 * 记录一路输出独立的保留前缀、全部观察量及结束原因，截断保留不等于停止排空。
 */
public struct ProcessOutput {
    /**
     * 只展示本路预算内实际收到的前缀，底层存储由结果持有。
     * @return 保留字节的视图，未保留任何字节时为空。
     */
    public let prefix: ByteView
    /**
     * 累计本路交付的所有字节，包含失败请求的有效前缀和未保留的字节。
     * @return 观察字节数，超过 Int64.Max 时饱和。
     */
    public let observedBytes: Int64
    /**
     * 区分恰好达到计数上限和真实总数已超出上限。
     * @return 仅实际字节数超过 Int64.Max 时为真，此时观察量为下界。
     */
    public let observedAtLeast: Bool
    /**
     * 标识是否已有字节因保留预算不足而未被保存。
     * @return 从首个未保留字节起为真。
     */
    public let overflow: Bool
    /**
     * 单列本路读取的终止性 I/O 异常。
     * @return 原始异常，未记录时为 None。
     */
    public let failure: Option<IOException>
    /**
     * 保存本路请求遭拒时的非 I/O 故障。
     * @return 原始拒绝记录，未发生时为 None。
     */
    public let refusal: Option<ProcessLaneRefusal>
    /**
     * 说明排空因何停止。
     * @return 读取的实际终态，只有 Finished 表示已见 EOF。
     */
    public let end: ProcessLaneEnd
    /**
     * 单列释放读端的故障，不替代传输错误。
     * @return 释放故障记录，没有时为 None。
     */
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

/**
 * 三路传输任务退役后的记录。退出观察与回收另行等待，持有继承管道的进程仍可能存活。
 */
public struct ProcessStreamsCapture {
    /**
     * 统计标准输入被接受的前缀，包含失败写入已经接受的部分。
     * @return 累计写入字节数，不代表子进程已读取。
     */
    public let stdinBytes: Int64
    /**
     * 记录终止标准输入写入的 I/O 故障。
     * @return 写入异常，没有时为 None。
     */
    public let stdinFailure: Option<IOException>
    /**
     * 记录标准输入遭拒的非 I/O 故障。
     * @return 原始拒绝记录，没有时为 None。
     */
    public let stdinRefusal: Option<ProcessLaneRefusal>
    /**
     * 区分输入全部被接受、故障与引擎停止。
     * @return 标准输入传输的实际终态。
     */
    public let stdinEnd: ProcessLaneEnd
    /**
     * 单列释放标准输入写端的故障。
     * @return 释放故障记录，没有时为 None。
     */
    public let stdinReleaseFailure: Option<ProcessReleaseFailure>
    /**
     * 保存末级标准输出的排空情况。
     * @return 标准输出的前缀、观察量和终态记录。
     */
    public let stdout: ProcessOutput
    /**
     * 保存管线合并错误流的排空情况。
     * @return 标准错误的前缀、观察量和终态记录。
     */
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

    /**
     * 按端点合并引擎中止时的释放故障。原有故障在前，同一异常对象只记录一次，传输记录不变。
     * @param releases 依次为 stdin、stdout、stderr 的三项释放记录，无故障的位置传 None。
     * @return 更新释放记录后的新值，原结果不变。
     * @throws IllegalArgumentException 数组长度不是三。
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

/**
 * 为一次捕获预先分配输入快照、两路前缀存储和工作块。引擎应事先预留预算；交给捕获任务后即被取空，放弃时调用 clear。
 */
public class ProcessCaptureBuffers {
    private var memory: ?CaptureMemory

    /**
     * 复制标准输入并分配固定容量的普通捕获缓冲区。
     * @param input 要写入的输入视图，允许为空。
     * @param limits 两路前缀各自的保留容量及合计预算。
     * @param chunkBytes 每路排空工作块的字节数，也限制单次输入写入量。
     * @throws IllegalArgumentException 工作块字节数不为正。
     */
    public init(input: ByteView, limits: ProcessCaptureLimits, chunkBytes: Int64) {
        memory = Some(CaptureMemory(input, limits, chunkBytes, None))
    }

    private init(input: ByteView, limits: ToolLimits, chunkBytes: Int64, onLimit: (ToolEnd) -> Unit) {
        memory = Some(CaptureMemory(input, limits.retain, chunkBytes, Some(ToolBudget(limits, onLimit))))
    }

    /**
     * 创建带观察限额的缓冲区，失败请求的有效前缀也计入。两路合计至多通知一次，同时越限取 OutputLimit。
     * @param input 构造时快照的标准输入字节。
     * @param limits 独立保留额度和观察上限。
     * @param chunkBytes 每路工作块的正字节数。
     * @param onLimit 在计数锁外接收 StdoutLimit 或 OutputLimit 的回调，不得阻塞；抛错会触发撤回并由等待者观察。
     * @return 可交给一次受管捕获的缓冲区。
     * @throws IllegalArgumentException 工作块字节数不为正。
     */
    public static func forTool(input: ByteView, limits: ToolLimits, chunkBytes: Int64,
        onLimit: (ToolEnd) -> Unit): ProcessCaptureBuffers {
        ProcessCaptureBuffers(input, limits, chunkBytes, onLimit)
    }

    /**
     * 放弃尚未移交的缓冲区，解除存储引用。可重复调用，清空后不能再用于捕获。
     */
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

/**
 * 为三路标准流建立尚未执行 I/O 的任务。正常路径调用 activate 后调用 awaitStreams，启动前回滚用 discard。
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

    /**
     * 先检查 stdin 可写且两路输出可读，再取走缓冲区。方向不符时保留端点与缓冲区；创建任务失败时已启动任务无 I/O 退役，原错继续抛出。
     * @param stdin 父侧标准输入写端。
     * @param stdout 父侧标准输出读端。
     * @param stderr 父侧标准错误读端。
     * @param buffers 一次性缓冲区，取走后原对象为空。
     * @throws IllegalStateException 缓冲区已消耗或清空。
     */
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

    /**
     * 放行三路任务，允许开始读写。只切换启动状态，不等待传输完成。
     */
    public func activate(): Unit { gate.activate() }

    /**
     * 幂等地通知任务停止发起新请求或自行释放端点，不取消已提交的操作。引擎仍须先中止输入，再中止两路输出。
     */
    public func stop(): Unit { laneStop.stop() }

    /**
     * 启动前回滚，唤醒并等待全部任务退出，不做 I/O 或关闭端点。可重复调用，端点留给调用方清理。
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

    /**
     * 一次性等待三路任务全部退出。传输失败作为结果交付，任务本身抛错则按标准输出、标准错误、标准输入的等待顺序重抛首个原错。
     * @return 三路的进度、保留内容、终态和释放记录，不包含进程回收状态。
     * @throws IllegalStateException 尚未激活、已结算或任务未产生报告。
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
