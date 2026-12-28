package oros.process

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.io.{IOErrorKind, IOException}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/*
 * PROC-CAPTURE regression for the observation bound.
 *
 * These drive the same transport-independent drain the pumps use, with an
 * app-local reader closure, so the saturation behaviour is proven without a
 * stream host and without any production knob for an initial count.
 */

@When[test]
private func requireThat(condition: Bool, message: String): Unit {
    if (!condition) { throw IllegalStateException(message) }
}

@When[test]
@Test
func throwingLimitNotificationWithdrawsOnce(): Unit {
    let failure = IllegalStateException("notification")
    let budget = ToolBudget(ToolLimits(ProcessCaptureLimits(0, 0, 0), 0, 0), { _ => throw failure })
    let calls = [0]
    budget.onFailure = Some({ => calls[0]++ })
    let caught = @AssertThrows[IllegalStateException](budget.accept(1, true))
    @Expect(refEq(caught, failure))
    budget.accept(1, false)
    @Expect(calls[0], 1)
}

@When[test]
@Test
func toolBudgetCountsFailurePrefixAndBreaksTies(): Unit {
    let decisions = [""]
    let limits = ToolLimits(ProcessCaptureLimits(3, 0, 3), 5, 8)
    let buffers = ProcessCaptureBuffers.forTool(ByteView.empty, limits, 8, { reason =>
        decisions[0] += match (reason) {
            case ToolEnd.OutputLimit => "combined"
            case ToolEnd.StdoutLimit => "stdout"
            case _ => "other"
        }
    })
    let memory = buffers.fetch()
    let err = memory.stderr
    let stderr = drainOutputInto(err.store, err.scratch, ObservedCount(), { => false },
        { _ => throw IOException(IOErrorKind.Other, 3) }, accepted: err.accepted)
    @Expect(stderr.observed.bytes, 3)
    @Expect(stderr.retained, 0)
    let out = memory.stdout
    let reader = PlannedReads([5, 0])
    let stdout = drainOutputInto(out.store, out.scratch, ObservedCount(), { => false },
        reader.deliver, accepted: out.accepted)
    @Expect(stdout.retained, 3)
    @Expect(stdout.overflow)
    @Expect(decisions[0], "")
    out.accepted.getOrThrow()(1)
    err.accepted.getOrThrow()(1)
    @Expect(decisions[0], "combined")
    let second = ToolBudget(limits, { reason =>
        if (let ToolEnd.StdoutLimit <- reason) { decisions[0] += "stdout" }
    })
    second.accept(9, true)
    @Expect(decisions[0], "combinedstdout")
}

/*
 * A planned reader: each call delivers the next scripted amount, zero ends the
 * stream, and a planned terminal failure is thrown by the last scripted call
 * after it has delivered that call's bytes.
 */
@When[test]
private class PlannedReads {
    private var index: Int64 = 0
    private let amounts: Array<Int64>
    private let failureKind: ?IOErrorKind
    private let failureNative: Int32
    var terminal: Option<IOException> = None

    init(amounts: Array<Int64>, failureKind!: ?IOErrorKind = None, failureNative!: Int32 = 0) {
        this.amounts = amounts
        this.failureKind = failureKind
        this.failureNative = failureNative
    }

    prop exhausted: Bool { get() { index >= amounts.size } }
    prop calls: Int64 { get() { index } }

    func deliver(scratch: Array<Byte>): Int64 {
        requireThat(!exhausted, "Reader was called past its script")
        let amount = amounts[index]
        index++
        for (i in 0..amount) { scratch[i] = UInt8(0x60 + index) }
        if (let Some(failure) <- failureKind && exhausted) {
            let error = IOException(failure, amount, nativeStatus: failureNative)
            terminal = Some(error)
            throw error
        }
        amount
    }
}

/*
 * Reaching `Int64.Max` exactly is not saturation: the flag stays false and the
 * drain keeps going. Only a further delivered byte marks the count "at least",
 * and retention is unaffected by that bound.
 */
