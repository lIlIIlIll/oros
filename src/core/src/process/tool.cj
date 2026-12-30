package oros.process

import oros.bytes.ByteView
import oros.env.{Args, Environment}
import oros.io.{IOException, IOOptions}
import std.sync.Monitor

/**
 * 选择单命令的定位方式。两种方式都把 Args.program 作为 argv[0]，不经 shell。
 */
public enum ToolProgram {
    /**
     * 直接启动 Args.program 指定的绝对路径，其他参数逐项照传。
     */
    | Absolute(Args)
    /**
     * 以 Args.program 的裸命令名搜索显式环境的 PATH。第二项是解析相对项和空项的绝对基目录，不切换工作目录。
     */
    | SearchPath(Args, String)
}

/**
 * 将保留容量与实际观察上限分开。恰好达到上限仍允许，再多一个字节触发中断。
 */
public struct ToolLimits {
    /**
     * 限定结果中实际保存的两路前缀。
     * @return 独立的输出前缀预算。
     */
    public let retain: ProcessCaptureLimits
    /**
     * 单独约束标准输出，未保留的字节也计入。
     * @return 允许观察的 stdout 字节数。
     */
    public let stdoutLimit: Int64
    /**
     * 约束两路合计输出，同一字节同时越过两个上限时优先报告合计超限。
     * @return 允许观察的 stdout 与 stderr 总字节数。
     */
    public let combinedLimit: Int64

    /**
     * 设置各路保留量与触发停止的观察上限。
     * @param retain stdout 容量不得超过单路上限，stderr 容量不得超过合计上限。
     * @param stdoutLimit 标准输出字节上限，允许为零。
     * @param combinedLimit 合计输出字节上限，不小于标准输出上限。
     * @throws IllegalArgumentException 观察上限为负、单路上限超过合计上限或保留容量超过对应上限。
     */
    public init(retain: ProcessCaptureLimits, stdoutLimit: Int64, combinedLimit: Int64) {
        if (stdoutLimit < 0 || combinedLimit < stdoutLimit || retain.stdoutBytes > stdoutLimit ||
            retain.stderrBytes > combinedLimit) {
            throw IllegalArgumentException("Invalid tool output limits")
        }
        this.retain = retain
        this.stdoutLimit = stdoutLimit
        this.combinedLimit = combinedLimit
    }
}

/**
 * 说明执行是否受到策略中断，退出状态和流故障另见捕获记录。
 */
public enum ToolEnd {
    /**
     * 未发生策略中断，不保证退出码为零或 I/O 和释放成功。
     */
    | Finished
    /**
     * 已启动的执行收到取消请求。
     */
    | Cancelled
    /**
     * 执行达到截止时间并启动收尾。
     */
    | TimedOut
    /**
     * 标准输出先越过单路观察上限。
     */
    | StdoutLimit
    /**
     * 两路合计输出越过上限，包括同时越过单路上限的情形。
     */
    | OutputLimit
    /**
     * 程序退出后管道未及时排空，触发主动清理。
     */
    | DrainTimeout
    /**
     * 引擎停机中断了受管执行。
     */
    | EngineStopped
}

/**
 * 单次受管执行的结果。即使策略中断也保留实际退出和流记录。
 */
public struct ToolResult {
    /**
     * 标识是否中断及中断原因。
     * @return 此次执行的策略终态。
     */
    public let end: ToolEnd
    /**
     * 检查实际退出、各路进度和释放故障。
     * @return 单命令的完整捕获记录。
     */
    public let capture: ProcessCaptureResult
    /**
     * 单列进程控制操作发生的故障。
     * @return 控制错误，未记录时为 None。
     */
    public let controlError: ?IOException

    /**
     * 组合策略终态、真实执行记录和控制故障。
     * @param end 正常结束或中断的原因。
     * @param capture 该执行产生的捕获结果。
     * @param controlError 控制操作的错误，没有时传 None。
     */
    public init(end: ToolEnd, capture: ProcessCaptureResult, controlError: ?IOException) {
        this.end = end
        this.capture = capture
        this.controlError = controlError
    }
}

/**
 * 独占一次受管执行，负责流退役与子进程回收。必须在 spawnScoped 中提供同域截止时间，截止只触发清理，不限定返回时间。
 */
public interface ToolRunner {
    /**
     * 同步运行一个程序。启动失败和等待失权不会伪造退出值；非零退出码从捕获记录读取。
     * @param program 绝对路径命令或带绝对基目录的搜索命令。
     * @param environment 显式子进程环境，搜索只读取其中的 PATH。
     * @param input 复制给标准输入的字节，允许为空。
     * @param limits 前缀保留预算与输出中断上限。
     * @param options 必须含引擎同域的绝对截止时间，可附取消信号。
     * @return 策略终态、流与退出记录以及可选的控制错误。
     * @throws IllegalArgumentException 命令无效、未指定截止时间或时钟域不匹配。
     * @throws IllegalStateException 未在受管作用域内调用。
     * @throws IOException 启动前已停止、引擎关闭或预算不足。
     * @throws ProcessLaunchError 搜索失败或程序无法启动。
     * @throws ProcessWaitError 无法确认原始子进程的等待状态。
     */
    func runTool(program: ToolProgram, environment: Environment, input: ByteView, limits: ToolLimits,
        options!: IOOptions): ToolResult
}

class ToolBudget {
    private let gate = Monitor()
    private var stdoutLeft: Int64
    private var combinedLeft: Int64
    private var decided = false
    private let notify: (ToolEnd) -> Unit
    var onFailure: ?() -> Unit = None

    init(limits: ToolLimits, notify: (ToolEnd) -> Unit) {
        stdoutLeft = limits.stdoutLimit
        combinedLeft = limits.combinedLimit
        this.notify = notify
    }

    func accept(count: Int64, stdout: Bool): Unit {
        let reason = synchronized(gate) {
            if (decided) { return }
            if (count <= combinedLeft && (!stdout || count <= stdoutLeft)) {
                combinedLeft -= count
                if (stdout) { stdoutLeft -= count }
                return
            }
            decided = true
            if (stdout && stdoutLeft < combinedLeft) { ToolEnd.StdoutLimit } else { ToolEnd.OutputLimit }
        }
        var delivered = false
        try {
            notify(reason)
            delivered = true
        } finally {
            if (!delivered && let Some(withdraw) <- onFailure) { withdraw() }
        }
    }
}
