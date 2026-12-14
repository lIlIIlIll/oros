package oros_sync_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{DirectWriter, IOOptions, pipeDirectOnClock}
import oros.net.{BoundedNetworkEventSink, NetworkEvent, NetworkEventExporter, NetworkEventKind,
    NetworkEventOutcome, NetworkEventSinkConfig}
import oros.time.SystemClock

private class DirectEventExporter <: NetworkEventExporter {
    private let writer: DirectWriter

    init(writer: DirectWriter) { this.writer = writer }

    public func export(events: Array<NetworkEvent>, options: IOOptions): Unit {
        require(events.size == 1, "unexpected export batch size")
        match (events[0].requestId) {
            case Some(1) => throw IllegalStateException("PRIVATE-EXPORTER-FAILURE-DETAIL")
            case Some(2) => require(writer.write(ByteView("ok"), options: options) == 2, "export short write")
            case _ => throw IllegalStateException("unexpected exported observation")
        }
    }
}

func verifyNetworkExport(): Int64 {
    let clock = SystemClock()
    let (reader, writer) = pipeDirectOnClock(2, clock)
    let sink = BoundedNetworkEventSink(DirectEventExporter(writer),
        config: NetworkEventSinkConfig(capacity: 2, batchSize: 1))
    try {
        for (id in 1..3) {
            sink.emit(NetworkEvent(NetworkEventKind.RequestStarted, NetworkEventOutcome.Started, requestId: Some(id)))
        }
        require(sink.flush(), "worker failed to export its Direct pipe batch")
        let sample = sink.detailedSnapshot()
        require(sample.exportFaults == 1 && sample.exportFaultDroppedEvents == 1 && sample.exportedEvents == 1,
            "exporter fault was lost, repeated or counted as delivered")
        let bytes = Array<Byte>(2, repeat: 0)
        let read = spawnScoped { reader.read(bytes, options: IOOptions().withTimeout(Duration.second, clock)) }.await()
        require(read == 2 && String.fromUtf8(bytes) == "ok", "worker lost real Direct bytes")
    } finally {
        require(sink.close(), "export tasks were not joined")
        spawnScoped { writer.close() }.await()
    }
    let terminal = sink.detailedSnapshot()
    require(!terminal.workerRunning && !terminal.dispatcherRunning && terminal.cancellationCompleted,
        "closed sink still owns tasks")
    println("PASS pure bounded export: scoped Direct I/O, retained event order, no retry, joined close")
    0
}
