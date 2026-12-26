/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/flow_control_test.cj, under Apache-2.0. Modified for
 * Oros: final package `oros.http.h2`; the blocking-reservation, cancellation
 * deadline and least-recently-served waiter cases are removed together with
 * the waiting machinery they tested. Every non-blocking credit, scope,
 * overflow and cleanup assertion is preserved; `streamCleanupCancelsPermits`
 * and `settingsShrinkPausesReservedData` are rewritten to the non-blocking
 * permit API rather than silently dropped.
 */
internal package oros.http.h2

@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class Http2FlowControllerTest {
    @TestCase
    func windowUpdateCodecIgnoresReservedBitAndRejectsZeroByScope(): Unit {
        let stream = encodeHttp2WindowUpdate(Http2StreamId(1u32), 123456u32)
        @Expect(decodeHttp2WindowUpdate(stream), 123456u32)
        let reserved = flowFrame(Http2StreamId(1u32), [0x80, 0, 0, 1])
        @Expect(decodeHttp2WindowUpdate(reserved), 1u32)
        expectFlowProtocol(Http2ErrorCode.ProtocolError, true, { =>
            let _ = decodeHttp2WindowUpdate(flowFrame(Http2StreamId(0u32), [0, 0, 0, 0]))
        })
        expectFlowProtocol(Http2ErrorCode.ProtocolError, false, { =>
            let _ = decodeHttp2WindowUpdate(flowFrame(Http2StreamId(3u32), [0, 0, 0, 0]))
        })
    }

    @TestCase
    func reservationsRespectConnectionStreamAndPeerFrameCredit(): Unit {
        let flow = Http2FlowController()
        flow.applyPeerSettings(flowUpdate(20000u32, maxFrameSize: 16384u32))
        let id = Http2StreamId(1u32)
        flow.openStream(id)

        let first = flow.tryReserveSend(id, 20000).getOrThrow()
        @Expect(first.amount, 16384)
        @Expect(isPermitReservedTest(first.state))
        @Expect(flow.sendConnectionAvailable, 49151)
        @Expect(first.beginSend())
        @Expect(isPermitSendingTest(first.state))
        @Expect(flow.snapshot(id).sendWindow, 3616)
        @Expect(flow.pendingPermitCount, 0)
        @Expect(!first.cancel())

        flow.receiveWindowUpdate(encodeHttp2WindowUpdate(id, 7u32))
        let second = flow.tryReserveSend(id, 4).getOrThrow()
        @Expect(second.amount, 4)
        @Expect(second.cancel())
        @Expect(!second.cancel())
        @Expect(flow.snapshot(id).sendWindow, 3623)
    }

    @TestCase
    func settingsShrinkPausesReservedDataUntilCreditReturns(): Unit {
        let flow = Http2FlowController()
        flow.applyPeerSettings(flowUpdate(1u32))
        let id = Http2StreamId(1u32)
        flow.openStream(id)
        let permit = flow.tryReserveSend(id, 1).getOrThrow()
        flow.applyPeerSettings(flowUpdate(0u32))
        @Expect(flow.snapshot(id).sendWindow, 0)
        @Expect(flow.snapshot(id).reservedSendBytes, 1)
        // A paused permit neither sends nor loses its reservation.
        @Expect(!permit.beginSend())
        @Expect(isPermitReservedTest(permit.state))
        @Expect(flow.flowControlStalls, 1)
        @Expect(permit.cancel())
        @Expect(flow.pendingPermitCount, 0)
        @Expect(flow.snapshot(id).reservedSendBytes, 0)
    }

    @TestCase
    func concurrentTryReserveNeverOvercommitsOneStream(): Unit {
        let flow = Http2FlowController(limits: Http2Limits(maxConcurrentStreams: 16u32))
        flow.applyPeerSettings(flowUpdate(100u32))
        let id = Http2StreamId(1u32)
        flow.openStream(id)
        let admitted = AtomicInt64(0)
        let bytes = AtomicInt64(0)
        let tasks = ArrayList<Future<Unit>>()
        for (_ in 0..64) {
            tasks.add(spawn {
                if (let Some(permit) <- flow.tryReserveSend(id, 10)) {
                    let _ = admitted.fetchAdd(1)
                    let _ = bytes.fetchAdd(permit.amount)
                }
            })
        }
        for (task in tasks) { task.get(Duration.second) }
        @Expect(admitted.load(), 10)
        @Expect(bytes.load(), 100)
        @Expect(flow.snapshot(id).reservedSendBytes, 100)
        @Expect(flow.sendConnectionAvailable, 65435)
    }

    @TestCase
    func localGrowthDoesNotIncreaseConnectionCreditOrDoubleOnAck(): Unit {
        let flow = Http2FlowController(limits: Http2Limits(initialWindowSize: 70000u32))
        let id = Http2StreamId(1u32)
        flow.openStream(id)
        flow.receiveData(id, 65535)
        @Expect(flow.snapshot(id).receiveWindow, 4465)
        flow.updateLocalInitialWindowSize(70000u32)
        @Expect(flow.snapshot(id).receiveWindow, 4465)
        expectFlowProtocol(Http2ErrorCode.FlowControlError, true, { => flow.receiveData(id, 1) })
        @Expect(flow.receiveConnectionAvailable == 0 && flow.bufferedReceiveBytes == 65535)
    }

    @TestCase
    func zeroLocalWindowAcceptsOnlyEmptyDataWhileOverdrawn(): Unit {
        let flow = Http2FlowController(limits: Http2Limits(initialWindowSize: 0u32))
        let id = Http2StreamId(1u32)
        flow.openStream(id)
        flow.receiveData(id, 2)
        flow.updateLocalInitialWindowSize(0u32)
        flow.receiveData(id, 0)
        @Expect(flow.snapshot(id).receiveWindow, -2)
        expectFlowProtocol(Http2ErrorCode.FlowControlError, false, { => flow.receiveData(id, 1) })
        let updates = flow.consumeReceived(id, 2)
        @Expect(updates.size == 1 && decodeHttp2WindowUpdate(updates[0]) == 2u32)
        @Expect(flow.snapshot(id).receiveWindow, 0)
        expectFlowProtocol(Http2ErrorCode.FlowControlError, false, { => flow.receiveData(id, 1) })
    }

    @TestCase
    func receiveCreditReturnsOnlyAfterApplicationConsumption(): Unit {
        let flow = Http2FlowController()
        flow.updateLocalInitialWindowSize(4u32)
        let id = Http2StreamId(2u32)
        flow.openStream(id)
        flow.receiveData(id, 4)
        @Expect(flow.snapshot(id).receiveWindow, 0)
        @Expect(flow.snapshot(id).bufferedReceiveBytes, 4)
        @Expect(flow.bufferedReceiveBytes, 4)

        let updates = flow.consumeReceived(id, 3)
        @Expect(updates.size, 1)
        @Expect(updates[0].header.streamId.value, 2u32)
        @Expect(decodeHttp2WindowUpdate(updates[0]), 3u32)
        @Expect(flow.snapshot(id).receiveWindow, 3)
        @Expect(flow.snapshot(id).bufferedReceiveBytes, 1)
        expectFlowProtocol(Http2ErrorCode.FlowControlError, false, { => flow.receiveData(id, 4) })
        @Expect(flow.consumeReceived(id, 1).isEmpty())
        expectIllegalArgumentFlow({ => let _ = flow.consumeReceived(id, 1) })
        let closeUpdates = flow.closeStream(id)
        @Expect(closeUpdates.size, 1)
        @Expect(closeUpdates[0].header.streamId.value, 0u32)
        @Expect(decodeHttp2WindowUpdate(closeUpdates[0]), 4u32)
    }

    @TestCase
    func smallReceiveReadsCoalesceWindowUpdates(): Unit {
        let flow = Http2FlowController()
        let id = Http2StreamId(2u32)
        flow.openStream(id)
        flow.receiveData(id, 32768)
        var updateCount: Int64 = 0
        for (_ in 0..128) { updateCount += flow.consumeReceived(id, 256).size }
        @Expect(updateCount, 2)
        @Expect(flow.snapshot(id).bufferedReceiveBytes, 0)
        @Expect(flow.snapshot(id).receiveWindow, 65535)
        @Expect(flow.receiveConnectionAvailable, 65535)
    }

    @TestCase
    func stalledConnectionCreditFlushesOnceWithoutChangingSmallReadCoalescing(): Unit {
        let flow = Http2FlowController()
        let id = Http2StreamId(2u32)
        flow.openStream(id)
        flow.receiveData(id, 65535)
        @Expect(flow.receiveConnectionAvailable, 0)
        @Expect(flow.consumeReceived(id, 4096).isEmpty())

        let updates = flow.flushStalledConnectionReceiveCredit()
        @Expect(updates.size, 1)
        @Expect(updates[0].header.streamId.value, 0u32)
        @Expect(decodeHttp2WindowUpdate(updates[0]), 4096u32)
        @Expect(flow.receiveConnectionAvailable, 4096)
        @Expect(flow.flushStalledConnectionReceiveCredit().isEmpty())
        flow.close()
        @Expect(flow.flushStalledConnectionReceiveCredit().isEmpty())
    }

    @TestCase
    func connectionSendWindowIsSharedAcrossStreams(): Unit {
        let flow = Http2FlowController()
        let first = Http2StreamId(1u32)
        let second = Http2StreamId(3u32)
        flow.openStream(first)
        flow.openStream(second)
        for (_ in 0..3) { @Expect(flow.tryReserveSend(first, 16384).getOrThrow().beginSend()) }
        @Expect(flow.tryReserveSend(first, 16383).getOrThrow().beginSend())
        @Expect(flow.sendConnectionAvailable, 0)
        @Expect(flow.tryReserveSend(second, 1).isNone())
        flow.receiveWindowUpdate(encodeHttp2WindowUpdate(Http2StreamId(0u32), 1u32))
        let permit = flow.tryReserveSend(second, 1).getOrThrow()
        @Expect(permit.beginSend())
        @Expect(flow.sendConnectionAvailable, 0)
    }

    @TestCase
    func connectionAndStreamWindowViolationsHaveCorrectScope(): Unit {
        let connection = Http2FlowController()
        let first = Http2StreamId(1u32)
        let second = Http2StreamId(3u32)
        connection.openStream(first)
        connection.openStream(second)
        for (_ in 0..3) { connection.receiveData(first, 16384) }
        connection.receiveData(first, 16383)
        expectFlowProtocol(Http2ErrorCode.FlowControlError, true, {
            => connection.receiveData(second, 1)
        })

        let stream = Http2FlowController()
        stream.updateLocalInitialWindowSize(2u32)
        stream.openStream(first)
        expectFlowProtocol(Http2ErrorCode.FlowControlError, false, {
            => stream.receiveData(first, 3)
        })
    }

    @TestCase
    func settingsAndWindowOverflowFailAtomically(): Unit {
        let connection = Http2FlowController()
        connection.receiveWindowUpdate(
            encodeHttp2WindowUpdate(Http2StreamId(0u32), UInt32(2147483647 - 65535))
        )
        expectFlowProtocol(Http2ErrorCode.FlowControlError, true, { =>
            connection.receiveWindowUpdate(encodeHttp2WindowUpdate(Http2StreamId(0u32), 1u32))
        })

        let streams = Http2FlowController()
        let first = Http2StreamId(1u32)
        let second = Http2StreamId(3u32)
        streams.openStream(first)
        streams.openStream(second)
        streams.receiveWindowUpdate(encodeHttp2WindowUpdate(first, UInt32(2147483647 - 65535)))
        let before = streams.snapshot(first).sendWindow
        expectFlowProtocol(Http2ErrorCode.FlowControlError, true, { =>
            streams.applyPeerSettings(flowUpdate(65536u32))
        })
        @Expect(streams.snapshot(first).sendWindow, before)
        @Expect(streams.snapshot(second).sendWindow, 65535)
    }

    @TestCase
    func streamCleanupCancelsPermitsAndRestoresOnlyConnectionReceiveCredit(): Unit {
        let flow = Http2FlowController()
        let id = Http2StreamId(1u32)
        flow.openStream(id)
        flow.receiveData(id, 10)
        let permit = flow.tryReserveSend(id, 5).getOrThrow()
        let updates = flow.closeStream(id)
        @Expect(updates.size, 1)
        @Expect(updates[0].header.streamId.value, 0u32)
        @Expect(decodeHttp2WindowUpdate(updates[0]), 10u32)
        @Expect(flow.activeStreamCount, 0)
        @Expect(flow.pendingPermitCount, 0)
        @Expect(flow.bufferedReceiveBytes, 0)
        @Expect(isPermitCancelledTest(permit.state))
        @Expect(!permit.beginSend())
        @Expect(flow.closeStream(id).isEmpty())
        flow.close()
        flow.close()
        expectIllegalFlow({ => flow.openStream(Http2StreamId(3u32)) })
    }

    @TestCase
    func dataAccountingUsesTheEntireFramePayload(): Unit {
        let frame = Http2Frame(
            Http2FrameHeader(5u32, Http2FrameType.Data, Http2Flags(raw: 0x08u8), Http2StreamId(1u32)),
            [2, 7, 8, 0, 0]
        )
        @Expect(http2DataFlowControlledBytes(frame), 5)
        expectIllegalArgumentFlow({ =>
            let _ = http2DataFlowControlledBytes(encodeHttp2WindowUpdate(
                Http2StreamId(0u32), 1u32
            ))
        })
    }

    @TestCase
    func reservedPermitCapacityIsBoundedByConcurrentStreams(): Unit {
        let flow = Http2FlowController(
            limits: Http2Limits(maxConcurrentStreams: 1u32), maximumStreams: 4u32
        )
        let first = Http2StreamId(1u32)
        let second = Http2StreamId(3u32)
        flow.openStream(first)
        flow.openStream(second)
        let permit = flow.tryReserveSend(first, 4).getOrThrow()
        // One outstanding permit is the configured bound; the next is refused
        // without blocking and without changing accounting.
        @Expect(flow.tryReserveSend(second, 4).isNone())
        @Expect(flow.pendingPermitCount, 1)
        @Expect(permit.cancel())
        @Expect(flow.tryReserveSend(second, 4).isSome())
    }
}

