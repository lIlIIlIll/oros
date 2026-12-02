package oros_process_tool

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.process.{ProcessCapture, ProcessCaptureResult, ProcessLaneEnd, ProcessLaneRefusal,
    ProcessLaunchError, ProcessOutput, ProcessReleaseFailure}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.LinuxProcessEngine
import std.sync.Monitor

private class ObserverClock <: Clock {
    private let system = SystemClock()
    private let gate = Monitor()
    private var wakes = 0
    private var observerReturned = false

    public func now(): MonotonicInstant { system.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let wake = system.scheduleWake(at, onDue)
        synchronized(gate) {
            wakes++
            gate.notifyAll()
        }
        wake
    }

    func awaitRegistration(): Bool {
        synchronized(gate) {
            while (wakes < 2 && !observerReturned) { gate.wait() }
            wakes == 2 && !observerReturned
        }
    }

    func returned(): Unit {
        synchronized(gate) {
            observerReturned = true
            gate.notifyAll()
        }
    }

    func scheduled(): Int64 { synchronized(gate) { wakes } }
}

private enum Observation {
    | Result(ProcessCaptureResult)
    | Cancelled
    | Failed
}

private func observe(handle: ProcessCapture, clock: ObserverClock, options: IOOptions,
    label: String, allowCancel: Bool): Observation {
    try {
        Observation.Result(handle.waitResult(options: options))
    } catch (error: IOException) {
        if (allowCancel && error.kind == IOErrorKind.Cancelled && error.transferred == 0) {
            Observation.Cancelled
        } else {
            reportIo(label, error)
            Observation.Failed
        }
    } catch (error: Exception) {
        reportException(label, error)
        Observation.Failed
    } catch (error: Error) {
        eprintln("${label}: ${error.message}")
        Observation.Failed
    } finally {
        clock.returned()
    }
}

private func observeWithCancel(handle: ProcessCapture, clock: ObserverClock): (ProcessCaptureResult, Bool) {
    let source = CancellationSource()
    let due = Some(clock.now() + Duration.second * 120)
    let first = spawnScoped {
        observe(handle, clock, IOOptions(token: source.token, deadline: due), "observer first", true)
    }
    let second = try {
        spawnScoped { observe(handle, clock, IOOptions(deadline: due), "observer second", false) }
    } catch (error: Exception) {
        source.cancel()
        first.await()
        throw error
    } catch (error: Error) {
        source.cancel()
        first.await()
        throw error
    }
    // waitResult installs the token subscription before scheduling its deadline. These are the
    // only two calls with deadlines. Either can instead return an already-published result.
    if (clock.awaitRegistration()) { source.cancel() }
    let firstOutcome = first.await()
    // In the gated case the driver must see both facts before it releases the child.
    match (firstOutcome) {
        case Cancelled =>
            say("observer clock=forwarded wakes=${clock.scheduled()}")
            say("observer cancelled=0")
        case Result(_) => say("observer first=result")
        case Failed => ()
    }
    let secondOutcome = second.await()
    match ((firstOutcome, secondOutcome)) {
        case (Failed, Result(result)) =>
            say("observer second=result")
            (result, true)
        case (_, Result(result)) =>
            say("observer second=result")
            (result, false)
        case (Result(result), Failed) => (result, true)
        // A failed observation is not evidence of a failed capture. Observe the real
        // capture without a deadline, keeping the original observation failure visible.
        case _ => (handle.waitResult(), true)
    }
}

private func laneEnd(end: ProcessLaneEnd): String {
    match (end) {
        case ProcessLaneEnd.Finished => "finished"
        case ProcessLaneEnd.IoFailure => "io-failure"
        case ProcessLaneEnd.EngineStopped => "engine-stopped"
        case ProcessLaneEnd.RequestRefused => "request-refused"
    }
}

private func reportRelease(label: String, failure: ProcessReleaseFailure): Unit {
    match (failure) {
        case IoFailure(error) => reportIo(label, error)
        case Raised(error) => reportException(label, error)
        case RaisedError(error) => eprintln("${label}: ${error.message}")
        case Both(pair) =>
            reportRelease(label, pair.first)
            reportRelease(label, pair.second)
    }
}

