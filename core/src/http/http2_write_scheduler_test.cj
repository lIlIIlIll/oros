/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/write_scheduler_test.cj, under Apache-2.0. Modified for
 * Oros: final package `oros.http`; the duplex test transports become scripted
 * `DirectWriter` + `DirectResource` pairs; ticket waits use `IOOptions` instead
 * of `OperationContext`; the two host-budget cases are rewritten against
 * scheduler-owned accounting (`Http2ConnectionLimits`, `retainedBufferBytes`,
 * `retainedBytesFor`) because the host `HttpResourceBudget` is deliberately not
 * imported here. All 17 upstream cases are present.
 */
package oros.http

@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicBool, AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*
@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, TaskScope, spawnScoped}
@When[test]
import oros.http.h2.*
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}

@When[test]
@Test
class Http2WriteSchedulerTest {
    @TestCase
    func endStreamJoinsWrittenTicketRatherThanExposingQueueAdmission(): Unit {
        let transport = PausingPartialSchedulerWriter()
        let writer = Http2WriteScheduler(transport)
        let flow = Http2FlowController()
        let state = Http2StreamRegistry(Http2ConnectionRole.Client).openLocal()
        flow.openStream(state.id)
        let stream = Http2Stream(state.id, flow, writer, state, Http2ConnectionLimits(), writer.clock)
        let stop = CancellationSource()
        let pump = spawnScoped { writer.run() }
        let first = spawnScoped { @AssertThrows[IOException](stream.endLocalStream(options: IOOptions(token: stop.token))) }
        transport.waitUntilPartialWrite()
        try {
            @Expect(!stream.isLocallyEnded)
            stop.cancel()
            @Expect(first.await().kind, IOErrorKind.Cancelled)
            @Expect(@AssertThrows[IOException](stream.output().write(ByteView("late"), options: IOOptions())).kind, IOErrorKind.Closed)
        } finally { transport.release(); writer.close() }
        @Expect(isSchedulerClosedState(pump.await()))
        @Expect(stream.isLocallyEnded)
        stream.endLocalStream()
        stream.endLocalStream()
        let frames = decodeScheduledFrames(transport.bytes())
        @Expect(frameCodes(frames), [0u8])
        @Expect(frames[0].header.flags.isEndStream())
        @Expect(frames[0].header.streamId.value, 1u32)
        @Expect(frames[0].header.length, 0u32)
    }

    @TestCase
    func gracefulJoinDoesNotPublishAClaimAndReplaysTheOriginalError(): Unit {
        let terminal = SchedulerRetirementProbe()
        let scheduler = Http2WriteScheduler(RecordingSchedulerWriter(), terminal: Some(terminal))
        scheduler.close()
        @Expect(isSchedulerClosedState(scheduler.run()))
        let owner = spawnScoped { @AssertThrows[IOException](scheduler.finishTransport()) }
        terminal.awaitClose()
        let stop = CancellationSource()
        stop.cancel()
        try {
            let stopped = @AssertThrows[IOException](scheduler.finishTransport(options: IOOptions(token: stop.token)))
            @Expect(match (stopped.kind) { case IOErrorKind.Cancelled => true; case _ => false })
            let expired = @AssertThrows[IOException](scheduler.finishTransport(
                options: IOOptions(deadline: Some(scheduler.clock.now()))))
            @Expect(match (expired.kind) { case IOErrorKind.TimedOut => true; case _ => false })
        } finally { scheduler.abort() }
        @Expect(refEq(owner.await(), terminal.failure))
        let again = @AssertThrows[IOException](scheduler.finishTransport())
        @Expect(refEq(again, terminal.failure))
        scheduler.abort()
        @Expect(terminal.abortCalls.load(), 1)
        @Expect(terminal.closeCalls.load(), 1)
    }

    @TestCase
    func successfulAbortRetryDoesNotRetireAnUnsettledGracefulOwner(): Unit {
        let terminal = SchedulerRetirementProbe(refuseOnce: true, holdClose: true)
        let scheduler = Http2WriteScheduler(RecordingSchedulerWriter(), terminal: Some(terminal))
        scheduler.close()
        @Expect(isSchedulerClosedState(scheduler.run()))
        let owner = spawnScoped { @AssertThrows[IOException](scheduler.finishTransport()) }
        terminal.awaitClose()
        try {
            let refusal = @AssertThrows[IOException](scheduler.abort())
            @Expect(refEq(refusal, terminal.failure))
            scheduler.abort()
            @Expect(terminal.isClosed() && !scheduler.transportRetired())
            let stop = CancellationSource()
            stop.cancel()
            let expired = @AssertThrows[IOException](scheduler.finishTransport(options: IOOptions(token: stop.token)))
            @Expect(expired.kind == IOErrorKind.Cancelled)
        } finally { terminal.releaseClose() }
        @Expect(refEq(owner.await(), terminal.failure))
        @Expect(scheduler.transportRetired())
        @Expect(!scheduler.finishTransport())
        @Expect(terminal.closeCalls.load() == 1 && terminal.abortCalls.load() == 2)
    }

