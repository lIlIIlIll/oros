/* Adapted from Wirestack src/internal/transport/{scripted_transport,memory_transport}.cj
 * at d496a242 (Apache-2.0). Two Oros pipes provide the only data path. */
package oros.testing

import oros.bytes.ByteView
import oros.concurrent.TaskScope
import oros.io.{DirectPipeReader, DirectPipeWriter, DirectReader, DirectResource, DirectStreamWriter,
    IOErrorKind, IOException, IOOptions, pipeDirectOnClock}
import oros.time.{Clock, ClockDomain, SystemClock}
import std.sync.Monitor

/**
 * 为一次接纳的非空传输指定测试行为。读写各自按顺序消耗步骤，脚本用尽后正常传输；仅用于测试，不在 combined 生产包中。
 */
public enum TransferStep {
    /**
     * 将本次传输限制在指定的正字节数内，仍受端点单次上限约束。
     */
    | Short(Int64)
    /**
     * 原样抛出提供的零进度 IOException，不中止连接。
     */
    | Failure(IOException)
    /**
     * 中止双向管道并抛出指定的零进度 IOException，对端按管道规则观察 BrokenPipe。
     */
    | Reset(IOException)
    /**
     * 在给定 TransferGate 上排队等待手动放行，停止时移除等待项。
     */
    | Delay(TransferGate)
    /**
     * 结束读方向并报告 EOF，只允许作为读脚本最后一步。
     */
    | Eof
}

private class TransferScript {
    private let steps: Array<TransferStep>
    private var index = 0
    var owner: ?Thread = None
    let hasDelay: Bool
    var ended = false

    let maxChunk: Int64

    init(source: Array<TransferStep>, reading: Bool, maxChunk: Int64) {
        this.maxChunk = maxChunk
        if (source.size > 1024) { throw IllegalArgumentException("Transfer script exceeds 1024 steps") }
        steps = if (source.isEmpty()) { source } else { source.clone() }
        var delayed = false
        for (offset in 0..steps.size) {
            match (steps[offset]) {
                case Short(n) => if (n <= 0) { throw IllegalArgumentException("Short count must be positive") }
                case Failure(error) => checkInjection(error)
                case Reset(error) => checkInjection(error)
                case Eof =>
                    if (!reading || offset + 1 != steps.size) { throw IllegalArgumentException("Invalid scripted EOF") }
                case Delay(_) => delayed = true
            }
        }
        hasDelay = delayed
    }

    private static func checkInjection(error: IOException): Unit {
        if (error.transferred != 0) { throw IllegalArgumentException("Injected progress must be zero") }
    }

    func take(): ?TransferStep {
        if (index == steps.size) { return None }
        let step = steps[index]
        index++
        if (let TransferStep.Eof <- step) { ended = true }
        Some(step)
    }
}

func requireFixtureScope(): Unit {
    if (TaskScope.current().isNone()) { throw IllegalStateException("Memory transport requires spawnScoped") }
}

/**
 * 仅供测试的有界内存双工端点，在 spawnScoped 内使用。允许一读一写并行，同方向重叠的非空传输报告 Busy(0)；仅用于测试，不在 combined 生产包中。
 */
public class MemoryDuplex <: DirectReader & DirectStreamWriter & DirectResource {
    private let input: DirectPipeReader
    private let output: DirectPipeWriter
    private let reads: TransferScript
    private let writes: TransferScript
    private let gate = Monitor()
    private let domain: ClockDomain
    private var terminal: ?DuplexEnd = None
    private let delays: ?OperationCompletion
    @When[test]
    var beforeDelayRegistration: ?(OperationCompletion) -> Unit = None

    private init(input: DirectPipeReader, output: DirectPipeWriter, reads: TransferScript, writes: TransferScript) {
        this.input = input
        this.output = output
        this.reads = reads
        this.writes = writes
        // One active transfer per direction. Ordinary pairs need no registry.
        delays = if (reads.hasDelay || writes.hasDelay) { Some(OperationCompletion(maxCleanups: 2u32)) } else { None }
        domain = input.clock.now().domain
    }