private func reportLane(label: String, end: ProcessLaneEnd, failure: Option<IOException>,
    refusal: Option<ProcessLaneRefusal>, release: Option<ProcessReleaseFailure>): Bool {
    if (let Some(error) <- failure) { reportIo("${label} failure", error) }
    if (let Some(original) <- refusal) {
        match (original) {
            case Fault(error) => reportException("${label} refusal", error)
            case Faulted(error) => eprintln("${label} refusal: ${error.message}")
        }
    }
    if (let Some(error) <- release) { reportRelease("${label} release-failure", error) }
    if (end == ProcessLaneEnd.EngineStopped) { eprintln("${label}: engine-stopped") }
    end != ProcessLaneEnd.Finished || failure.isSome() || refusal.isSome() || release.isSome()
}

private func reportOutput(label: String, output: ProcessOutput): Bool {
    sayHex("${label} kept=${output.prefix.size} seen=${output.observedBytes} overflow=${output.overflow} hex=",
        output.prefix)
    if (output.observedAtLeast) { say("${label} observed-at-least=true") }
    reportLane(label, output.end, output.failure, output.refusal, output.releaseFailure)
}

private func reportResult(result: ProcessCaptureResult, observationFailed: Bool): Int64 {
    let streams = result.streams
    say("stdin accepted=${streams.stdinBytes} end=${laneEnd(streams.stdinEnd)}")
    let inputFailed = reportLane("stdin", streams.stdinEnd, streams.stdinFailure, streams.stdinRefusal,
        streams.stdinReleaseFailure)
    let outputFailed = reportOutput("stdout", streams.stdout)
    let stderrFailed = reportOutput("stderr", streams.stderr)
    var failed = observationFailed || inputFailed || outputFailed || stderrFailed
    var nonzero = false
    for (index in 0..result.childCount) {
        match (result.stage(index)) {
            case Observed(exit) => match (exit) {
                case Exited(code) =>
                    say("stage ${index} exit=${code}")
                    if (code != 0) { nonzero = true }
                case Signalled(signal) =>
                    say("stage ${index} signal=${signal}")
                    nonzero = true
            }
            case WaitFailed(error) =>
                say("stage ${index} wait-error=${error.nativeStatus}")
                failed = true
        }
    }
    say("result published")
    if (failed) { 3 }
    else if (nonzero) { 4 }
    else if (streams.stdout.overflow || streams.stderr.overflow) { 5 }
    else { 0 }
}

func runPipeline(cli: Cli, input: ByteView, captureBytes: Int64): Int64 {
    let observer = if (cli.cancelObserver) { Some(ObserverClock()) } else { Option<ObserverClock>.None }
    let clock: Clock = if (let Some(wrapper) <- observer) { wrapper } else { SystemClock() }
    let engine = LinuxProcessEngine(maxChildren: 2, maxSessions: Some(1i32), maxCaptureBytes: captureBytes,
        maxInputBytes: input.size, chunkBytes: ProcessChunkBytes, clock: clock)
    var shutdownComplete = false
    let status = try {
        let handle = engine.capturePipeline(cli.stages, input, cli.limits)
        let (result, observationFailed) = if (let Some(wrapper) <- observer) {
            observeWithCancel(handle, wrapper)
        } else {
            (handle.waitResult(), false)
        }
        reportResult(result, observationFailed)
    } catch (error: ProcessLaunchError) {
        eprintln("launch: stage=${error.stage} native=${error.nativeStatus}")
        3
    } catch (error: Exception) {
        reportException("capture", error)
        3
    } catch (error: Error) {
        eprintln("capture: ${error.message}")
        3
    } finally {
        shutdownComplete = cleanup("shutdown", { => engine.shutdown() })
        if (shutdownComplete) { say("shutdown complete") }
    }
    if (shutdownComplete) { status } else { 3 }
}