    @TestCase
    func concurrentAbortCannotDelayGracefulCallbackSelfJoinRejection(): Unit {
        let terminal = SchedulerReentryProbe()
        let scheduler = Http2WriteScheduler(RecordingSchedulerWriter(), terminal: Some(terminal))
        terminal.reenter = { => let _ = @AssertThrows[IllegalStateException](scheduler.finishTransport()) }
        scheduler.close()
        @Expect(isSchedulerClosedState(scheduler.run()))
        let graceful = spawnScoped { scheduler.finishTransport() }
        terminal.awaitClose()
        let aborting = spawnScoped { scheduler.abort() }
        @Expect(graceful.await())
        aborting.await()
        @Expect(scheduler.transportRetired())
    }

    @TestCase
    func refusedAbortRetainsErrorAndAllowsOneActualRetry(): Unit {
        let terminal = SchedulerRetirementProbe(refuseOnce: true)
        let scheduler = Http2WriteScheduler(RecordingSchedulerWriter(), terminal: Some(terminal))
        let refused = @AssertThrows[IOException](scheduler.abort())
        @Expect(refEq(refused, terminal.failure))
        @Expect(!terminal.isClosed())
        scheduler.abort()
        scheduler.abort()
        @Expect(terminal.isClosed())
        @Expect(terminal.closeCalls.load(), 0)
        @Expect(terminal.abortCalls.load(), 2)
    }

    @TestCase
    func controlPrecedesDataAndPartialWritesDrainGracefully(): Unit {
        let transport = RecordingSchedulerWriter(maxChunk: 2)
        let scheduler = Http2WriteScheduler(transport)
        let dataOne = scheduler.enqueue(schedulerData(1u32, 1u8))
        let ping = scheduler.enqueue(schedulerPing(9u8))
        let dataThree = scheduler.enqueue(schedulerData(3u32, 3u8))
        scheduler.close()

        let state = scheduler.run()
        let frames = decodeScheduledFrames(transport.bytes())

        @Expect(isSchedulerClosedState(state))
        @Expect(frameCodes(frames), [6u8, 0u8, 0u8])
        @Expect(frames[1].header.streamId.value, 1u32)
        @Expect(frames[2].header.streamId.value, 3u32)
        @Expect(isWriteWritten(ping.wait()))
        @Expect(isWriteWritten(dataOne.wait()))
        @Expect(isWriteWritten(dataThree.wait()))
        @Expect(transport.writeCalls > 3)
        @Expect(scheduler.pendingWrites, 0)
        @Expect(scheduler.pendingBytes, 0u64)
        @Expect(scheduler.maximumPendingWrites, 3)
        @Expect(scheduler.maximumPendingBytes, 37u64)
    }

    @TestCase
    func repeatedShortWritesPreserveEveryDataFrameByte(): Unit {
        let transport = RecordingSchedulerWriter(maxChunk: 2)
        let scheduler = Http2WriteScheduler(transport)
        let ticket = scheduler.enqueue(Http2Frame(
            Http2FrameHeader(5u32, Http2FrameType.Data, Http2Flags(raw: 0u8), Http2StreamId(3u32)),
            [1u8, 2u8, 3u8, 4u8, 5u8]
        ))
        scheduler.close()

        @Expect(isSchedulerClosedState(scheduler.run()))
        @Expect(isWriteWritten(ticket.state))
        @Expect(transport.writeCalls > 1)
        let expected: Array<Byte> = [0, 0, 5, 0, 0, 0, 0, 0, 3, 1, 2, 3, 4, 5]
        @Expect(transport.bytes(), expected)
    }

    @TestCase
    func controlBurstIsBoundedAndDataStreamsRotateFairly(): Unit {
        let transport = RecordingSchedulerWriter()
        let scheduler = Http2WriteScheduler(
            transport,
            limits: Http2ConnectionLimits(maxPendingWrites: 32u32, maxPendingWriteBytes: 4096u64)
        )
        for (index in 0..20) { let _ = scheduler.enqueue(schedulerPing(UInt8(index))) }
        let _ = scheduler.enqueue(schedulerData(1u32, 101u8))
        let _ = scheduler.enqueue(schedulerData(1u32, 102u8))
        let _ = scheduler.enqueue(schedulerData(3u32, 103u8))
        let _ = scheduler.enqueue(schedulerData(3u32, 104u8))
        scheduler.close()
        let _ = scheduler.run()

        let frames = decodeScheduledFrames(transport.bytes())
        @Expect(frames.size, 24)
        @Expect(http2FrameTypeCode(frames[8].header.frameType), 0u8)
        @Expect(frames[8].header.streamId.value, 1u32)
        @Expect(http2FrameTypeCode(frames[17].header.frameType), 0u8)
        @Expect(frames[17].header.streamId.value, 3u32)
        @Expect(frames[22].header.streamId.value, 1u32)
        @Expect(frames[23].header.streamId.value, 3u32)
    }

