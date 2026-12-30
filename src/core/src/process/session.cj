package oros.process

import oros.bytes.ByteView
import oros.io.{IOOptions, StreamViews}

/**
 * 独立观察一个子进程的退出与回收。多个等待者可以重复观察同一结果，不会因此关闭管道或接管回收。
 */
public interface ProcessChild {
    /**
     * 等待真实退出状态，不消费结果，也不等待流退役。
     * @return 退出码或终止信号。
     * @throws ProcessWaitError 引擎无法确认原始退出状态。
     */
    func waitExit(): ProcessExit
    /**
     * 可取消地等待退出。停止只影响本次观察，不向子进程发信号。
     * @param options 本次观察的取消信号与同域截止时间。
     * @return 实际退出码或终止信号。
     * @throws IllegalArgumentException 截止时间不属于引擎时钟域。
     * @throws IOException 本次等待取消或超时。
     * @throws ProcessWaitError 无法确认原始退出状态。
     */
    func waitExit(options!: IOOptions): ProcessExit
    /**
     * 立即检查引擎是否确认回收原始子进程。
     * @return 确认回收才为真，尚未确认或丢失等待权均为假。
     */
    func isReaped(): Bool
    /**
     * 等待引擎完成原始子进程的回收，退出观察不能替代这一步。
     * @throws ProcessWaitError 无法确认由引擎回收。
     */
    func waitReaped(): Unit
    /**
     * 等待原始子进程回收，取消或超时不撤销引擎的回收职责。
     * @param options 本次等待使用的取消信号和同域截止时间。
     * @throws IllegalArgumentException 截止时间不属于引擎时钟域。
     * @throws IOException 等待取消或超时。
     * @throws ProcessWaitError 无法确认由引擎回收。
     */
    func waitReaped(options!: IOOptions): Unit
}

/**
 * 手工驱动管线的父端视图。端点由引擎持有，使用时遵循流的作用域规则。
 */
public interface ProcessPipeline {
    /**
     * 向首级提供输入，写完后关闭写端以传递 EOF。
     * @return 借用的标准输入写端视图。
     */
    prop stdin: StreamViews
    /**
     * 读取末级的输出。后代仍持有写端时，EOF 可能晚于末级退出。
     * @return 借用的标准输出读端视图。
     */
    prop stdout: StreamViews
    /**
     * 读取所有阶段合并的错误输出。
     * @return 借用的标准错误读端视图。
     */
    prop stderr: StreamViews
    /**
     * 统计管线中的阶段。
     * @return 可独立观察的子进程数。
     */
    prop childCount: Int64
    /**
     * 按管线顺序选取某一级。
     * @param index 从零开始的阶段编号。
     * @return 该级退出与回收的观察句柄。
     * @throws IndexOutOfBoundsException 编号不在管线范围内。
     */
    func child(index: Int64): ProcessChild
    /**
     * 停止在途端点操作并释放父侧管道，不发终止信号、不等待或转移子进程。Linux 要求在受管作用域内调用。
     * @throws IllegalArgumentException Linux 调用方不在任务作用域内。
     * @throws IOException 端点释放时发生 I/O 故障。
     */
    func closeStreams(): Unit
}

/**
 * 记录单个阶段的退出观察结果，不用合成退出码代替等待失败。
 */
public enum ProcessStageOutcome {
    /**
     * 成功观察到该级的实际退出码或终止信号。
     */
    | Observed(ProcessExit)
    /**
     * 无法取得该级的退出状态，保留原始等待错误。
     */
    | WaitFailed(ProcessWaitError)

    /**
     * 拆出退出状态或抛出本阶段保存的等待错误。
     * @return 实际观察到的 ProcessExit。
     * @throws ProcessWaitError 本阶段属于 WaitFailed 分支。
     */
    public func requireExit(): ProcessExit {
        match (this) {
            case Observed(exit) => exit
            case WaitFailed(error) => throw error
        }
    }
}

/**
 * 汇集三路流退役后的记录与每一级的退出观察结果，等待失败按阶段保留。
 */
public struct ProcessCaptureResult {
    /**
     * 保存标准输入、输出和错误流的各自结果。
     * @return 三路传输进度、终态与释放故障。
     */
    public let streams: ProcessStreamsCapture
    private let outcomes: Array<ProcessStageOutcome>

    /**
     * 组合流结果并复制阶段结果数组，调用方随后可修改原数组。
     * @param streams 已经收尾的三路流记录。
     * @param outcomes 按管线顺序排列的各级退出观察结果。
     */
    public init(streams: ProcessStreamsCapture, outcomes: Array<ProcessStageOutcome>) {
        this.streams = streams
        this.outcomes = outcomes.clone()
    }