@When[test]
@Test
func observedCountSaturatesOnlyWhenCrossingTheBound(): Unit {
    let store = Array<Byte>(8, repeat: 0)
    let scratch = Array<Byte>(4, repeat: 0)
    let reads = PlannedReads([2, 1, 1, 0])
    let drained = drainOutputInto(store, scratch, ObservedCount(initial: Int64.Max - 3),
        { => false }, { target => reads.deliver(target) })

    requireThat(drained.observed.bytes == Int64.Max, "Crossing to the bound lost the exact count")
    requireThat(drained.observed.atLeast, "A count past the bound was not marked at-least")
    requireThat(drained.failure.isNone(), "A healthy drain reported a failure")
    requireThat(!drained.stopped, "A healthy drain reported an engine stop")
    requireThat(!drained.overflow, "Retention overflowed inside its own budget")
    /* Four bytes were delivered and all four fit the store. */
    requireThat(drained.retained == 4 && String.fromUtf8(store.slice(0, 4)) == "aabc",
        "Retention did not keep the delivered prefix")

    let exactStore = Array<Byte>(4, repeat: 0)
    let exactScratch = Array<Byte>(2, repeat: 0)
    let exactReads = PlannedReads([2, 0])
    let exact = drainOutputInto(exactStore, exactScratch, ObservedCount(initial: Int64.Max - 3),
        { => false }, { target => exactReads.deliver(target) })

    requireThat(exact.observed.bytes == Int64.Max - 1, "The first prefix was miscounted")
    requireThat(!exact.observed.atLeast, "A count below the bound was marked at-least")

    let finalReads = PlannedReads([2, 0])
    let atBound = drainOutputInto(Array<Byte>(4, repeat: 0), Array<Byte>(2, repeat: 0),
        ObservedCount(initial: Int64.Max - 2), { => false },
        { target => finalReads.deliver(target) })

    requireThat(atBound.observed.bytes == Int64.Max, "An exact bound count changed value")
    requireThat(!atBound.observed.atLeast,
        "Reaching the bound exactly must not be reported as saturation")
}

/*
 * After saturation the drain must keep running, and a later real read failure
 * keeps its own kind and progress while the retained prefix stays exact.
 */
@When[test]
@Test
func saturatedDrainContinuesToOriginalFailure(): Unit {
    let store = Array<Byte>(4, repeat: 0)
    let scratch = Array<Byte>(4, repeat: 0)
    let reads = PlannedReads([2, 3, 2], failureKind: IOErrorKind.Other, failureNative: 7)
    let drained = drainOutputInto(store, scratch, ObservedCount(initial: Int64.Max - 2),
        { => false }, { target => reads.deliver(target) })

    requireThat(drained.observed.atLeast, "The count did not saturate")
    requireThat(drained.observed.bytes == Int64.Max, "A saturated count drifted from the bound")
    /* Two saturated bytes, one overflow byte, then the failing request's prefix. */
    requireThat(reads.calls == 3, "The drain stopped at saturation instead of reading the failure")
    requireThat(drained.overflow, "Bytes past the budget did not latch overflow")
    requireThat(drained.retained == 4 && String.fromUtf8(store) == "aabb",
        "Retained contents changed past the budget")

    let failure = drained.failure.getOrThrow()
    requireThat(refEq(failure, reads.terminal.getOrThrow()),
        "The original request exception object was replaced")
    requireThat(failure.kind == IOErrorKind.Other, "The original failure kind was replaced")
    requireThat(failure.transferred == 2, "The failing request's real progress was lost")
    requireThat(failure.nativeStatus == 7, "The original native status was replaced")
}

/*
 * A stopped lane performs no further request, and stopping does not rewrite a
 * failure that already exists.
 */