    @TestCase
    func queueCountAndBytesAreHardAndCancellationReleasesCapacity(): Unit {
        let countScheduler = Http2WriteScheduler(
            RecordingSchedulerWriter(),
            limits: Http2ConnectionLimits(maxPendingWrites: 2u32, maxPendingWriteBytes: 1024u64)
        )
        let first = countScheduler.enqueue(schedulerData(1u32, 1u8))
        let second = countScheduler.enqueue(schedulerData(3u32, 2u8))
        expectWriteQueueFull({ => let _ = countScheduler.enqueue(schedulerData(5u32, 3u8)) })
        @Expect(first.cancel())
        @Expect(!first.cancel())
        let third = countScheduler.enqueue(schedulerData(5u32, 3u8))
        @Expect(isWriteCancelled(first.wait()))
        countScheduler.close()
        let _ = countScheduler.run()
        @Expect(isWriteWritten(second.wait()))
        @Expect(isWriteWritten(third.wait()))

        let byteScheduler = Http2WriteScheduler(
            RecordingSchedulerWriter(),
            limits: Http2ConnectionLimits(
                maxPendingWrites: 4u32, maxPendingWriteBytes: 10u64, reservedControlBytes: 0u64
            )
        )
        let _ = byteScheduler.enqueue(schedulerData(1u32, 1u8))
        expectWriteQueueFull({ => let _ = byteScheduler.enqueue(schedulerData(3u32, 2u8)) })
        @Expect(byteScheduler.pendingBytes, 10u64)
        @Expect(byteScheduler.maximumPendingWrites, 1)
        @Expect(byteScheduler.maximumPendingBytes, 10u64)
        byteScheduler.abort()
    }

    @TestCase
    func concurrentProducersStillUseExactlyOneWriter(): Unit {
        let transport = RecordingSchedulerWriter(maxChunk: 3)
        let scheduler = Http2WriteScheduler(
            transport,
            limits: Http2ConnectionLimits(maxPendingWrites: 128u32, maxPendingWriteBytes: 4096u64)
        )
        let tickets = ArrayList<Http2WriteTicket>()
        let ticketsGate = Monitor()
        let writerTask = spawnScoped { scheduler.run() }
        let producers = ArrayList<Future<Unit>>()
        for (producer in 0..8) {
            producers.add(spawn {
                for (index in 0..10) {
                    let streamId = UInt32((producer * 2) + 1)
                    let ticket = scheduler.enqueue(schedulerData(streamId, UInt8(index)))
                    synchronized(ticketsGate) { tickets.add(ticket) }
                }
            })
        }
        for (producer in producers) { producer.get(Duration.second) }
        scheduler.close()
        @Expect(isSchedulerClosedState(writerTask.await()))
        @Expect(tickets.size, 80)
        for (ticket in tickets) { @Expect(isWriteWritten(ticket.wait())) }
        @Expect(decodeScheduledFrames(transport.bytes()).size, 80)
        @Expect(transport.maximumConcurrentWrites, 1)

        var rejected = false
        try { let _ = scheduler.run() } catch (_: IllegalStateException) { rejected = true }
        @Expect(rejected)
    }

    @TestCase
    func abortInterruptsActiveWriteAndFailsEveryTicket(): Unit {
        let transport = BlockingSchedulerWriter()
        // A blocked transport write is interrupted by aborting the owned
        // terminal, exactly as a real stream resource does.
        let scheduler = Http2WriteScheduler(transport, terminal: Some(transport.terminal()))
        let active = scheduler.enqueue(schedulerData(1u32, 1u8))
        let queued = scheduler.enqueue(schedulerData(3u32, 2u8))
        let writerTask = spawnScoped { scheduler.run() }
        transport.waitUntilEntered()
        @Expect(!active.cancel())

        scheduler.abort()
        @Expect(isSchedulerFailedState(writerTask.await()))
        @Expect(isWriteFailed(active.wait()))
        @Expect(isWriteFailed(queued.wait()))
        @Expect(scheduler.pendingWrites, 0)
        @Expect(transport.abortCalls.load(), 1)
        expectSchedulerClosedToAdmission(scheduler)
    }

    @TestCase
    func transportFailureFansOutAndTicketWaitHonorsCancellation(): Unit {
        let transport = RecordingSchedulerWriter(failAtCall: 1)
        let scheduler = Http2WriteScheduler(transport)
        let first = scheduler.enqueue(schedulerData(1u32, 1u8))
        let second = scheduler.enqueue(schedulerData(3u32, 2u8))
        let third = scheduler.enqueue(schedulerPing(3u8))

        let source = CancellationSource()
        source.cancel()
        var waitCancelled = false
        try {
            let _ = second.wait(options: IOOptions(token: source.token))
        } catch (error: IOException) {
            if (error.kind == IOErrorKind.Cancelled) { waitCancelled = true }
        }
        @Expect(waitCancelled)
        @Expect(isWriteQueued(second.state))

        scheduler.close()
        @Expect(isSchedulerFailedState(scheduler.run()))
        @Expect(isWriteFailed(first.wait()))
        @Expect(isWriteFailed(second.wait()))
        @Expect(isWriteFailed(third.wait()))
        @Expect(scheduler.pendingWrites, 0)
        @Expect(scheduler.pendingBytes, 0u64)
    }

    @TestCase
    func reservedDataConsumesFlowOnlyWhenTheWriterClaimsIt(): Unit {
        let flow = Http2FlowController()
        let streamId = Http2StreamId(1u32)
        flow.openStream(streamId)
        let permit = flow.tryReserveSend(streamId, 3).getOrThrow()
        let scheduler = Http2WriteScheduler(RecordingSchedulerWriter())
        let frame = Http2Frame(
            Http2FrameHeader(3u32, Http2FrameType.Data, Http2Flags(), streamId),
            [1u8, 2u8, 3u8]
        )
        let ticket = scheduler.enqueueReservedData(frame, permit)

        @Expect(flow.snapshot(streamId).sendWindow, 65535)
        @Expect(flow.snapshot(streamId).reservedSendBytes, 3)
        scheduler.close()
        @Expect(isSchedulerClosedState(scheduler.run()))
        @Expect(isWriteWritten(ticket.wait()))
        @Expect(flow.snapshot(streamId).sendWindow, 65532)
        @Expect(flow.snapshot(streamId).reservedSendBytes, 0)
    }

