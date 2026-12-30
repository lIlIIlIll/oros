/* Adapted from Wirestack src/internal/transport/memory_transport_listener.cj
 * at d496a242 (Apache-2.0). Publication is manual, not a second scheduler. */
package oros.testing

import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, SystemClock}
import std.collection.ArrayList

private class PendingDuplex {
    let server: MemoryDuplex
    var ready: Bool
    init(server: MemoryDuplex, ready: Bool) { this.server = server; this.ready = ready }
}

/**
 * 仅供测试的先进先出连接队列。在 spawnScoped 内连接、接受和关闭。一次只允许一个接受者，未发布的队首不能被后续连接越过；仅用于测试，不在 combined 生产包中。
 */
public class MemoryListener {
    /**
     * 为接受等待和每对连接提供统一时间源。
     * @return 构造时指定的共享时钟。
     */
    public let clock: Clock
    private let backlog: Int64
    private let capacity: Int64
    private let maxChunk: Int64
    private let maxDeferred: Int64
    private let changes = FixtureWait()
    private let queue = ArrayList<PendingDuplex>()
    private var deferredCount = 0
    private var opening = 0
    private var openingDeferred = 0
    private var accepting = false
    private var closed = false

    /**
     * 创建空的内存监听器，延迟发布的连接同时占用普通队列和延迟名额。
     * @param backlog 未领取连接数上限，默认 16。
     * @param capacity 每个方向的管道容量，默认 4096 字节。
     * @param maxChunk 每次传输的字节上限，默认 Int64.Max。
     * @param maxDeferred 未发布连接数上限，默认 16。
     * @param clock 所有端点和等待共享的时钟，默认 SystemClock()。
     * @throws IllegalArgumentException 任一容量或单次传输上限不为正。
     */
    public init(backlog!: Int64 = 16, capacity!: Int64 = 4096, maxChunk!: Int64 = Int64.Max,
        maxDeferred!: Int64 = 16, clock!: Clock = SystemClock()) {
        if (backlog <= 0 || capacity <= 0 || maxChunk <= 0 || maxDeferred <= 0) {
            throw IllegalArgumentException("Invalid memory listener bounds")
        }
        this.backlog = backlog
        this.capacity = capacity
        this.maxChunk = maxChunk
        this.maxDeferred = maxDeferred
        this.clock = clock
    }

    /**
     * 统计已经入队、尚未交接的服务端。
     * @return 含未发布连接在内的队列长度，不含仍在创建的连接。
     */
    public prop queuedCount: Int64 { get() { synchronized(changes.gate) { queue.size } } }
    /**
     * 统计仍需手动发布的服务端。
     * @return 队列内未发布的连接数。
     */
    public prop pendingCount: Int64 { get() { synchronized(changes.gate) { deferredCount } } }
    /**
     * 检查是否已停止接纳连接。
     * @return 关闭开始后为真，不表示所有未领取端点均已退役。
     */
    public func isClosed(): Bool { synchronized(changes.gate) { closed } }

    /**
     * 先预留名额再建立一对端点。成功入队后服务端由监听器持有，直到接受者领取。
     * @param deferred 默认 false，设为 true 时需显式调用 publishNext 才可领取。
     * @return 调用方负责关闭的客户端端点。
     * @throws IllegalStateException 不在受管任务作用域内。
     * @throws IOException 队列或所需延迟名额已满时报 Busy(0)，监听器已关闭时报 Closed(0)。
     */
    public func connect(deferred!: Bool = false): MemoryDuplex {
        requireFixtureScope()
        synchronized(changes.gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
            if (opening >= backlog - queue.size || (deferred && openingDeferred >= maxDeferred - deferredCount)) {
                throw IOException(IOErrorKind.Busy, 0)
            }
            opening++
            if (deferred) { openingDeferred++ }
        }
        var committed = false
        try {
            // Construction samples the selected clock outside the queue lock.
            let (client, server) = MemoryDuplex.pair(capacity: capacity, maxChunk: maxChunk, clock: clock)
            try {
                let entry = PendingDuplex(server, !deferred)
                synchronized(changes.gate) {
                    if (closed) { throw IOException(IOErrorKind.Closed, 0) }
                    queue.add(entry)
                    opening--
                    if (deferred) { openingDeferred--; deferredCount++ }
                    committed = true
                    changes.signalLocked()
                }
                client
            } finally {
                if (!committed) { try { server.abort() } finally { client.abort() } }
            }
        } finally {
            if (!committed) {
                synchronized(changes.gate) {
                    opening--
                    if (deferred) { openingDeferred-- }
                }
            }
        }
    }

    /**
     * 按入队顺序发布最早的未发布连接，唤醒等待者但不移交端点。
     * @return 实际发布时为真；监听器已关闭或没有待发布连接时为假。
     */
    public func publishNext(): Bool {
        synchronized(changes.gate) {
            if (closed) { return false }
            for (entry in queue) {
                if (!entry.ready) {
                    entry.ready = true
                    deferredCount--
                    changes.signalLocked()
                    return true
                }
            }
            false
        }
    }

    /**
     * 等到队首已发布并完成停止通知清理后领取服务端，取消或超时不取走连接。
     * @param options 取消信号和同域截止时间，默认 IOOptions()。
     * @return 转交给调用方管理的服务端端点。
     * @throws IllegalStateException 不在受管任务作用域内。
     * @throws IllegalArgumentException 截止时间来自其他时钟域。
     * @throws IOException 并发接受报 Busy(0)，关闭报 Closed(0)，取消或超时则报告相应停止原因。
     */
    public func accept(options!: IOOptions = IOOptions()): MemoryDuplex {
        requireFixtureScope()
        options.checkClock(clock)
        synchronized(changes.gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
            if (accepting) { throw IOException(IOErrorKind.Busy, 0) }
            accepting = true
        }
        try {
            changes.until(clock, options, { => closed || (!queue.isEmpty() && queue[0].ready) })
            options.checkActive(clock)
            synchronized(changes.gate) {
                if (closed) { throw IOException(IOErrorKind.Closed, 0) }
                queue.remove(at: 0).server
            }
        } finally { synchronized(changes.gate) { accepting = false } }
    }

    /**
     * 停止接纳并唤醒接受者，中止所有尚未领取的服务端，不影响已交接端点。尝试清理全部排队端点后重抛首个故障。
     * @throws IllegalStateException 不在受管任务作用域内。
     */
    public func close(): Unit {
        requireFixtureScope()
        synchronized(changes.gate) {
            closed = true
            changes.signalLocked()
        }
        var failure: ?() -> Nothing = None
        while (true) {
            let entry = synchronized(changes.gate) {
                if (queue.isEmpty()) { break }
                let last = queue.remove(at: queue.size - 1)
                if (!last.ready) { deferredCount-- }
                last
            }
            try { entry.server.abort() }
            catch (error: Exception) { if (failure.isNone()) { failure = Some({ => throw error }) } }
            catch (error: Error) { if (failure.isNone()) { failure = Some({ => throw error }) } }
        }
        if (let Some(raise) <- failure) { raise() }
    }
}
