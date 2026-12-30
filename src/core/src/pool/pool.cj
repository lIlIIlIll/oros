package oros.pool

import oros.concurrent.CancellationToken
import oros.time.{Clock, MonotonicInstant, SystemClock}
import std.sync.Mutex

/**
 * 一份独占借用。开始归还或丢弃时须停止使用资源及其别名。并发结束操作中只有一个接管资源，其余调用不等待它完成。
 */
public class PoolLease<T> <: Resource {
    private let gate = Mutex()
    private let pool: ResourcePool<T>
    private var item: ?T = None

    init(pool: ResourcePool<T>) { this.pool = pool }

    // Before the lease is published to the borrower.
    func accept(value: T): Unit { item = Some(value) }

    /**
     * 访问仍在借用的资源。
     *
     * @return 当前独占的资源，不能在归还或丢弃后保留别名。
     * @throws IllegalStateException 资源已被归还或丢弃操作接管。
     */
    public prop value: T {
        get() {
            synchronized(gate) {
                if (let Some(resource) <- item) { return resource }
                throw IllegalStateException("Lease has been returned")
            }
        }
    }

    /**
     * 检查租约是否已交出资源。
     *
     * @return 结束操作已接管时为 true，即使回收尚未结束。
     */
    public func isClosed(): Bool { synchronized(gate) { item.isNone() } }

    private func take(): ?T {
        synchronized(gate) {
            let saved = item
            item = None
            saved
        }
    }

    /**
     * 归还资源供复用；若池已关闭则同步销毁。重复结束无效，回收失败也不会恢复租约。
     *
     * @throws Exception 计时或销毁回调失败，异常向调用方传播。
     */
    public func close(): Unit {
        if (let Some(resource) <- take()) { pool.recycle(resource) }
    }

    /**
     * 同步销毁不可复用的资源并释放槽位。重复结束无效，失败时租约仍已终止。
     *
     * @throws Exception 销毁回调抛出异常时原样传播。
     */
    public func discard(): Unit {
        if (let Some(resource) <- take()) { pool.retire(resource) }
    }
}

/**
 * 线程安全的同步资源池，不启动后台任务。创建与销毁回调在锁外执行，可能并发，不得等待依赖当前槽位的操作。优先取用最早归还的空闲资源。
 */
public class ResourcePool<T> <: Resource {
    private let state: Admission<T>
    private let create: () -> T
    private let destroy: (T) -> Unit
    private let entering = ThreadLocal<Bool>()

    /**
     * 创建按需分配资源的空池。
     *
     * @param capacity 同时占用的最大槽位数，包括创建中和销毁中的槽位。
     * @param create 成功时移交一份独占资源的工厂。
     * @param destroy 消费资源的回调，失败时也视为已消费。
     * @param maxWaiters 借用队列和排空观察者各自的上限，默认 64。
     * @param idleTimeout 空闲时长达到此值的资源在下次取用时先销毁再创建，默认 None 表示不过期。
     * @param clock 计量空闲时长和截止时间的单调时钟，默认 SystemClock。
     * @throws IllegalArgumentException 容量、等待上限或指定的空闲时限不为正。
     */
    public init(capacity: Int64, create: () -> T, destroy: (T) -> Unit, maxWaiters!: Int64 = 64,
        idleTimeout!: ?Duration = None, clock!: Clock = SystemClock()) {
        state = Admission<T>(capacity, maxWaiters, idleTimeout, clock)
        this.create = create
        this.destroy = destroy
    }

    /**
     * 原子读取池状态，不触发过期清理。
     *
     * @return 包含未检查过期的空闲资源在内的计数和关闭标志。
     */
    public func snapshot(): PoolSnapshot { state.snapshot() }

    /**
     * 尝试立即预留槽位，不排队也不插队；仍可能同步创建或销毁过期资源。
     *
     * @return 调用方负责归还或丢弃的租约；无可用槽位或已有排队者时为 None。
     * @throws PoolException 池已关闭。
     * @throws IllegalStateException 同线程在当前池回调中重入借用。
     * @throws Exception 创建或销毁失败时释放预留槽位并传播异常。
     */
    public func tryBorrow(): ?PoolLease<T> {
        acquire(WaitLimit(CancellationToken.none, None), false)
    }