    @TestCase
    func reservedDataClaimedByStartStillConsumesExactlyOnce(): Unit {
        // Upstream transferred a permit through the server body event type,
        // which belongs to the exchange layer; the scheduler-level invariant it
        // protected is that credit is untouched until the writer claims it.
        let flow = Http2FlowController()
        let streamId = Http2StreamId(1u32)
        flow.openStream(streamId)
        let permit = flow.tryReserveSend(streamId, 2).getOrThrow()
        let scheduler = Http2WriteScheduler(RecordingSchedulerWriter())
        let ticket = scheduler.enqueueReservedData(Http2Frame(
            Http2FrameHeader(2u32, Http2FrameType.Data, Http2Flags(), streamId), [7u8, 8u8]
        ), permit)
        @Expect(flow.snapshot(streamId).reservedSendBytes, 2)
        // Reservation holds connection credit without consuming it.
        @Expect(flow.sendConnectionAvailable, 65533)
        scheduler.close()
        @Expect(isSchedulerClosedState(scheduler.run()))
        @Expect(isWriteWritten(ticket.wait()))
        @Expect(flow.snapshot(streamId).sendWindow, 65533)
        @Expect(flow.sendConnectionAvailable, 65533)
        @Expect(flow.pendingPermitCount, 0)
    }

    @TestCase
    func cancellingQueuedReservedDataReturnsAllFlowCapacity(): Unit {
        let flow = Http2FlowController()
        let streamId = Http2StreamId(1u32)
        flow.openStream(streamId)
        let permit = flow.tryReserveSend(streamId, 4).getOrThrow()
        let scheduler = Http2WriteScheduler(RecordingSchedulerWriter())
        let ticket = scheduler.enqueueReservedData(Http2Frame(
            Http2FrameHeader(4u32, Http2FrameType.Data, Http2Flags(), streamId),
            [1u8, 2u8, 3u8, 4u8]
        ), permit)

        @Expect(ticket.cancel())
        @Expect(isWriteCancelled(ticket.wait()))
        @Expect(flow.snapshot(streamId).sendWindow, 65535)
        @Expect(flow.snapshot(streamId).reservedSendBytes, 0)
        @Expect(flow.pendingPermitCount, 0)
        scheduler.close()
        @Expect(isSchedulerClosedState(scheduler.run()))
    }

    @TestCase
    func admittedHeaderBatchSurvivesResetDuringPartialFirstWrite(): Unit {
        let transport = PausingPartialSchedulerWriter()
        let scheduler = Http2WriteScheduler(transport)
        let streamId = Http2StreamId(1u32)
        let tickets = scheduler.enqueueControlBatch([
            schedulerHeaderPart(streamId, false),
            schedulerContinuationPart(streamId)
        ])
        let writerTask = spawnScoped { scheduler.run() }
        try {
            transport.waitUntilPartialWrite()
            @Expect(scheduler.cancelStream(streamId), 0)
            @Expect(!tickets[1].cancel())
            let ping = scheduler.enqueue(schedulerPing(9u8))
            scheduler.close()
            transport.release()

            @Expect(isSchedulerClosedState(writerTask.await()))
            let frames = decodeScheduledFrames(transport.bytes())
            @Expect(frameCodes(frames), [1u8, 9u8, 6u8])
            @Expect(isWriteWritten(tickets[0].wait()))
            @Expect(isWriteWritten(tickets[1].wait()))
            @Expect(isWriteWritten(ping.wait()))
        } finally {
            transport.release()
            scheduler.abort()
        }
    }

    @TestCase
    func unstartedEncodedHeaderBatchIsIrrevocableAfterAdmission(): Unit {
        let transport = RecordingSchedulerWriter()
        let scheduler = Http2WriteScheduler(transport)
        let streamId = Http2StreamId(1u32)
        let tickets = scheduler.enqueueControlBatch([
            schedulerHeaderPart(streamId, false),
            schedulerContinuationPart(streamId)
        ])

        @Expect(scheduler.cancelStream(streamId), 0)
        @Expect(!tickets[0].cancel())
        scheduler.close()
        @Expect(isSchedulerClosedState(scheduler.run()))
        @Expect(frameCodes(decodeScheduledFrames(transport.bytes())), [1u8, 9u8])
    }

