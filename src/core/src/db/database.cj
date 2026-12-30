package oros.db

import oros.concurrent.CancellationToken
import oros.pool.{PoolLease, ResourcePool}
import oros.time.{Clock, MonotonicInstant, SystemClock}

private enum SessionState { | Ready | Running | Failed | Closed }

/**
 * 仅在数据库回调所属线程且回调有效期内使用的同步会话，行访问器不得重入。语句失败后即使捕获异常也不能继续会话。
 */
public class DbSession {
    private let owner = Thread.currentThread.id
    private let connection: DbConnection
    private var state = SessionState.Ready

    init(connection: DbConnection) { this.connection = connection }

    private func requireReady(): Unit {
        if (Thread.currentThread.id != owner) { throw IllegalStateException("Session belongs to another thread") }
        match (state) {
            case Ready => ()
            case Running => throw IllegalStateException("Cannot reenter an active cursor")
            case Failed => throw DbException(DbFailure.Aborted)
            case Closed => throw IllegalStateException("Session has ended")
        }
    }

    private func statement<R>(body: () -> R): R {
        requireReady()
        state = SessionState.Running
        var success = false
        try {
            let result = body()
            success = true
            result
        } finally {
            state = if (success) { SessionState.Ready } else { SessionState.Failed }
        }
    }

    /**
     * 执行一条不产生结果行的语句，使用位置参数而非拼接文本。
     *
     * @param sql 待执行的单条 SQL，不接管事务控制。
     * @param parameters 位置参数数组，默认空数组，绑定期间不得并发改动。
     * @throws IllegalStateException 跨线程、重入或会话已结束。
     * @throws DbException 会话已中止或驱动执行失败。
     */
    public func execute(sql: String, parameters!: Array<DbValue> = []): Unit {
        statement { => connection.execute(sql, parameters) }
    }

    /**
     * 逐行同步访问结果，访问器抛错时原样传播并中止会话。
     *
     * @param sql 返回结果行的单条 SQL。
     * @param visit 接收可保留的独立行和 BLOB；返回 false 时不再取下一行。
     * @param parameters 位置参数数组，默认空数组，绑定期间不得并发改动。
     * @return 已交给访问器的行数，包括使遍历停止的行。
     * @throws IllegalStateException 跨线程、重入或会话已结束。
     * @throws DbException 会话已中止或驱动查询失败。
     */
    public func query(sql: String, visit: (Array<DbValue>) -> Bool, parameters!: Array<DbValue> = []): Int64 {
        statement { => connection.query(sql, parameters, visit) }
    }

    func run<R>(body: (DbSession) -> R): R {
        try {
            let result = body(this)
            requireReady()
            result
        } finally { state = SessionState.Closed }
    }
}

/**
 * 线程安全的有界数据库连接池，按需打开连接，无后台工作线程。令牌与截止只限制借用，不能中断已接纳的连接工厂、SQL 或回调。不要等待依赖当前租约的其他任务。
 */
public class Database <: Resource {
    private let connections: ResourcePool<DbConnection>
    private let active = ThreadLocal<Bool>()

    /**
     * 用显式驱动建立连接池，不预先打开连接。
     *
     * @param driver 可并发调用的连接工厂。
     * @param capacity 可同时拥有的最大连接数。
     * @param maxWaiters 借用队列和排空观察者各自的上限，默认 64。
     * @param clock 判定绝对截止的时钟，默认为 SystemClock()。
     * @throws IllegalArgumentException 容量或等待者上限不为正数。
     */
    public init(driver: DbDriver, capacity: Int64, maxWaiters!: Int64 = 64, clock!: Clock = SystemClock()) {
        connections = ResourcePool<DbConnection>(capacity, { => driver.open() }, { connection => connection.close() },
            maxWaiters: maxWaiters, clock: clock)
    }

    /**
     * 借用独占连接，在自动提交模式同步执行；失败时丢弃连接，不回滚已成功的语句。
     *
     * @param body 在当前线程使用临时会话的函数，失败原样传播。
     * @param token 仅控制借用的取消令牌，默认 CancellationToken.none。
     * @param deadline 同一时钟域的绝对截止，默认 None。
     * @return 会话正常结束时的回调结果。
     * @throws IllegalStateException 在同一数据库的回调内嵌套借用。
     * @throws IllegalArgumentException 截止与时钟不同域。
     * @throws PoolException 借用被取消、超时、池已关闭或队列已满。
     * @throws DbException 驱动失败或会话因语句失败而中止。
     */
    public func withSession<R>(body: (DbSession) -> R, token!: CancellationToken = CancellationToken.none,
        deadline!: ?MonotonicInstant = None): R {
        useConnection(body, false, token, deadline)
    }