@When[test]
@Test
func engineStopEndsTheDrainWithoutInventingAnError(): Unit {
    let reads = PlannedReads([1, 1, 1])
    let drained = drainOutputInto(Array<Byte>(4, repeat: 0), Array<Byte>(1, repeat: 0),
        ObservedCount(), { => reads.calls == 1 }, { target => reads.deliver(target) })

    requireThat(drained.stopped, "A latched stop was not reported")
    requireThat(drained.failure.isNone(), "Stopping invented a terminal I/O error")
    requireThat(reads.calls == 1, "A stopped drain issued another request")
    requireThat(drained.observed.bytes == 1, "The bytes delivered before the stop were lost")
}

/*
 * A nonempty request that accepts nothing is this call's `WriteZero` with zero
 * progress, while the lane keeps the aggregate it already accepted.
 */
@When[test]
@Test
func writeZeroIsPerRequestWhileProgressIsAggregate(): Unit {
    let plan = PlannedWrites([2, 0])
    let fed = feedInputInto(ByteView(Array<Byte>(8, repeat: 0x62)), 3, { => false },
        { request => plan.accept(request) })

    let failure = fed.failure.getOrThrow()
    requireThat(failure.kind == IOErrorKind.WriteZero, "A zero-accept write was not WriteZero")
    requireThat(failure.transferred == 0, "WriteZero progress must be the call's own zero")
    requireThat(fed.accepted == 2, "The aggregate accepted count was lost or rewritten")
    requireThat(!fed.stopped, "A write failure was reported as an engine stop")
    requireThat(plan.calls == 2, "Feeding did not stop at the zero-accept request")

    /* Each request is clamped to the chunk, never the whole input. */
    let sizes = PlannedWrites([3, 3, 2])
    let whole = feedInputInto(ByteView(Array<Byte>(8, repeat: 0x62)), 3, { => false },
        { request => sizes.accept(request) })
    requireThat(whole.failure.isNone(), "A complete feed reported a failure")
    requireThat(whole.accepted == 8, "A complete feed lost accepted bytes")
    requireThat(sizes.largest == 3, "A write request exceeded the reserved chunk")
}

/* Accepts a prefix of each request, then a planned zero, recording request sizes. */
@When[test]
private class PlannedWrites {
    private let amounts: Array<Int64>
    private var index: Int64 = 0
    private var maximum: Int64 = 0

    init(amounts: Array<Int64>) { this.amounts = amounts }

    prop calls: Int64 { get() { index } }
    prop largest: Int64 { get() { maximum } }

    func accept(request: ByteView): Int64 {
        if (index >= amounts.size) { return 0 }
        if (request.size > maximum) { maximum = request.size }
        let amount = amounts[index]
        index++
        amount
    }
}

/*
 * A refusal is not an I/O result: it carries no progress of its own, so an
 * adapter that refuses a request after earlier bytes were already delivered
 * must not erase them. What was actually delivered stays in the lane's trusted
 * prefix and count, the refusal keeps its own identity, and the lane reports
 * `RequestRefused` rather than a fabricated I/O failure.
 */
@When[test]
private class RefusingReads {
    private let amounts: Array<Int64>
    private var index: Int64 = 0
    let stop = RefusalStop()

    init(amounts: Array<Int64>) { this.amounts = amounts }

    func deliver(scratch: Array<Byte>): Int64 {
        if (index >= amounts.size) { throw stop.refusal }
        let amount = amounts[index]
        index++
        for (i in 0..amount) { scratch[i] = UInt8(0x70 + index) }
        amount
    }
}

/* Holds the exact object the adapter would raise for a refused request. */
@When[test]
private class RefusalStop {
    let refusal: Exception = IllegalStateException("Adapter refused the request")

    init() {}
}