    @TestCase
    func largeHeaderBatchRemainsContiguousPastControlBurstLimit(): Unit {
        let transport = RecordingSchedulerWriter()
        let scheduler = Http2WriteScheduler(
            transport,
            limits: Http2ConnectionLimits(maxPendingWrites: 16u32, maxPendingWriteBytes: 4096u64)
        )
        let streamId = Http2StreamId(1u32)
        let parts = ArrayList<Http2Frame>()
        parts.add(schedulerHeaderPart(streamId, false))
        for (index in 0..9) {
            parts.add(schedulerContinuationPart(streamId, endHeaders: index == 8))
        }
        let _ = scheduler.enqueueControlBatch(parts.toArray())
        let _ = scheduler.enqueue(schedulerData(3u32, 7u8))
        scheduler.close()

        @Expect(isSchedulerClosedState(scheduler.run()))
        let frames = decodeScheduledFrames(transport.bytes())
        @Expect(frames.size, 11)
        for (index in 0..10) {
            @Expect(http2FrameTypeCode(frames[index].header.frameType),
                if (index == 0) { 1u8 } else { 9u8 })
        }
        @Expect(http2FrameTypeCode(frames[10].header.frameType), 0u8)
    }

    @TestCase
    func failedHeaderBatchAdmissionTerminatesScheduler(): Unit {
        let transport = RecordingSchedulerWriter()
        let terminal = CountingResource()
        let scheduler = Http2WriteScheduler(
            transport,
            limits: Http2ConnectionLimits(maxPendingWrites: 1u32, maxPendingWriteBytes: 1024u64),
            terminal: Some(terminal)
        )
        let queued = scheduler.enqueue(schedulerData(1u32, 1u8))
        expectWriteQueueFull({ =>
            let _ = scheduler.enqueueControlBatch([
                schedulerHeaderPart(Http2StreamId(3u32), false),
                schedulerContinuationPart(Http2StreamId(3u32))
            ])
        })

        @Expect(isSchedulerFailedState(scheduler.state))
        @Expect(isWriteFailed(queued.wait()))
        @Expect(terminal.abortCalls.load(), 1)
    }

    @TestCase
    func concurrentHeaderBatchesStayContiguousOnTheWire(): Unit {
        let transport = RecordingSchedulerWriter(maxChunk: 1)
        let scheduler = Http2WriteScheduler(
            transport, limits: Http2ConnectionLimits(maxPendingWrites: 64u32, maxPendingWriteBytes: 4096u64)
        )
        let writerTask = spawnScoped { scheduler.run() }
        let producers = ArrayList<Future<Unit>>()
        for (index in 0..16) {
            let streamId = Http2StreamId(UInt32(index * 2 + 1))
            producers.add(spawn {
                let _ = scheduler.enqueueControlBatch([
                    schedulerHeaderPart(streamId, false),
                    schedulerContinuationPart(streamId)
                ])
            })
        }
        for (producer in producers) { producer.get(Duration.second) }
        scheduler.close()
        @Expect(isSchedulerClosedState(writerTask.await()))

        let frames = decodeScheduledFrames(transport.bytes())
        @Expect(frames.size, 32)
        for (index in 0..16) {
            let first = frames[index * 2]
            let second = frames[index * 2 + 1]
            @Expect(http2FrameTypeCode(first.header.frameType), 1u8)
            @Expect(http2FrameTypeCode(second.header.frameType), 9u8)
            @Expect(first.header.streamId.value, second.header.streamId.value)
        }
    }

    @TestCase
    func retainedDataBytesBoundTheQueuePerStream(): Unit {
        // Upstream charged an aggregate host budget with a reserved control
        // reserve. Here the scheduler owns the same distinction directly:
        // ordinary control frames cannot consume the reserved tail, cleanup
        // frames can, and DATA bytes are attributed per stream.
        let limits = Http2ConnectionLimits(
            maxPendingWrites: 8u32, maxPendingWriteBytes: 64u64,
            reservedControlBytes: 20u64, maxRetainedDataBytes: 1024u64
        )
        let scheduler = Http2WriteScheduler(RecordingSchedulerWriter(), limits: limits)
        let data = scheduler.enqueue(schedulerData(1u32, 1u8))
        @Expect(scheduler.pendingBytes, 10u64)
        @Expect(scheduler.retainedBufferBytes, 10u64)
        @Expect(scheduler.retainedBytesFor(Http2StreamId(1u32)), 10u64)
        // DATA is capped at total minus the reserved tail (64 - 20 = 44).
        expectWriteQueueFull({ => let _ = scheduler.enqueue(Http2Frame(
            Http2FrameHeader(35u32, Http2FrameType.Data, Http2Flags(), Http2StreamId(3u32)),
            Array<Byte>(35, repeat: 2u8)
        )) })
        let control = scheduler.enqueue(schedulerPing(3u8))
        @Expect(scheduler.pendingBytes, 27u64)
        @Expect(data.cancel())
        @Expect(scheduler.retainedBufferBytes, 0u64)
        scheduler.close()
        @Expect(isSchedulerClosedState(scheduler.run()))
        @Expect(isWriteCancelled(data.wait()))
        @Expect(isWriteWritten(control.wait()))
        @Expect(scheduler.retainedBufferBytes, 0u64)

        // A blocked write keeps its stream attribution until the writer really
        // finishes, and capacity is visible again only after that.
        let slowTransport = BlockingSchedulerWriter()
        let slowScheduler = Http2WriteScheduler(
            slowTransport, limits: limits, terminal: Some(slowTransport.terminal())
        )
        let active = slowScheduler.enqueue(schedulerData(1u32, 4u8))
        let writerTask = spawnScoped { slowScheduler.run() }
        slowTransport.waitUntilEntered()
        @Expect(slowScheduler.retainedBufferBytes, 10u64)
        slowScheduler.abort()
        @Expect(isSchedulerFailedState(writerTask.await()))
        @Expect(isWriteFailed(active.wait()))
        @Expect(slowScheduler.retainedBufferBytes, 0u64)
    }

