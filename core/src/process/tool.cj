package oros.process

import oros.bytes.ByteView
import oros.env.{Args, Environment}
import oros.io.{IOException, IOOptions}
import std.sync.Monitor

/// The program is also argv[0]. SearchPath resolves relative PATH entries
/// against the supplied absolute base without changing the working directory.
public enum ToolProgram {
    | Absolute(Args)
    | SearchPath(Args, String)
}

/// Retained prefixes are independent of observed output limits. Equality is
/// allowed; the first byte beyond a limit interrupts the execution.
public struct ToolLimits {
    public let retain: ProcessCaptureLimits
    public let stdoutLimit: Int64
    public let combinedLimit: Int64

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

/// Finished means no policy interruption, not a successful exit or clean I/O.
public enum ToolEnd {
    | Finished | Cancelled | TimedOut | StdoutLimit | OutputLimit | DrainTimeout | EngineStopped
}

/// Actual stage and stream outcomes remain available after policy interruption.
public struct ToolResult {
    public let end: ToolEnd
    public let capture: ProcessCaptureResult
    public let controlError: ?IOException

    public init(end: ToolEnd, capture: ProcessCaptureResult, controlError: ?IOException) {
        this.end = end
        this.capture = capture
        this.controlError = controlError
    }
}

/// Owns one execution through stream retirement and child reaping. Requires a
/// managed scope and explicit deadline. A deadline starts cleanup, not a return
/// bound. Launch and lost wait ownership fail rather than inventing an exit.
public interface ToolRunner {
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
