/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport/network_error_test.cj. A classified cause has no
 * replay authority outside the attempt and caller policy that observed it. */
package oros.http

import oros.bytes.ByteView
import oros.io.{DirectMemoryStream, DirectReader, DirectResource, IOErrorKind, IOOptions}
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase, SocketEndpoint, SocketEndpointEvidence}
import oros.time.Clock
import std.net.IPSocketAddress
import std.unittest.*
import std.unittest.testmacro.*

private class RefusedOpening <: HttpConnectionAssembly & DirectReader & DirectResource {
    let destination = IPSocketAddress("127.0.0.1", 443)
    let failure: NetworkIOException
    let output = DirectMemoryStream()
    private let reply = DirectMemoryStream.fromBytes(ByteView("HTTP/1.1 204 No Content\r\n\r\n"))
    private let failDuringRead: Bool
    var opens = 0
    var releases = 0
    public func close(options!: IOOptions): Unit { releases++ }
    public func abort(): Unit { releases++ }
    public func isClosed(): Bool { releases > 0 }

    init(failDuringRead: Bool) {
        this.failDuringRead = failDuringRead
        let coordinates = SocketEndpointEvidence(attemptedRemote: Some(SocketEndpoint.Internet(destination)))
        failure = NetworkIOException((NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused), IOErrorKind.Other,
            0, Some(coordinates), nativeStatus: 111)
    }

    public prop clock: Clock { get() { output.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        opens++
        if (!failDuringRead && opens == 1) { throw failure }
        HttpDuplex(this, output, this)
    }
    public func read(buffer: Array<Byte>, options!: IOOptions): Int64 {
        if (failDuringRead) { throw failure }
        reply.read(buffer, options: options)
    }
}

private func deniedReplay(method: String, policy: ?HttpRetryPolicy, afterWrite: Bool): Unit {
    let route = RefusedOpening(afterWrite)
    let client = HttpClient(HttpRoute(route))
    try {
        let request = Http1ClientRequest(HttpMethod(method))
        let failure = @AssertThrows[NetworkIOException](client.request("http://127.0.0.1:443/", request, retry: policy))
        @Expect(refEq(failure, route.failure) && route.opens == 1)
        @Expect(route.releases, if (afterWrite) { 1i64 } else { 0i64 })
        @Expect(match ((failure.phase, failure.code)) { case (TcpConnect, ConnectRefused) => true; case _ => false })
        @Expect(failure.kind == IOErrorKind.Other && failure.transferred == 0 && failure.nativeStatus == 111)
        @Expect(failure.toString(), "NetworkIOException: I/O status -5, transferred 0, native status 111")
        @Expect(match (failure.endpoints.getOrThrow().attemptedRemote) {
            case Some(SocketEndpoint.Internet(peer)) => peer == route.destination
            case _ => false
        })
        let expected = if (afterWrite) { "GET / HTTP/1.1\r\nHost: 127.0.0.1:443\r\n\r\n" } else { "" }
        @Expect(route.output.toArray(), expected.toArray())
    } finally { client.close() }
}

@Test
func refusedOpenNeedsCallerPermissionAndCannotReclassifyACommittedHead(): Unit {
    let retry = Some(HttpRetryPolicy(maximumAttempts: 2))
    deniedReplay("GET", None, false)
    deniedReplay("POST", retry, false)
    deniedReplay("GET", retry, true)
    let route = RefusedOpening(false)
    let client = HttpClient(HttpRoute(route))
    try {
        let response = client.request("http://127.0.0.1:443/", Http1ClientRequest(HttpMethod("GET")), retry: retry)
        @Expect(response.head.status == 204 && route.opens == 2)
        @Expect(route.output.toArray(), "GET / HTTP/1.1\r\nHost: 127.0.0.1:443\r\n\r\n".toArray())
        response.close()
    } finally { client.close() }
}