    @TestCase
    func dataBuffersAreAttributedToTheirStreamOwner(): Unit {
        let limits = Http2ConnectionLimits(
            maxPendingWrites: 8u32, maxPendingWriteBytes: 64u64,
            reservedControlBytes: 7u64, maxRetainedDataBytes: 1024u64
        )
        let scheduler = Http2WriteScheduler(RecordingSchedulerWriter(), limits: limits)
        let data = scheduler.enqueue(schedulerData(1u32, 1u8))
        let control = scheduler.enqueue(schedulerPing(2u8))
        @Expect(scheduler.retainedBytesFor(Http2StreamId(1u32)), 10u64)
        @Expect(scheduler.retainedBytesFor(Http2StreamId(3u32)), 0u64)
        @Expect(scheduler.retainedBufferBytes, 10u64)
        @Expect(data.cancel())
        @Expect(scheduler.retainedBytesFor(Http2StreamId(1u32)), 0u64)
        @Expect(control.cancel())
        @Expect(scheduler.retainedBufferBytes, 0u64)
        scheduler.close()
        @Expect(isSchedulerClosedState(scheduler.run()))
    }

    @TestCase
    func cleanupFrameIsWritableAfterDataFillsTheBudget(): Unit {
        // DATA may not consume the reserved tail, so a full DATA backlog still
        // leaves room for the RST_STREAM that releases it.
        let limits = Http2ConnectionLimits(
            maxPendingWrites: 12u32, maxPendingWriteBytes: 60u64,
            reservedControlBytes: 20u64, maxRetainedDataBytes: 1024u64
        )
        let scheduler = Http2WriteScheduler(RecordingSchedulerWriter(), limits: limits)
        // Ordinary DATA stops at total minus reserve (60 - 20 = 40).
        for (stream in 0..4) {
            let _ = scheduler.enqueue(schedulerData(UInt32(stream * 2 + 1), 1u8))
        }
        @Expect(scheduler.pendingBytes, 40u64)
        expectWriteQueueFull({ => let _ = scheduler.enqueue(schedulerData(11u32, 1u8)) })

        // Control and cleanup frames may use the reserve.
        let cleanup = scheduler.enqueue(
            encodeHttp2RstStream(Http2StreamId(1u32), Http2ErrorCode.Cancel)
        )
        @Expect(scheduler.pendingBytes, 53u64)
        expectWriteQueueFull({ => let _ = scheduler.enqueue(schedulerPing(9u8)) })
        @Expect(scheduler.pendingBytes, 53u64)

        @Expect(cleanup.cancel())
        @Expect(scheduler.pendingBytes, 40u64)
        scheduler.close()
        @Expect(isSchedulerClosedState(scheduler.run()))
    }

    @TestCase
    func successIsPublishedOnlyAfterTheQueueSlotIsReturned(): Unit {
        let transport = RecordingSchedulerWriter()
        let scheduler = Http2WriteScheduler(
            transport, limits: Http2ConnectionLimits(maxPendingWrites: 1u32, maxPendingWriteBytes: 64u64)
        )
        let first = scheduler.enqueue(schedulerData(1u32, 1u8))
        let writerTask = spawnScoped { scheduler.run() }
        let observed = first.wait()
        @Expect(isWriteWritten(observed))
        // The observing caller must not find the single slot still Busy.
        let second = scheduler.enqueue(schedulerData(3u32, 2u8))
        scheduler.close()
        @Expect(isSchedulerClosedState(writerTask.await()))
        @Expect(isWriteWritten(second.wait()))
    }

    @TestCase
    func fatalTransportFailureClosesTheTerminalExactlyOnce(): Unit {
        let transport = RecordingSchedulerWriter(failAtCall: 1)
        let terminal = CountingResource()
        let scheduler = Http2WriteScheduler(transport, terminal: Some(terminal))
        let first = scheduler.enqueue(schedulerData(1u32, 1u8))
        let _ = scheduler.enqueue(schedulerData(3u32, 2u8))
        scheduler.close()
        @Expect(isSchedulerFailedState(scheduler.run()))
        @Expect(isWriteFailed(first.wait()))
        @Expect(terminal.abortCalls.load(), 1)
        // A failed scheduler never reaches the graceful-close path, so the
        // terminal is aborted exactly once and never closed.
        var refusedClose = false
        try { let _ = scheduler.finishTransport() }
        catch (_: IllegalStateException) { refusedClose = true }
        @Expect(refusedClose)
        @Expect(terminal.closeCalls, 0)
    }
}

// ---- fixtures ------------------------------------------------------------

@When[test]
private class RecordingSchedulerWriter <: DirectWriter {
    private let maxChunk: Int64
    private let failAtCall: Int64
    private let gate = Monitor()
    private let output = ArrayList<Byte>()
    private var activeWrites: Int64 = 0
    private var maxActiveWrites: Int64 = 0
    private var calls: Int64 = 0
    public let abortCalls = AtomicInt64(0)
    public let closeCalls = AtomicInt64(0)
    public let clockValue: Clock = SystemClock()