    /**
     * 统计已有退出观察记录的阶段，含等待失败的阶段。
     * @return 阶段结果数组的长度。
     */
    public prop childCount: Int64 { get() { outcomes.size } }
    /**
     * 按启动顺序查询某级结果，不自动抛出其中的等待错误。
     * @param index 从零开始的阶段编号。
     * @return 该级实际退出或等待失败的记录。
     * @throws IndexOutOfBoundsException 编号超出结果数组范围。
     */
    public func stage(index: Int64): ProcessStageOutcome { outcomes[index] }
}

/**
 * 观察后台捕获的完成结果。停止一次等待不会取消后台排空或终止进程。
 */
public interface ProcessCapture {
    /**
     * 等待三路流全部退役且各级退出观察完成。
     * @return 含每一级退出或等待失败记录的捕获结果。
     */
    func waitResult(): ProcessCaptureResult
    /**
     * 按指定条件等待捕获完成。中止观察后仍可再次等待。
     * @param options 只约束本次观察的取消信号与同域截止时间。
     * @return 三路流及所有阶段的结果。
     * @throws IllegalArgumentException 截止时间不属于引擎时钟域。
     * @throws IOException 本次等待取消或超时。
     */
    func waitResult(options!: IOOptions): ProcessCaptureResult
}

/**
 * 启动管线并负责端点退役和子进程回收。Linux 实现需显式启用 orosProcess，不应在外部回收其子进程。
 */
public interface ProcessEngine {
    /**
     * 启动手工驱动的管线，失败时不交付部分句柄。
     * @param stages 按数据流向排列的非空命令数组。
     * @return 包含父侧管道和各级子进程的句柄。
     * @throws IllegalArgumentException 未提供任何阶段。
     * @throws ProcessLaunchError 某级启动失败。
     * @throws IOException 引擎停止、资源不足、超过限额或管道创建失败。
     */
    func startPipeline(stages: Array<ProcessCommand>): ProcessPipeline
    /**
     * 启动后台捕获，并行写入输入快照、排空标准输出和合并的标准错误。超过保留容量仍继续读取。
     * @param stages 按数据流向排列的非空命令数组。
     * @param input 接纳时复制的输入字节，允许为空。
     * @param limits 两路独立的前缀保留额度及总预算。
     * @return 可以重复观察结果的捕获句柄。
     * @throws IllegalArgumentException 未提供任何阶段。
     * @throws ProcessLaunchError 某级启动失败。
     * @throws IOException 引擎停止、资源不足、超过限额或管道创建失败。
     */
    func capturePipeline(stages: Array<ProcessCommand>, input: ByteView, limits: ProcessCaptureLimits): ProcessCapture
    /**
     * 停止接纳，退役父侧端点并等待子进程回收或明确的等待故障。Linux 普通管线不发终止信号，仍在运行的进程可使调用持续等待。
     * @throws ProcessWaitError 无法确认原始子进程的等待状态。
     * @throws IOException 关闭资源时发生 I/O 故障。
     */
    func shutdown(): Unit
}

/**
 * 标识管线启动失败的阶段和原生原因，与程序成功启动后返回非零退出码不同。
 */
public class ProcessLaunchError <: Exception {
    /**
     * 定位未能启动的命令。
     * @return 从零开始的阶段编号。
     */
    public let stage: Int64
    /**
     * 保留启动时的底层诊断。
     * @return 原生启动状态码。
     */
    public let nativeStatus: Int32

    /**
     * 记录某级启动失败的原因。
     * @param stage 从零开始的失败阶段编号。
     * @param nativeStatus 启动操作返回的原生状态码。
     */
    public init(stage: Int64, nativeStatus: Int32) {
        super("Process stage ${stage} could not launch (native status ${nativeStatus})")
        this.stage = stage
        this.nativeStatus = nativeStatus
    }
}

/**
 * 引擎无法确认原始子进程的等待状态，例如另一个等待者已将其回收。
 */
public class ProcessWaitError <: Exception {
    /**
     * 保留未能确认等待状态的原因。
     * @return 原生等待状态码，不是程序退出码。
     */
    public let nativeStatus: Int32

    /**
     * 记录等待状态丢失的底层原因。
     * @param nativeStatus 原生等待操作报告的状态码。
     */
    public init(nativeStatus: Int32) {
        super("Provider could not confirm the child's original wait status (native status ${nativeStatus})")
        this.nativeStatus = nativeStatus
    }
}