    /**
     * 创建通过两条独立管道互联的端点。只给第一端复制脚本，第二端不注入步骤，双方共享时钟和传输上限。
     * @param capacity 每个方向的缓冲容量，默认 4096 字节。
     * @param clock 端点共同使用的时钟，默认 SystemClock()。
     * @param maxChunk 单次传输的字节上限，默认 Int64.Max。
     * @param readSteps 第一端读脚本，默认空，最多 1024 步。
     * @param writeSteps 第一端写脚本，默认空，最多 1024 步，不能包含 Eof。
     * @return 依次为可编排的第一端和无脚本的对端。
     * @throws IllegalArgumentException 容量或上限非正、脚本过长、Short 数量非正、注入错误进度非零或 Eof 位置非法。
     */
    public static func pair(capacity!: Int64 = 4096, clock!: Clock = SystemClock(),
        maxChunk!: Int64 = Int64.Max, readSteps!: Array<TransferStep> = [],
        writeSteps!: Array<TransferStep> = []): (MemoryDuplex, MemoryDuplex) {
        if (capacity <= 0 || maxChunk <= 0) { throw IllegalArgumentException("Invalid memory transport bounds") }
        let reads = TransferScript(readSteps, true, maxChunk)
        let writes = TransferScript(writeSteps, false, maxChunk)
        let (atPeer, outgoing) = pipeDirectOnClock(capacity, clock)
        let (incoming, fromPeer) = pipeDirectOnClock(capacity, clock)
        (MemoryDuplex(incoming, outgoing, reads, writes),
            MemoryDuplex(atPeer, fromPeer, TransferScript([], true, maxChunk), TransferScript([], false, maxChunk)))
    }

    /**
     * 指定本端所有传输的时间基准。
     * @return 端点对共享的时钟。
     */
    public prop clock: Clock { get() { input.clock } }