    init(maxChunk!: Int64 = 16384, failAtCall!: Int64 = 0) {
        this.maxChunk = maxChunk
        this.failAtCall = failAtCall
    }

    public prop clock: Clock { get() { clockValue } }
    public prop writeCalls: Int64 { get() { synchronized(gate) { calls } } }
    public prop maximumConcurrentWrites: Int64 {
        get() { synchronized(gate) { maxActiveWrites } }
    }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        let _ = options
        synchronized(gate) {
            calls += 1
            activeWrites += 1
            maxActiveWrites = max(maxActiveWrites, activeWrites)
        }
        try {
            let call = synchronized(gate) { calls }
            if (failAtCall > 0 && call >= failAtCall) {
                throw IOException(IOErrorKind.BrokenPipe, "scripted HTTP/2 write failure")
            }
            let count = min(maxChunk, source.size)
            synchronized(gate) {
                for (index in 0..count) { output.add(source[index]) }
            }
            count
        } finally {
            synchronized(gate) { activeWrites -= 1 }
        }
    }

    func bytes(): Array<Byte> { synchronized(gate) { output.toArray() } }
}

@When[test]
private class BlockingSchedulerWriter <: DirectWriter {
    private let gate = Monitor()
    private var entered = false
    private var released = false
    private var abortRequested = false
    public let abortCalls = AtomicInt64(0)
    public let clockValue: Clock = SystemClock()

    public prop clock: Clock { get() { clockValue } }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        let _ = source
        let refused = synchronized(gate) {
            entered = true
            gate.notifyAll()
            while (!released && !options.token.isCancellationRequested) { gate.wait() }
            abortRequested
        }
        if (refused) {
            throw IOException(IOErrorKind.Cancelled, "scripted blocked write interrupted")
        }
        throw IOException(IOErrorKind.Faulted, "scripted blocked write released without abort")
    }

    func waitUntilEntered(): Unit {
        let deadline = SystemClock().now() + Duration.second * 5
        synchronized(gate) {
            while (!entered) {
                let left = deadline - SystemClock().now()
                if (left <= Duration.Zero) {
                    throw IllegalStateException("HTTP/2 writer did not enter transport")
                }
                let _ = gate.wait(timeout: left)
            }
        }
    }

    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }

    /** The terminal a real stream would expose: abort interrupts the write. */
    func terminal(): DirectResource { BlockingWriterTerminal(this) }

    func abortTransport(): Unit {
        synchronized(gate) {
            abortRequested = true
            released = true
            gate.notifyAll()
        }
        let _ = abortCalls.fetchAdd(1)
    }
}

@When[test]
private class PausingPartialSchedulerWriter <: DirectWriter {
    private let gate = Monitor()
    private let output = ArrayList<Byte>()
    private var calls: Int64 = 0
    private var partialWritten = false
    private var released = false
    public let clockValue: Clock = SystemClock()

    public prop clock: Clock { get() { clockValue } }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        synchronized(gate) {
            calls++
            if (calls == 1) {
                output.add(source[0])
                partialWritten = true
                gate.notifyAll()
                return 1
            }
            while (!released) {
                let _ = options.token
                gate.wait()
            }
            for (index in 0..source.size) { output.add(source[index]) }
            source.size
        }
    }

    func waitUntilPartialWrite(): Unit {
        let deadline = SystemClock().now() + Duration.second * 5
        synchronized(gate) {
            while (!partialWritten) {
                let left = deadline - SystemClock().now()
                if (left <= Duration.Zero) {
                    throw IllegalStateException("HTTP/2 writer did not make a partial batch write")
                }
                let _ = gate.wait(timeout: left)
            }
        }
    }

    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
    func bytes(): Array<Byte> { synchronized(gate) { output.toArray() } }
}

@When[test]
private class BlockingWriterTerminal <: DirectResource {
    private let writer: BlockingSchedulerWriter
    private let gate = Monitor()
    private var closed = false
    public let clockValue: Clock = SystemClock()

    init(writer: BlockingSchedulerWriter) { this.writer = writer }

    public prop clock: Clock { get() { clockValue } }

    public func close(options!: IOOptions): Unit {
        let _ = options
        synchronized(gate) { closed = true }
        writer.abortTransport()
    }

    public func abort(): Unit { writer.abortTransport() }
    public func isClosed(): Bool { synchronized(gate) { closed } }
}

@When[test]
private class CountingResource <: DirectResource {
    public let abortCalls = AtomicInt64(0)
    public var closeCalls: Int64 = 0
    private let gate = Monitor()
    public let clockValue: Clock = SystemClock()

    public prop clock: Clock { get() { clockValue } }

    public func close(options!: IOOptions): Unit {
        let _ = options
        synchronized(gate) { closeCalls += 1 }
    }

    public func abort(): Unit { let _ = abortCalls.fetchAdd(1) }
    public func isClosed(): Bool { synchronized(gate) { closeCalls > 0 } }
}