@When[test]
@Test
func refusedRequestKeepsTrustedPrefixAndIdentity(): Unit {
    let store = Array<Byte>(4, repeat: 0)
    let scratch = Array<Byte>(2, repeat: 0)
    let reads = RefusingReads([2, 1])
    let drained = drainOutputInto(store, scratch, ObservedCount(), { => false },
        { target => reads.deliver(target) })

    requireThat(drained.refusal.isSome(), "A non-I/O refusal was not reported as a refusal")
    requireThat(drained.failure.isNone(), "A refusal was reclassified as an I/O failure")
    requireThat(drained.observed.bytes == 3, "Bytes delivered before the refusal were lost")
    requireThat(drained.retained == 3, "The trusted prefix was not retained")
    requireThat(String.fromUtf8(store.slice(0, 3)) == "qqr", "The retained prefix contents changed")
    match (drained.refusal.getOrThrow()) {
        case Fault(error) =>
            requireThat(refEq(error, reads.stop.refusal), "The refused exception identity was replaced")
        case Faulted(_) => throw IllegalStateException("An Exception was reported as an Error")
    }
    /* Neither stop nor overflow was invented for the refusal. */
    requireThat(!drained.stopped, "A refusal was reported as an engine stop")
    requireThat(!drained.overflow, "A refusal inside the budget latched overflow")
}

/*
 * A refusal can also be a program `Error`. It keeps its own identity, keeps the
 * earlier bytes, and ends the lane as `RequestRefused` rather than as an I/O
 * failure or an engine stop.
 */
/*
 * A real SDK program `Error`, captured the way the other Oros fixtures do it:
 * the request exceeds the address space so the runtime refuses it immediately
 * instead of consuming memory.
 */
@When[test]
private func refusedProgramErrorForTest(): OutOfMemoryError {
    try {
        let bytes = blackBox(Array<Byte>(Int64.Max, repeat: 0)).size
        throw IllegalStateException("Expected a program Error; allocated ${bytes} bytes")
    } catch (error: OutOfMemoryError) {
        error
    }
}

/* One scripted read: deliver a byte, then raise the captured program fault. */
@When[test]
private class ErrorThenRefusal {
    private let raised: Error
    private var allowed = 1

    init(raised: Error) { this.raised = raised }

    func deliver(target: Array<Byte>): Int64 {
        if (allowed == 0) { throw raised }
        allowed--
        target[0] = 0x71
        1
    }
}

@When[test]
@Test
func refusedRequestPreservesProgramErrorIdentity(): Unit {
    let raised = refusedProgramErrorForTest()
    let reads = ErrorThenRefusal(raised)
    let drained = drainOutputInto(Array<Byte>(4, repeat: 0), Array<Byte>(2, repeat: 0),
        ObservedCount(), { => false }, { target => reads.deliver(target) })

    match (drained.refusal.getOrThrow()) {
        case Faulted(error) =>
            requireThat(refEq(error, raised), "The refused Error identity was replaced")
        case Fault(_) => throw IllegalStateException("An Error was reported as an Exception")
    }
    requireThat(drained.failure.isNone(), "A refused Error was reclassified as an I/O failure")
    requireThat(drained.observed.bytes == 1, "Bytes delivered before the refusal were lost")
    requireThat(laneEndOf(drained.failure, drained.refusal, false) ==
        ProcessLaneEnd.RequestRefused, "A refused lane did not report RequestRefused")
}

/*
 * A release that is superseded is not damage. `Closed` means the end is already
 * released and `Cancelled` means the owner upgraded this close into an abort;
 * a real fault such as a native `EIO` is still retained exactly once.
 */
