package oros.process

import oros.env.{Args, Environment}
import oros.io.{IOException, IOErrorKind}
import oros.path.Path

/* Linux launches this path directly; argv[0] and all later arguments are literal. */
public class ProcessCommand {
    public let executable: Path
    public let argumentZero: String
    public let environment: Environment
    private let arguments: Array<String>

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

    public prop argumentCount: Int64 { get() { arguments.size } }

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

/* Exit value, not evidence that its standard streams or wait status have retired. */
public enum ProcessExit {
    | Exited(Int32)
    | Signalled(Int32)
}

/* Independent prefixes make retention deterministic, regardless of drain order. */
public struct ProcessCaptureLimits {
    public let stdoutBytes: Int64
    public let stderrBytes: Int64
    public let totalBytes: Int64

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
