package oros.process

import oros.bytes.ByteView
import oros.io.{IOOptions, StreamViews}

/* Observing exit does not consume it, close a pipe, or reap a child. */
public interface ProcessChild {
    func waitExit(): ProcessExit
    func waitExit(options!: IOOptions): ProcessExit
    func isReaped(): Bool
    func waitReaped(): Unit
    func waitReaped(options!: IOOptions): Unit
}

/* Borrowed views of engine-owned ends. Close stdin to deliver EOF explicitly. */
public interface ProcessPipeline {
    prop stdin: StreamViews
    prop stdout: StreamViews
    prop stderr: StreamViews
    prop childCount: Int64
    func child(index: Int64): ProcessChild
    /* Does not signal, wait for, or surrender ownership of any child. */
    func closeStreams(): Unit
}

/* A failed wait is a fact about its own stage, not a synthetic exit code. */
public enum ProcessStageOutcome {
    | Observed(ProcessExit)
    | WaitFailed(ProcessWaitError)

    public func requireExit(): ProcessExit {
        match (this) {
            case Observed(exit) => exit
            case WaitFailed(error) => throw error
        }
    }
}

/* A capture has retired all three streams and settled every exit observation. */
public struct ProcessCaptureResult {
    public let streams: ProcessStreamsCapture
    private let outcomes: Array<ProcessStageOutcome>

    public init(streams: ProcessStreamsCapture, outcomes: Array<ProcessStageOutcome>) {
        this.streams = streams
        this.outcomes = outcomes.clone()
    }

    public prop childCount: Int64 { get() { outcomes.size } }
    public func stage(index: Int64): ProcessStageOutcome { outcomes[index] }
}

public interface ProcessCapture {
    /* Cancellation or expiry belongs to this observation, not the capture. */
    func waitResult(): ProcessCaptureResult
    func waitResult(options!: IOOptions): ProcessCaptureResult
}

public interface ProcessEngine {
    func startPipeline(stages: Array<ProcessCommand>): ProcessPipeline
    func capturePipeline(stages: Array<ProcessCommand>, input: ByteView, limits: ProcessCaptureLimits): ProcessCapture
    /* Stops admission, retires owned streams and reaps every started child. */
    func shutdown(): Unit
}

public class ProcessLaunchError <: Exception {
    public let stage: Int64
    public let nativeStatus: Int32

    public init(stage: Int64, nativeStatus: Int32) {
        super("Process stage ${stage} could not launch (native status ${nativeStatus})")
        this.stage = stage
        this.nativeStatus = nativeStatus
    }
}

public class ProcessWaitError <: Exception {
    public let nativeStatus: Int32

    public init(nativeStatus: Int32) {
        super("Provider could not confirm the child's original wait status (native status ${nativeStatus})")
        this.nativeStatus = nativeStatus
    }
}