@When[test]
private class SchedulerRetirementProbe <: DirectResource {
    let failure = IOException(IOErrorKind.Busy, "injected terminal refusal", transferred: 0)
    let closeCalls = AtomicInt64(0)
    let abortCalls = AtomicInt64(0)
    private let refuseOnce: Bool
    private let gate = Monitor()
    private var closed = false
    private var entered = false
    private let time = SystemClock()
    private var holdClose: Bool
    init(refuseOnce!: Bool = false, holdClose!: Bool = false) {
        this.refuseOnce = refuseOnce
        this.holdClose = holdClose
    }
    public prop clock: Clock { get() { time } }
    func awaitClose(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }
    func releaseClose(): Unit { synchronized(gate) { holdClose = false; gate.notifyAll() } }
    public func isClosed(): Bool { synchronized(gate) { closed } }
    public func close(options!: IOOptions): Unit {
        synchronized(gate) {
            closeCalls.fetchAdd(1)
            entered = true
            gate.notifyAll()
            while (!closed || holdClose) { gate.wait() }
        }
        throw failure
    }
    public func abort(): Unit {
        synchronized(gate) {
            let prior = abortCalls.fetchAdd(1)
            if (refuseOnce && prior == 0) { throw failure }
            closed = true
            gate.notifyAll()
        }
    }
}

@When[test]
private class SchedulerReentryProbe <: DirectResource {
    private let gate = Monitor()
    private let time = SystemClock()
    private var inClose = false
    private var inAbort = false
    private var leftClose = false
    var reenter: () -> Unit = { => () }
    public prop clock: Clock { get() { time } }
    public func isClosed(): Bool { synchronized(gate) { leftClose } }
    func awaitClose(): Unit { synchronized(gate) { while (!inClose) { gate.wait() } } }
    public func close(options!: IOOptions = IOOptions()): Unit {
        synchronized(gate) {
            inClose = true
            gate.notifyAll()
            while (!inAbort) { gate.wait() }
        }
        try { reenter() } finally { synchronized(gate) { leftClose = true; gate.notifyAll() } }
    }
    public func abort(): Unit {
        synchronized(gate) {
            inAbort = true
            gate.notifyAll()
            while (!leftClose) { gate.wait() }
        }
    }
}

@When[test]
private func schedulerHeaderPart(streamId: Http2StreamId, endHeaders: Bool): Http2Frame {
    Http2Frame(
        Http2FrameHeader(
            1u32, Http2FrameType.Headers,
            Http2Flags(raw: if (endHeaders) { 0x04u8 } else { 0u8 }), streamId
        ),
        [0x82u8]
    )
}

@When[test]
private func schedulerContinuationPart(
    streamId: Http2StreamId,
    endHeaders!: Bool = true
): Http2Frame {
    Http2Frame(
        Http2FrameHeader(
            1u32, Http2FrameType.Continuation,
            Http2Flags(raw: if (endHeaders) { 0x04u8 } else { 0u8 }), streamId
        ),
        [0x84u8]
    )
}

@When[test]
private func schedulerData(streamId: UInt32, marker: Byte): Http2Frame {
    Http2Frame(
        Http2FrameHeader(1u32, Http2FrameType.Data, Http2Flags(), Http2StreamId(streamId)),
        [marker]
    )
}

@When[test]
private func schedulerPing(marker: Byte): Http2Frame {
    Http2Frame(
        Http2FrameHeader(8u32, Http2FrameType.Ping, Http2Flags(), Http2StreamId(0u32)),
        Array<Byte>(8, repeat: marker)
    )
}

@When[test]
private func decodeScheduledFrames(bytes: Array<Byte>): Array<Http2Frame> {
    let parser = Http2FrameParser()
    let frames = parser.feed(bytes)
    @Expect(!parser.hasIncompleteFrame())
    frames
}

@When[test]
private func frameCodes(frames: Array<Http2Frame>): Array<Byte> {
    let output = Array<Byte>(frames.size, repeat: 0u8)
    for (index in 0..frames.size) {
        output[index] = http2FrameTypeCode(frames[index].header.frameType)
    }
    output
}

@When[test]
private func expectWriteQueueFull(action: () -> Unit): Unit {
    var rejected = false
    try { action() } catch (_: Http2WriteQueueFullException) { rejected = true }
    @Expect(rejected)
}

@When[test]
private func expectSchedulerClosedToAdmission(scheduler: Http2WriteScheduler): Unit {
    var rejected = false
    try { let _ = scheduler.enqueue(schedulerPing(0u8)) }
    catch (_: IllegalStateException) { rejected = true }
    @Expect(rejected)
}

@When[test]
private func isWriteQueued(value: Http2WriteState): Bool {
    match (value) { case Http2WriteState.Queued => true; case _ => false }
}

@When[test]
private func isWriteWritten(value: Http2WriteState): Bool {
    match (value) { case Http2WriteState.Written => true; case _ => false }
}

@When[test]
private func isWriteCancelled(value: Http2WriteState): Bool {
    match (value) { case Http2WriteState.Cancelled => true; case _ => false }
}

@When[test]
private func isWriteFailed(value: Http2WriteState): Bool {
    match (value) { case Http2WriteState.Failed => true; case _ => false }
}

@When[test]
private func isSchedulerClosedState(value: Http2WriteSchedulerState): Bool {
    match (value) { case Http2WriteSchedulerState.Closed => true; case _ => false }
}

@When[test]
private func isSchedulerFailedState(value: Http2WriteSchedulerState): Bool {
    match (value) { case Http2WriteSchedulerState.Failed => true; case _ => false }
}
