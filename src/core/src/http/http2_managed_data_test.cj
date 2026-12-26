package oros.http

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func receivedDataSpendsRouteOriginAndHostBoundsAndRecyclesRows(): Unit {
    let limits = Http2OutboundLimits(dataBytes: 16u64, dataBytesPerOwner: 8u64, maximumOwners: 3,
        managedData: Some(Http2ManagedDataLimits(receiveBytes: 10u64, bytesPerRoute: 4u64, bytesPerOrigin: 6u64)))
    let ledger = Http2OutboundLedger(limits)
    let direct = Http2OutboundOwner("alpha.test", 443, true)
    let proxy = Http2OutboundOwner("alpha.test", 443, true, proxy: Some("edge.test:3128"))
    let other = Http2OutboundOwner("beta.test", 443, true)
    let next = Http2OutboundOwner("next.test", 443, true)

    let first = ledger.tryReceive(direct, 4u64).getOrThrow()
    @Expect(ledger.tryReceive(direct, 1u64).isNone())
    let second = ledger.tryReceive(proxy, 2u64).getOrThrow()
    @Expect(ledger.tryReceive(proxy, 1u64).isNone())
    let third = ledger.tryReceive(other, 4u64).getOrThrow()
    @Expect(ledger.tryReceive(next, 1u64).isNone())
    @Expect(!ledger.tryChargeData(next, 1u64))
    second.release()
    second.release()
    let fourth = ledger.tryReceive(next, 2u64).getOrThrow()
    @Expect(ledger.tryReceive(next, 1u64).isNone())
    fourth.release()
    third.release()
    first.release()
    let recoveredDirect = ledger.tryReceive(direct, 4u64).getOrThrow()
    let recoveredProxy = ledger.tryReceive(proxy, 2u64).getOrThrow()
    let recoveredOther = ledger.tryReceive(other, 4u64).getOrThrow()
    recoveredOther.release()
    recoveredProxy.release()
    recoveredDirect.release()
}

@When[test]
@Test
func originalReceiveAndSendChargesCompeteInBothDirectionsButNotAgainstControl(): Unit {
    let limits = Http2OutboundLimits(dataBytes: 50u64, ordinaryControlBytes: 17u64, dataBytesPerOwner: 16u64,
        managedData: Some(Http2ManagedDataLimits(receiveBytes: 20u64, bytesPerRoute: 12u64, bytesPerOrigin: 14u64)))
    let ledger = Http2OutboundLedger(limits)
    let direct = Http2OutboundOwner("alpha.test", 443, true)
    let proxy = Http2OutboundOwner("alpha.test", 443, true, proxy: Some("edge.test:3128"))
    let other = Http2OutboundOwner("beta.test", 443, true)

    @Expect(ledger.tryChargeData(direct, 10u64))
    @Expect(ledger.tryReceive(direct, 3u64).isNone())
    @Expect(ledger.tryReceive(proxy, 5u64).isNone())
    let received = ledger.tryReceive(proxy, 4u64).getOrThrow()
    @Expect(!ledger.tryChargeData(proxy, 1u64))
    @Expect(ledger.tryChargeControl(17u64))
    let sibling = ledger.tryReceive(other, 12u64).getOrThrow()
    ledger.returnData(direct, 10u64)
    @Expect(!ledger.tryChargeData(proxy, 9u64))
    @Expect(ledger.tryChargeData(proxy, 8u64))
    received.release()
    @Expect(ledger.tryChargeData(direct, 6u64))
    ledger.returnData(direct, 6u64)
    ledger.returnData(proxy, 8u64)
    ledger.returnControl(17u64)
    sibling.release()
}
