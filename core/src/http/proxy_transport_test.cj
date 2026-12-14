package oros.http

@When[test]
import oros.io.IOOptions
@When[test]
import oros.net.{TcpConnection, TcpConnector, TcpDialer}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ProxyRouteProbe <: TcpDialer {
    private let time = ManualClock()
    var dials: Int64 = 0
    public prop clock: Clock { get() { time } }
    public func connect(_: IPSocketAddress, options!: IOOptions): TcpConnection {
        dials++
        throw IllegalStateException("invalid route attempted a dial")
    }
}

@When[test]
@Test
func separateProxyTransportRejectsAnAbsentProxyAndForeignClockBeforeDial(): Unit {
    let direct = ProxyRouteProbe()
    let proxy = ProxyRouteProbe()
    let directTransport = HttpCleartextAssembly(TcpConnector(direct))
    let proxyTransport = HttpCleartextAssembly(TcpConnector(proxy))
    let config = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8080))
    let _ = @AssertThrows[IllegalArgumentException](HttpRoute(directTransport, proxyTransport: Some(proxyTransport)))
    let _ = @AssertThrows[IllegalArgumentException](HttpRoute(directTransport, proxy: Some(config),
        proxyTransport: Some(proxyTransport)))
    @Expect(direct.dials, 0)
    @Expect(proxy.dials, 0)
}
