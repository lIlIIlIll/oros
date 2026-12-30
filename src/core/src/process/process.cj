package oros.process

import oros.env.{Args, Environment}
import oros.io.{IOException, IOErrorKind}
import oros.path.Path

/**
 * 描述直接启动的命令。Linux 按绝对路径执行，不经 shell 或 PATH 搜索，不隐式继承环境。
 */
public class ProcessCommand {
    /**
     * 定位实际执行的文件。
     * @return 程序的绝对路径，可以不同于传给程序的名称。
     */
    public let executable: Path
    /**
     * 指定程序看到的首个参数。
     * @return 非空的 argv[0] 文本。
     */
    public let argumentZero: String
    /**
     * 指定传给子进程的变量集合。
     * @return 构造时选定的显式环境。
     */
    public let environment: Environment
    private let arguments: Array<String>

    /**
     * 验证启动字符串并快照参数，空参数和 shell 特殊字符按原文保留。
     * @param executable 实际启动的绝对路径。
     * @param args program 指定 argv[0]，其余参数按顺序复制。
     * @param environment 子进程的完整环境，默认 Environment.empty()。
     * @throws IllegalArgumentException 路径非绝对、程序名为空、环境名为空或包含等号，或任一启动字符串含 NUL。
     */
    public init(executable: Path, args: Args, environment!: Environment = Environment.empty()) {
        if (!executable.isAbsolute() || args.program.size == 0) {
            throw IllegalArgumentException("A process requires an absolute executable path and a nonempty argv[0]")
        }
        requireCString(executable.toString())
        requireCString(args.program)
        let snapshot = args.toArray()
        for (argument in snapshot) { requireCString(argument) }
        for (name in environment.names()) {
            if (name.size == 0 || hasByte(name, 0x3d)) {
                throw IllegalArgumentException("An environment name must be nonempty and cannot contain '='")
            }
            requireCString(name)
            requireCString(environment.get(name).getOrThrow())
        }
        this.executable = executable
        this.argumentZero = args.program
        this.arguments = snapshot
        this.environment = environment
    }

    /**
     * 统计程序名之后的参数。
     * @return 不含 argv[0] 的参数个数。
     */
    public prop argumentCount: Int64 { get() { arguments.size } }

    /**
     * 读取参数快照中的一项。
     * @param index 从零开始的位置，零对应 argv[1]。
     * @return 未经展开的参数文本。
     * @throws IndexOutOfBoundsException 下标为负或不小于 argumentCount。
     */
    public func argument(index: Int64): String { arguments[index] }

    private static func requireCString(text: String): Unit {
        if (hasByte(text, 0)) { throw IllegalArgumentException("Process strings cannot contain NUL") }
    }

    private static func hasByte(text: String, byte: UInt8): Bool {
        for (i in 0..text.size) {
            if (text[i] == byte) { return true }
        }
        false
    }
}

/**
 * 区分正常退出与信号终止。看到退出结果不意味着管道已经退役或子进程已经回收。
 */
public enum ProcessExit {
    /**
     * 程序自行退出，携带实际退出码，允许非零。
     */
    | Exited(Int32)
    /**
     * 程序因信号终止，携带终止信号编号。
     */
    | Signalled(Int32)
}

/**
 * 分别限定两路输出保留的前缀长度，保留量不依赖排空先后。普通捕获在超限后继续读取。
 */
public struct ProcessCaptureLimits {
    /**
     * 标准输出独享的保留容量。
     * @return 最多保留的 stdout 字节数，零表示不保留。
     */
    public let stdoutBytes: Int64
    /**
     * 标准错误独享的保留容量。
     * @return 最多保留的 stderr 字节数，零表示不保留。
     */
    public let stderrBytes: Int64
    /**
     * 约束本次捕获中两路前缀的总容量，不含输入和工作缓冲区。
     * @return 前缀容量之和的字节上限。
     */
    public let totalBytes: Int64

    /**
     * 划分两路保留额度，多余总预算不会自动分给某一路。
     * @param stdoutBytes 标准输出前缀容量，单位为字节。
     * @param stderrBytes 标准错误前缀容量，单位为字节。
     * @param totalBytes 两路前缀合计的字节预算。
     * @throws IllegalArgumentException 任一容量为负。
     * @throws IOException 两路容量之和超过总预算，错误种类为 LimitExceeded。
     */
    public init(stdoutBytes: Int64, stderrBytes: Int64, totalBytes: Int64) {
        if (stdoutBytes < 0 || stderrBytes < 0 || totalBytes < 0) {
            throw IllegalArgumentException("Process capture byte limits must be nonnegative")
        }
        if (stderrBytes > totalBytes || stdoutBytes > totalBytes - stderrBytes) {
            throw IOException(IOErrorKind.LimitExceeded, "Process capture prefixes exceed the per-call output budget")
        }
        this.stdoutBytes = stdoutBytes
        this.stderrBytes = stderrBytes
        this.totalBytes = totalBytes
    }
}
