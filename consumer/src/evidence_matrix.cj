package oros_consumer

import oros.io.*
import oros_linux.*
import std.time.MonoTime

foreign {
    func ol_m25_arm(key: Int64): Unit
    func ol_m25_withheld(): Int32
}

func monitorWithheldRecord(a: FileViews, b: FileViews, engine: LinuxEngine, op: Operation<Int64>,
    dst: Array<Byte>, scopeReturned: Latch, shutdownReturned: Latch): Unit {
    nmSettle("M25", "trusted record interception", { => unsafe { ol_m25_withheld() } == 1 })
    nmSettle("M25", "unrelated close through the same dispatcher", { => b.direct.isClosed() })
    let block = engine.metric(LinuxEngineMetric.BlockBytes)
    let (credits, bytes) = assertWithheld(a, engine, op, dst, scopeReturned, shutdownReturned, block)
    qualificationLogLine("[host-matrix] M25 watchdog-ready peer-closed=true operation=pending scope=waiting shutdown=waiting " +
        "native-acks=1 retained-native-bytes=${block + dst.size} host-credits=${credits} host-bytes=${bytes} not-destroyable")
    let start = MonoTime.now()
    var observedInterval = false
    // The original record is never replayed. Only the external watchdog ends the child.
    while (true) {
        sleep(Duration.millisecond * 10)
        assertWithheld(a, engine, op, dst, scopeReturned, shutdownReturned, block)
        if (!observedInterval && MonoTime.now() - start >= Duration.second) {
            observedInterval = true
            qualificationLogLine("[host-matrix] M25 remained-pending-after-ready")
        }
    }
}

private func assertWithheld(a: FileViews, engine: LinuxEngine, op: Operation<Int64>, dst: Array<Byte>,
    scopeReturned: Latch, shutdownReturned: Latch, block: Int64): (Int64, Int64) {
    require(!op.isCompleted && !a.direct.isClosed() && !scopeReturned.isOpen() &&
        !shutdownReturned.isOpen() && !hostStoppedForQualification() && dst[0] == 0x58,
        "missing record nevertheless completed, closed, returned from scope, or copied data")
    require(engine.metric(LinuxEngineMetric.BufferBytes) == dst.size &&
        engine.metric(LinuxEngineMetric.RequestBytes) == block &&
        engine.metric(LinuxEngineMetric.Outstanding) == 1 && engine.metric(LinuxEngineMetric.Acknowledged) == 1 &&
        engine.metric(LinuxEngineMetric.Completed) == 2 && engine.metric(LinuxEngineMetric.PendingDone) == 0 &&
        engine.counter(LinuxEngineEvent.SubmittedClose) == 1,
        "missing record retired native ownership or blocked unrelated work")
    require(engine.metric(LinuxEngineMetric.Stopping) == 0 && engine.metric(LinuxEngineMetric.Joined) == 0,
        "missing record allowed native teardown")
    let (credits, bytes) = hostLedgerForQualification()
    require(credits == 1 && bytes == 2048, "missing record gave back host credit or bytes")
    (credits, bytes)
}