    /**
     * 按先进先出顺序等待槽位。取消和截止时间仅约束预留阶段，不中断已获准的创建操作。
     *
     * @param token 停止本次等待的令牌，默认不可取消。
     * @param deadline 与池时钟同域的绝对截止时刻，默认 None 表示不限时。
     * @return 调用方独占并负责归还或丢弃的租约。
     * @throws PoolException 池关闭、借用队列已满、取消或到期。
     * @throws IllegalArgumentException 截止时刻与池时钟不同域。
     * @throws IllegalStateException 同线程在当前池回调中重入借用。
     * @throws Exception 创建或销毁失败时释放预留槽位并传播异常。
     */
    public func borrow(token!: CancellationToken = CancellationToken.none,
        deadline!: ?MonotonicInstant = None): PoolLease<T> {
        if (let Some(lease) <- acquire(WaitLimit(token, deadline), true)) { return lease }
        throw IllegalStateException("Blocking pool admission returned without a reservation")
    }

    private func enter(): Unit {
        if (entering.get().isSome()) { throw IllegalStateException("Pool callback cannot wait on its own pool") }
        entering.set(Some(true))
    }

    private func acquire(limit: WaitLimit, canWait: Bool): ?PoolLease<T> {
        enter()
        try {
            let lease = PoolLease<T>(this)
            if (let Some(reservation) <- state.reserve(limit, canWait)) {
                var handedOff = false
                try {
                    lease.accept(materialize(reservation))
                    handedOff = true
                    return Some(lease)
                } finally {
                    if (!handedOff) { state.retire() }
                }
            }
            None
        } finally { entering.set(None<Bool>) }
    }

    private func materialize(reservation: Reservation<T>): T {
        match (reservation) {
            case Create => create()
            case Reuse(item) => item
            case Replace(item) =>
                dispose(item)
                create()
        }
    }

    // Returning from another callback is allowed; preserve the outer self-wait guard.
    func recycle(resource: T): Unit {
        let outer = entering.get()
        var parked = false
        try {
            entering.set(Some(true))
            parked = state.park(resource)
        } finally {
            entering.set(outer)
            if (!parked) { retire(resource) }
        }
    }

    private func dispose(resource: T): Unit {
        let outer = entering.get()
        entering.set(Some(true))
        try {
            destroy(resource)
        } catch (failure: Exception) {
            state.record(failure)
            throw failure
        } catch (failure: Error) {
            state.record(failure)
            throw failure
        } finally { entering.set(outer) }
    }

    func retire(resource: T): Unit {
        try { dispose(resource) } finally { state.retire() }
    }

    /**
     * 检查是否已停止接受新的借用。
     *
     * @return 关闭开始后为 true，即使仍有在用资源。
     */
    public func isClosed(): Bool { state.snapshot().isClosed }

    /**
     * 停止接受借用、唤醒等待者并同步尝试销毁所有空闲资源。重复关闭无效，不撤销已获准的借用，也不等待它们归还。
     *
     * @throws Error 销毁出现错误时在尝试完全部空闲资源后重抛首个错误。
     * @throws Exception 没有错误但销毁出现异常时重抛首个异常。
     */
    public func close(): Unit {
        let failures = DisposalFailures()
        if (!state.seal()) { return }
        while (let Some(resource) <- state.popIdle()) {
            try { retire(resource) }
            catch (failure: Exception) { failures.record(failure) }
            catch (failure: Error) { failures.record(failure) }
        }
        failures.check()
    }

    /**
     * 关闭后等待全部槽位释放且借用队列清空。取消或超时只停止本次观察，池仍关闭；排空后重报池记录的销毁失败。请勿持有需要本人归还的租约等待排空。
     *
     * @param token 停止本次观察的令牌，默认不可取消。
     * @param deadline 同一时钟域的绝对截止时刻，默认 None 表示不限时。
     * @throws IllegalStateException 池尚未关闭或同线程在当前池回调中重入等待。
     * @throws IllegalArgumentException 截止时刻与池时钟不同域。
     * @throws PoolException 排空观察者已满、取消或到期。
     * @throws Error 排空后重抛首个销毁错误。
     * @throws Exception 无销毁错误时重抛首个销毁异常。
     */
    public func awaitDrained(token!: CancellationToken = CancellationToken.none,
        deadline!: ?MonotonicInstant = None): Unit {
        enter()
        try { state.awaitDrained(WaitLimit(token, deadline)) } finally { entering.set(None<Bool>) }
    }
}
