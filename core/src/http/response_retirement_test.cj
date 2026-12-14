package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.io.{DirectByteQueue, DirectBytesReader, DirectResource, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.testmacro.*

@When[test]
private class HeldResponseTerminal <: DirectResource {
    private let gate = Monitor()
    private var released = false
    var claims: Int64 = 0
    public prop clock: Clock { get() { SystemClock() } }
    public func close(options!: IOOptions): Unit { abort() }
    public func abort(): Unit {
        synchronized(gate) { claims++; gate.notifyAll(); while (!released) { gate.wait() } }
    }
    public func isClosed(): Bool { synchronized(gate) { released } }
    func holdUntilClaimed(): Unit { synchronized(gate) { while (claims == 0) { gate.wait() } } }
    func resume(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

@When[test]
@Test
func joiningResponseReleaseCanExpireWithoutRetiringThePhysicalOwner(): Unit {
    let terminal = HeldResponseTerminal()
    let source = DirectBytesReader(ByteView("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\na"))
    let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/"),
        HttpDuplex(source, DirectByteQueue(), terminal), ownership: Http1ConnectionOwnership.Owned)
    let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
    let owner = spawnScoped { response.close() }
    try {
        terminal.holdUntilClaimed()
        let failure = @AssertThrows[IOException](response.close(options: IOOptions(deadline: Some(response.clock.now() + Duration.millisecond * 30))))
        @Expect(failure.kind, IOErrorKind.TimedOut)
        @Expect(failure.transferred, 0)
        @Expect(!response.isClosed())
    } finally { terminal.resume(); owner.await() }
    response.close()
    @Expect(response.isClosed())
    @Expect(terminal.claims, 1)
}