    /**
     * 按读脚本和单次上限读取。空请求不消费步骤，写端正常结束后排空剩余数据再报告 EOF。
     * @param destination 用于接收字节的目标数组。
     * @param options 取消信号和同域期限，默认 IOOptions()。
     * @return 写入数组前部的字节数；空请求或 EOF 返回零。
     * @throws IllegalStateException 不在受管任务作用域内。
     * @throws IllegalArgumentException 截止时间来自其他时钟域。
     * @throws IOException 同向忙、延迟队满、关闭、中止、取消、超时或脚本注入故障。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        transfer(reads, destination.size, options, { count =>
            input.read(destination.slice(0, count), options: options)
        })
    }

    /**
     * 按写脚本和单次上限写入前缀，管道已满时等待空间。空请求不消费步骤。
     * @param source 调用期间借用的输入字节视图。
     * @param options 取消信号和同域期限，默认 IOOptions()。
     * @return 对端管道实际接受的字节数，允许短写，空请求为零。
     * @throws IllegalStateException 不在受管任务作用域内。
     * @throws IllegalArgumentException 截止时间来自其他时钟域。
     * @throws IOException 同向忙、延迟队满、写端已结束、管道断开、取消、超时或脚本注入故障。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        transfer(writes, source.size, options, { count => output.write(source.slice(0, count), options: options) })
    }

    private func transfer(lane: TransferScript, count: Int64, options: IOOptions, perform: (Int64) -> Int64): Int64 {
        requireFixtureScope()
        options.checkClock(clock)
        synchronized(gate) {
            if (terminal.isSome() || (writes.ended && refEq(lane, writes))) { throw IOException(IOErrorKind.Closed, 0) }
            if (count == 0) { return 0 }
            if (lane.owner.isSome()) { throw IOException(IOErrorKind.Busy, 0) }
            lane.owner = Some(Thread.currentThread)
        }
        try {
            options.checkActive(clock)
            let step = synchronized(gate) {
                if (terminal.isSome()) { throw IOException(IOErrorKind.Closed, 0) }
                if (lane.ended) { return 0 }
                lane.take()
            }
            let size = match (step) {
                case None => count
                case Some(Short(n)) => min(n, count)
                case Some(Delay(barrier)) =>
                    awaitDelay(barrier, options)
                    count
                case Some(Failure(error)) => throw error
                case Some(Reset(error)) => reset(lane, error)
                case Some(Eof) => input.close(); return 0
            }
            perform(min(size, lane.maxChunk))
        } finally { leave(lane) }
    }

    @When[test]
    private func registerDelay(registry: OperationCompletion, barrier: TransferGate): OperationCleanupRegistration {
        if (let Some(pause) <- beforeDelayRegistration) { pause(registry) }
        registry.registerCleanup(barrier.wake)
    }

    @When[!test]
    private func registerDelay(registry: OperationCompletion, barrier: TransferGate): OperationCleanupRegistration {
        registry.registerCleanup(barrier.wake)
    }

    private func awaitDelay(barrier: TransferGate, options: IOOptions): Unit {
        if (let Some(registry) <- delays) {
            let ticket = registerDelay(registry, barrier)
            // Unregister before handing this direction to another transfer.
            try { barrier.park(clock, options, stopping) } finally { ticket.unregister() }
        } else {
            throw IllegalStateException("Missing delay registry")
        }
    }

    private func leave(lane: TransferScript): Unit {
        synchronized(gate) {
            lane.owner = None
            gate.notifyAll()
        }
    }

    private func reset(lane: TransferScript, error: IOException): Nothing {
        // No pipe work is outstanding for the injected transfer. Release
        // this claim under the terminal fence before joining the other lane.
        try { finish(IOOptions(), true, resetLane: Some(lane)) } catch (_: IOException) { throw error }
        throw error
    }

    /**
     * 结束写方向，保留读方向。对端排空此前写入的字节后得到 EOF，已完成的半关闭可重复调用。
     * @param options 取消信号和同域期限，默认 IOOptions()。
     * @throws IllegalStateException 不在受管任务作用域内。
     * @throws IllegalArgumentException 截止时间来自其他时钟域。
     * @throws IOException 正在写入、端点已关闭、操作被停止或底层管道关闭失败。
     */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        requireFixtureScope()
        options.checkClock(clock)
        synchronized(gate) {
            if (terminal.isSome()) { throw IOException(IOErrorKind.Closed, 0) }
            if (writes.owner.isSome()) { throw IOException(IOErrorKind.Busy, 0) }
            if (writes.ended) { return }
            writes.owner = Some(Thread.currentThread)
        }
        var finishing = false
        try {
            options.checkActive(clock)
            synchronized(gate) {
                if (terminal.isSome()) { throw IOException(IOErrorKind.Closed, 0) }
                finishing = true
            }
            output.shutdownWrite(options: options)
        } finally {
            synchronized(gate) {
                writes.ended = finishing
                writes.owner = None
                gate.notifyAll()
            }
        }
    }

    private func stopping(): Bool { synchronized(gate) { terminal.isSome() } }
    /**
     * 检查本端双向终结是否已完成。
     * @return 关闭或中止已完成时为真，仅半关闭时为假。
     */
    public func isClosed(): Bool { synchronized(gate) { terminal.map { end => end.done } ?? false } }
    /**
     * 关闭两向，唤醒本端延迟步骤并等待在途传输退役。并发中止可以升级本次关闭。
     * @param options 传给管道关闭的取消信号和同域期限，默认 IOOptions()。
     * @throws IllegalStateException 缺少受管作用域、递归关闭或传输等待自身退役。
     * @throws IllegalArgumentException 截止时间来自其他时钟域。
     * @throws IOException 管道关闭失败或关闭被中止升级而取消。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { finish(options, false) }
    /**
     * 中止两向管道并等到在途操作退出。唤醒本端延迟调用，不会放行同队列中的其他端点。已提交的 EOF 不被改写。
     * @throws IllegalStateException 缺少受管作用域、递归关闭或传输等待自身退役。
     * @throws IOException 底层管道中止失败。
     */
    public func abort(): Unit { finish(IOOptions(), true) }

    @When[test]
    private var joinedClose = false

    @When[test]
    func awaitCloseJoinForTest(): Unit {
        synchronized(gate) { while (!joinedClose) { gate.wait() } }
    }

    @When[test]
    private func joinLocked(current: DuplexEnd, abortive: Bool): Bool {
        if (!abortive) { joinedClose = true; gate.notifyAll() }
        abortive && current.upgrade()
    }

    @When[!test]
    private func joinLocked(current: DuplexEnd, abortive: Bool): Bool { abortive && current.upgrade() }

    private func finish(options: IOOptions, abortive: Bool, resetLane!: ?TransferScript = None): Unit {
        if (let Some(due) <- options.deadline && !refEq(due.domain, domain)) {
            throw IllegalArgumentException("Deadline belongs to another clock domain")
        }
        requireFixtureScope()
        let thread = Thread.currentThread
        let (attempt, first, upgrade, observeAbort) = synchronized(gate) {
            if (let Some(lane) <- resetLane) { lane.owner = None; gate.notifyAll() }
            if (reads.owner.map { reader => reader.id } == Some(thread.id) ||
                writes.owner.map { writer => writer.id } == Some(thread.id)) {
                throw IllegalStateException("A transfer cannot wait for its own retirement")
            }
            if (let Some(current) <- terminal) {
                if (current.done) { return }
                if (current.owner.id == thread.id) { throw IllegalStateException("Recursive memory transport close") }
                // A close that joined before escalation keeps the original
                // result. A later close joins the abort already in progress.
                let escalate = joinLocked(current, abortive)
                (current, false, escalate, current.aborting)
            } else {
                let created = DuplexEnd(thread, abortive)
                terminal = Some(created)
                (created, true, false, abortive)
            }
        }
        if (first || upgrade) { retire(attempt, options, upgrade) }
        synchronized(gate) {
            while (!attempt.done) { gate.wait() }
        }
        attempt.result(observeAbort)
    }

    private func retire(attempt: DuplexEnd, options: IOOptions, upgrade: Bool): Unit {
        let outcome = if (upgrade) { attempt.abortResult } else { attempt.initialResult }
        try {
            // Only the wakeups are claimed once. A concurrent abort must
            // still reach both pipe terminals even if close claimed the list.
            if (let Some(registry) <- delays) { outcome.wake(registry) }
            outcome.release(output, options, synchronized(gate) { attempt.aborting })
            outcome.release(input, options, synchronized(gate) { attempt.aborting })
        } finally {
            synchronized(gate) {
                if (upgrade) { attempt.upgrading = false }
                else {
                    while (attempt.upgrading || reads.owner.isSome() || writes.owner.isSome()) { gate.wait() }
                    attempt.done = true
                }
                gate.notifyAll()
            }
        }
    }
}