private func flowUpdate(initialWindow: UInt32, maxFrameSize!: UInt32 = 16384u32): Http2SettingsUpdate {
    Http2SettingsUpdate(
        Http2SettingsSnapshot(4096u32, true, 100u32, initialWindow, maxFrameSize, 65536u32),
        0,
        http2SettingsAck()
    )
}

private func flowFrame(streamId: Http2StreamId, payload: Array<Byte>): Http2Frame {
    Http2Frame(
        Http2FrameHeader(4u32, Http2FrameType.WindowUpdate, Http2Flags(), streamId), payload
    )
}

private func expectFlowProtocol(code: Http2ErrorCode, connection: Bool, action: () -> Unit): Unit {
    var matched = false
    try { action() } catch (error: Http2ProtocolException) {
        matched = http2ErrorCodeToWire(error.code) == http2ErrorCodeToWire(code) &&
            isConnectionFlowScope(error.scope) == connection
    }
    @Expect(matched)
}

private func expectIllegalFlow(action: () -> Unit): Unit {
    var matched = false
    try { action() } catch (_: IllegalStateException) { matched = true }
    @Expect(matched)
}

private func expectIllegalArgumentFlow(action: () -> Unit): Unit {
    var matched = false
    try { action() } catch (_: IllegalArgumentException) { matched = true }
    @Expect(matched)
}

private func isConnectionFlowScope(value: Http2ErrorScope): Bool {
    match (value) { case Http2ErrorScope.Connection => true; case _ => false }
}

private func isPermitReservedTest(value: Http2SendPermitState): Bool {
    match (value) { case Http2SendPermitState.Reserved => true; case _ => false }
}

private func isPermitSendingTest(value: Http2SendPermitState): Bool {
    match (value) { case Http2SendPermitState.Sending => true; case _ => false }
}

private func isPermitCancelledTest(value: Http2SendPermitState): Bool {
    match (value) { case Http2SendPermitState.Cancelled => true; case _ => false }
}