@When[test]
@Test
func releaseSupersessionIsNotAPhysicalFault(): Unit {
    requireThat(releaseOutcomeOf(IOException(IOErrorKind.Closed, 0)).isNone(),
        "An already-released end was reported as a release failure")
    requireThat(releaseOutcomeOf(IOException(IOErrorKind.Cancelled, 0)).isNone(),
        "An abort upgrade was reported as a physical release failure")

    let eio = IOException(IOErrorKind.Other, 0, nativeStatus: 5)
    let reported = releaseOutcomeOf(eio).getOrThrow()
    match (reported) {
        case IoFailure(error) =>
            requireThat(refEq(error, eio), "The real release fault was replaced")
            requireThat(error.nativeStatus == 5, "The real release native status was lost")
        case _ => throw IllegalStateException("A real release fault was reclassified")
    }

    /*
     * A superseded status that still carries a native code, progress or causes
     * is a real fault: it must not be swallowed by the kind alone.
     */
    let nativeClosed = IOException(IOErrorKind.Closed, 0, nativeStatus: 9)
    match (releaseOutcomeOf(nativeClosed).getOrThrow()) {
        case IoFailure(error) =>
            requireThat(refEq(error, nativeClosed), "A native code on Closed was dropped")
            requireThat(error.nativeStatus == 9, "The native code on Closed was rewritten")
        case _ => throw IllegalStateException("A native fault behind Closed was swallowed")
    }
    let progressed = IOException(IOErrorKind.Cancelled, 3)
    match (releaseOutcomeOf(progressed).getOrThrow()) {
        case IoFailure(error) =>
            requireThat(refEq(error, progressed), "Real progress on Cancelled was dropped")
            requireThat(error.transferred == 3, "The release progress was rewritten")
        case _ => throw IllegalStateException("A progressed release fault was swallowed")
    }
    /*
     * The engine reports a superseded close as `Cancelled` whose only cause is
     * the bare supersession itself; that shape must stay silent, while the same
     * outer object carrying a genuine release cause must not.
     */
    let plainStop = IOException(IOErrorKind.Cancelled, 0)
    requireThat(releaseOutcomeOf(
        IOException(IOErrorKind.Cancelled, 0, causes: [plainStop])).isNone(),
        "The engine's own superseded close was reported as damage")
    let realCause = IOException(IOErrorKind.Other, 0, nativeStatus: 5)
    match (releaseOutcomeOf(
        IOException(IOErrorKind.Cancelled, 0, causes: [plainStop, realCause])).getOrThrow()) {
        case IoFailure(error) =>
            requireThat(error.causes.size == 2 && error.nativeStatus == 0,
                "A genuine cause behind a superseded status was dropped")
        case _ => throw IllegalStateException("A release with a real cause was swallowed")
    }

    /* One release fault stays one, even when the engine merges its own abort. */
    let engineFault = ProcessReleaseFailure.Raised(IllegalStateException("abort"))
    let merged = ProcessOutput(ByteView.empty, 0, false, false, None, None,
        ProcessLaneEnd.Finished, Some(reported)).withOwnerRelease(Some(engineFault))
    match (merged.releaseFailure.getOrThrow()) {
        case Both(pair) =>
            requireThat(sameReleaseFailure(pair.first, reported),
                "The lane's own release fault was dropped")
        case _ => throw IllegalStateException("Merging lost one of the two release faults")
    }

    /* The same physical fault seen twice is one cause, not a duplicated pair. */
    let repeated = ProcessOutput(ByteView.empty, 0, false, false, None, None,
        ProcessLaneEnd.Finished, Some(reported)).withOwnerRelease(Some(reported))
    match (repeated.releaseFailure.getOrThrow()) {
        case Both(_) => throw IllegalStateException("One release cause was counted twice")
        case single => requireThat(sameReleaseFailure(single, reported),
            "A repeated release observation replaced its own cause")
    }

    /* Two distinct raised objects are two real causes and both survive. */
    let firstError = IllegalStateException("first release refusal")
    let secondError = IllegalStateException("second release refusal")
    let twice = ProcessOutput(ByteView.empty, 0, false, false, None, None,
        ProcessLaneEnd.Finished,
        Some(ProcessReleaseFailure.Raised(firstError)))
        .withOwnerRelease(Some(ProcessReleaseFailure.Raised(secondError)))
    match (twice.releaseFailure.getOrThrow()) {
        case Both(pair) =>
            requireThat(sameReleaseFailure(pair.first, ProcessReleaseFailure.Raised(firstError)) &&
                sameReleaseFailure(pair.second, ProcessReleaseFailure.Raised(secondError)),
                "Two distinct release causes were conflated")
        case _ => throw IllegalStateException("Two distinct release causes were merged into one")
    }
}