// Only the leader and the first upgrading abort enter the owned pipe terminals.
// The pipe itself arbitrates an upgrade against an already committed EOF.
private class DuplexEnd {
    let owner: Thread
    let initialResult = PipeRelease()
    let abortResult = PipeRelease()
    private let initialAbort: Bool
    var aborting: Bool
    var upgrading = false
    var done = false

    init(owner: Thread, abortive: Bool) {
        this.owner = owner
        initialAbort = abortive
        aborting = abortive
    }

    func upgrade(): Bool {
        if (aborting) { return false }
        aborting = true
        upgrading = true
        true
    }

    func result(abortive: Bool): Unit {
        if (!initialAbort && aborting && abortive) { return abortResult.check() }
        initialResult.check()
        if (!initialAbort && aborting) { throw IOException(IOErrorKind.Cancelled, 0) }
    }
}

private class PipeRelease {
    private var program: ?() -> Nothing = None
    private var first: ?IOException = None
    private var second: ?IOException = None

    func wake(registry: OperationCompletion): Unit {
        try { let _ = registry.tryComplete() }
        catch (error: Exception) { program = Some({ => throw error }) }
        catch (error: Error) { program = Some({ => throw error }) }
    }

    func release(endpoint: DirectResource, options: IOOptions, abortive: Bool): Unit {
        try {
            if (abortive) { endpoint.abort() } else { endpoint.close(options: options) }
        } catch (error: IOException) {
            if (first.isNone()) { first = Some(error) } else { second = Some(error) }
        } catch (error: Exception) {
            if (program.isNone()) { program = Some({ => throw error }) }
        } catch (error: Error) {
            if (program.isNone()) { program = Some({ => throw error }) }
        }
    }

    func check(): Unit {
        if (let Some(raise) <- program) { raise() }
        if (let Some(primary) <- first) {
            if (let Some(later) <- second) {
                throw IOException(primary.kind, 0, nativeStatus: primary.nativeStatus, causes: [primary, later])
            }
            throw primary
        }
    }
}
