package oros.http

@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{DirectPipeReader, DirectPipeWriter, DirectResource, IOErrorKind, IOException, IOOptions, pipeDirectOnClock}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class UnpublishedOpening <: HttpConnectionAssembly & DirectResource & HttpPhysicalRetirementEvidence {
    let beforeRetiring = IOException(IOErrorKind.Busy, 0, nativeStatus: 16)
    let afterRetiring = IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
    private let reader: DirectPipeReader
    private let writer: DirectPipeWriter
    private let reportAfterRetiring: Bool
    var aborts = 0
    var dials = 0

    init(reportAfterRetiring: Bool) {
        this.reportAfterRetiring = reportAfterRetiring
        let (input, output) = pipeDirectOnClock(4, SystemClock())
        reader = input
        writer = output
    }
    public prop clock: Clock { get() { reader.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        dials++
        HttpDuplex(reader, writer, this)
    }
    public func close(options!: IOOptions): Unit {
        try { reader.close(options: options) } finally { writer.close(options: options) }
    }
    public func isClosed(): Bool { reader.isClosed() && writer.isClosed() }
    public func physicalRetirementConfirmed(): Bool { isClosed() }
    public func abort(): Unit {
        aborts++
        if (aborts == 1) { throw beforeRetiring }
        try { reader.abort() } finally { writer.abort() }
        if (reportAfterRetiring) { throw afterRetiring }
    }
}

@When[test]
@Test
func checkoutCancellationKeepsTheOriginalOwnerUntilItsTerminalIsConfirmed(): Unit {
    spawnScoped {
        for (reportAfterRetiring in [false, true]) {
            let wire = UnpublishedOpening(reportAfterRetiring)
            let client = HttpClient(HttpRoute(wire))
            let stop = CancellationSource()
            client.testPoolBoundary { boundary => if (boundary == "checkout") { stop.cancel() } }
            let stopped = @AssertThrows[IOException](client.request("http://example.test/never",
                Http1ClientRequest(HttpMethod("GET")), options: IOOptions(token: stop.token)))
            @Expect(stopped.kind == IOErrorKind.Cancelled && stopped.transferred == 0)
            let generation = client.retireGeneration(HttpPoolRetirementMode.Graceful)
            @Expect(!generation.isRetired && wire.aborts == 1 && !wire.isClosed())
            if (reportAfterRetiring) {
                let failure = @AssertThrows[IOException](client.close())
                @Expect(refEq(failure, wire.afterRetiring))
                @Expect(refEq(@AssertThrows[IOException](client.close()), failure))
            } else {
                client.close()
                client.close()
            }
            @Expect(generation.isRetired && wire.aborts == 2 && wire.dials == 1 && wire.isClosed())
        }
    }.await()
}