/*
 * A refused stdin write is a refusal, not a zero-length acceptance: no
 * `WriteZero` may be invented, the earlier accepted bytes stay, and the lane
 * reports `RequestRefused`.
 */
@When[test]
private class RefusingWrites {
    private let accepted: Int64
    private var calls = 0
    let stop: Exception = IllegalStateException("Adapter refused the write")

    init(accepted: Int64) { this.accepted = accepted }

    func write(request: ByteView): Int64 {
        calls++
        if (calls > 1) { throw stop }
        if (accepted <= request.size) { accepted } else { request.size }
    }
}

@When[test]
@Test
func refusedFeedIsNotAZeroWrite(): Unit {
    let writes = RefusingWrites(2)
    let fed = feedInputInto(ByteView(Array<Byte>(8, repeat: 0x62)), 3, { => false },
        { request => writes.write(request) })

    requireThat(fed.failure.isNone(), "A refused feed fabricated an I/O failure")
    requireThat(fed.refusal.isSome(), "A refused feed lost its refusal")
    requireThat(fed.accepted == 2, "Bytes accepted before the refusal were lost")
    requireThat(!fed.stopped, "A refusal was reported as an engine stop")
    match (fed.refusal.getOrThrow()) {
        case Fault(error) =>
            requireThat(refEq(error, writes.stop), "The refused write identity was replaced")
        case Faulted(_) => throw IllegalStateException("An Exception was reported as an Error")
    }
    requireThat(laneEndOf(fed.failure, fed.refusal, false) == ProcessLaneEnd.RequestRefused,
        "A refused feed did not report RequestRefused")
}

/*
 * A lane that reached its own end keeps it, and a lane the engine stopped
 * before any real end reports the stop instead of a fabricated EOF.
 */
@When[test]
@Test
func stopNeverRewritesARealEndIntoEofOrBack(): Unit {
    /* EOF already observed, with the latch moving later: still finished. */
    requireThat(laneEndAfter(None, None, false, false) == ProcessLaneEnd.Finished,
        "A completed lane without a fault was not finished")
    requireThat(laneEndAfter(None, None, true, true) == ProcessLaneEnd.EngineStopped,
        "A lane stopped before its real end reported EOF")
    requireThat(laneEndAfter(None, None, false, true) == ProcessLaneEnd.Finished,
        "A late latch rewrote an already-finished lane")

    /* The engine withdrawing the end is a stop, not a lane EOF. */
    let withdrawn = IOException(IOErrorKind.Closed, 0)
    requireThat(laneEndAfter(Some(withdrawn), None, false, true) == ProcessLaneEnd.EngineStopped,
        "An engine-withdrawn end reported an I/O failure")
    requireThat(laneEndAfter(Some(withdrawn), None, false, false) == ProcessLaneEnd.IoFailure,
        "A Close fault without a stop was not an I/O failure")

    /* A real terminal fault keeps its kind regardless of the latch. */
    let eio = IOException(IOErrorKind.Other, 3, nativeStatus: 5)
    requireThat(laneEndAfter(Some(eio), None, true, true) == ProcessLaneEnd.IoFailure,
        "A real I/O fault was rewritten as an engine stop")

    /* A refusal outranks both, and a latched stop cannot turn it into a stop. */
    let refusal = ProcessLaneRefusal.Fault(IllegalStateException("refused"))
    requireThat(laneEndAfter(None, Some(refusal), true, true) == ProcessLaneEnd.RequestRefused,
        "A refusal was rewritten as an engine stop")
}