    /**
     * 在单个事务内同步执行，回调和所有语句成功才提交；开始事务后失败会尝试回滚并丢弃连接。
     *
     * @param body 在当前线程使用临时会话的函数，失败原样传播。
     * @param token 仅控制借用的取消令牌，默认 CancellationToken.none。
     * @param deadline 同一时钟域的绝对截止，默认 None。
     * @return 成功提交后的回调结果。
     * @throws IllegalStateException 在同一数据库的回调内嵌套借用。
     * @throws IllegalArgumentException 截止与时钟不同域。
     * @throws PoolException 借用被取消、超时、池已关闭或队列已满。
     * @throws DbException 驱动或事务操作失败，或会话已中止。
     */
    public func transaction<R>(body: (DbSession) -> R, token!: CancellationToken = CancellationToken.none,
        deadline!: ?MonotonicInstant = None): R {
        useConnection(body, true, token, deadline)
    }

    private func useConnection<R>(body: (DbSession) -> R, transactional: Bool, token: CancellationToken,
        deadline: ?MonotonicInstant): R {
        rejectSelfWait()
        active.set(Some(true))
        try {
            let lease = connections.borrow(token: token, deadline: deadline)
            executeLease(lease, body, transactional)
        } finally { active.set(None<Bool>) }
    }

    private func executeLease<R>(lease: PoolLease<DbConnection>, body: (DbSession) -> R, transactional: Bool): R {
        var began = false
        var success = false
        var primary: ?Exception = None
        try {
            let connection = lease.value
            let session = DbSession(connection)
            if (transactional) {
                connection.begin()
                began = true
            }
            let result = session.run(body)
            if (began) { connection.commit() }
            success = true
            result
        } catch (failure: Exception) {
            primary = Some(failure)
            throw failure
        } finally {
            if (success) {
                lease.close()
            } else {
                try {
                    if (began) { cleanup(primary, { => lease.value.rollback() }) }
                } finally { cleanup(primary, { => lease.discard() }) }
            }
        }
    }

    private func rejectSelfWait(): Unit {
        if (active.get().isSome()) { throw IllegalStateException("Database callback cannot wait on itself") }
    }

    /**
     * 关闭借用入口并同步释放空闲连接，不撤销活动会话；可用 awaitDrained 等待全部退役。
     *
     * @throws Exception 驱动释放空闲连接失败。
     * @throws Error 驱动释放空闲连接时抛出错误。
     */
    public func close(): Unit { connections.close() }
    /**
     * 检查是否停止接纳新的借用。
     *
     * @return 入口已关闭时为 true，不代表连接已全部退役。
     */
    public func isClosed(): Bool { connections.isClosed() }

    /**
     * 关闭后等待所有连接和借用者退役；停止等待不影响排空，释放失败会重抛首个失败。
     *
     * @param token 仅控制本次等待，默认 CancellationToken.none。
     * @param deadline 同一时钟域的绝对截止，默认 None。
     * @throws IllegalStateException 尚未关闭或在同一数据库回调中等待自身。
     * @throws IllegalArgumentException 截止与时钟不同域。
     * @throws PoolException 观察者已满、请求取消或等待超时。
     * @throws Exception 连接释放失败。
     * @throws Error 连接释放时抛出错误。
     */
    public func awaitDrained(token!: CancellationToken = CancellationToken.none,
        deadline!: ?MonotonicInstant = None): Unit {
        rejectSelfWait()
        connections.awaitDrained(token: token, deadline: deadline)
    }
}

// Never replace the primary Exception or Error with a secondary Exception. Keep
// the caller's old cause chain and the secondary's own causes intact on Linux.
private func cleanup(primary: ?Exception, operation: () -> Unit): Unit {
    try { operation() } catch (secondary: Exception) {
        if (let Some(original) <- primary && !refEq(original, secondary)) {
            let detail = DbCleanupException(secondary)
            detail.causedBy = original.causedBy
            original.causedBy = Some(detail)
        }
    }
}

/**
 * 通过原异常的 causedBy 链记录回滚或丢弃连接时发生的次要异常。
 */
public class DbCleanupException <: Exception {
    /**
     * 保留清理操作抛出的原始异常。
     *
     * @return 回滚或丢弃连接时捕获的异常对象。
     */
    public let failure: Exception
    init(failure: Exception) {
        super("Database cleanup failed")
        this.failure = failure
    }
}
