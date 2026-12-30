package oros.db

import std.deriving.Derive

/**
 * 表示可绑定或读取的 SQL 值，区分 NULL、空文本和空二进制值。
 */
public enum DbValue {
    /**
     * 表示 SQL NULL，不包含载荷。
     */
    | Null
    /**
     * 表示有符号 64 位整数列值或参数。
     */
    | Integer(Int64)
    /**
     * 表示双精度浮点列值或参数。
     */
    | Real(Float64)
    /**
     * 表示字符串列值或参数，允许空串。
     */
    | Text(String)
    /**
     * 表示字节数组；绑定期间借用，查询返回时由各行独立持有。
     */
    | Blob(Array<Byte>)
}

/**
 * 用于跨驱动区分数据库失败原因。
 */
@Derive[Equatable, ToString]
public enum DbFailure {
    /**
     * SQL 语句不合法或不符合所选执行入口的约束。
     */
    | InvalidStatement
    /**
     * 绑定参数与语句或驱动要求不匹配。
     */
    | InvalidParameter
    /**
     * 数据无法按要求解释或表示。
     */
    | InvalidData
    /**
     * 操作超过驱动允许的资源或数据上限。
     */
    | LimitExceeded
    /**
     * 数据库忙，当前操作无法继续。
     */
    | Busy
    /**
     * 写入违反数据库约束。
     */
    | Constraint
    /**
     * 会话已中止，不能再执行语句或提交。
     */
    | Aborted
    /**
     * 底层数据库报告的其他原生错误。
     */
    | Native
}

/**
 * 描述驱动失败，可携带原生状态码，消息不包含 SQL 或绑定内容。
 */
public class DbException <: Exception {
    /**
     * 提供可移植的数据库失败分类。
     *
     * @return 驱动报告的失败原因。
     */
    public let reason: DbFailure
    /**
     * 保留底层数据库的诊断状态。
     *
     * @return 原生状态码，未指定时为 0。
     */
    public let nativeStatus: Int32

    /**
     * 从失败类别和原生状态生成诊断消息。
     *
     * @param reason 可移植的失败类别。
     * @param nativeStatus 底层数据库状态码，默认为 0。
     */
    public init(reason: DbFailure, nativeStatus!: Int32 = 0) {
        super("Database ${reason}, status ${nativeStatus}")
        this.reason = reason
        this.nativeStatus = nativeStatus
    }

    /**
     * 提供异常的显示类名。
     *
     * @return 固定字符串 DbException。
     */
    protected override func getClassName(): String { "DbException" }
}

/**
 * 显式提供数据库连接的工厂，可能被多个线程同时调用。
 */
public interface DbDriver {
    /**
     * 打开一条独立连接并移交所有权。
     *
     * @return 初始处于自动提交模式、由调用方负责关闭的连接。
     * @throws DbException 驱动无法建立连接。
     */
    func open(): DbConnection
}

/**
 * 同步独占连接，所有操作包括关闭均须串行，不同租约可在不同线程。禁止 SQL 自行控制事务。关闭消耗连接并回滚未完成的事务，包括提交失败后遗留的事务。
 */
public interface DbConnection <: Resource {
    /**
     * 结束自动提交模式，开始显式事务。
     *
     * @throws DbException 驱动无法开始事务。
     */
    func begin(): Unit
    /**
     * 提交当前事务，失败后仍须回滚或关闭连接。
     *
     * @throws DbException 驱动提交失败。
     */
    func commit(): Unit
    /**
     * 放弃当前事务中的未提交修改。
     *
     * @throws DbException 驱动回滚失败。
     */
    func rollback(): Unit
    /**
     * 执行单条不返回行的语句，不允许 SQL 接管事务。
     *
     * @param sql 待执行的 SQL 文本。
     * @param parameters 按位置绑定的参数，绑定期间借用二进制数组。
     * @throws DbException 驱动拒绝语句或参数，或执行失败。
     */
    func execute(sql: String, parameters: Array<DbValue>): Unit

    /**
     * 同步逐行访问结果，返回或抛出后不得保留活动游标。
     *
     * @param sql 产生结果行的单条 SQL。
     * @param parameters 按位置绑定的参数，绑定期间借用二进制数组。
     * @param visit 接收独立行，返回 false 即停止，抛错时向外传播。
     * @return 访问器接收的行数，包括最后返回 false 的行。
     * @throws DbException 驱动拒绝语句或参数，或查询失败。
     */
    func query(sql: String, parameters: Array<DbValue>, visit: (Array<DbValue>) -> Bool): Int64
}
