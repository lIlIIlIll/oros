package oros.http

import oros.concurrent.CancellationToken
import oros.io.IOOptions
import oros.net.{NetworkObserver, NetworkTimeoutPolicy, Resolver, TcpConnector, TcpDialer, TcpDialRetirement, TcpRacePolicy}
import oros.time.Clock

/*
 * Cleartext assembly over an injected dialer and an optional injected resolver.
 * `oros.net` owns address policy; this adapter only turns a validated origin
 * into endpoints and one owned duplex. Numeric hosts never reach the resolver.
 */
public class HttpCleartextAssembly <: HttpConnectionAssembly {
    private let connector: TcpConnector

    public init(connector: TcpConnector) { this.connector = connector }

    public init(dialer: TcpDialer, resolver!: Option<Resolver> = None, race!: ?TcpRacePolicy = None) {
        this(dialer, NetworkTimeoutPolicy(), resolver: resolver, race: race)
    }

    public init(dialer: TcpDialer, timeouts: NetworkTimeoutPolicy, resolver!: Option<Resolver> = None,
        observer!: ?NetworkObserver = None, race!: ?TcpRacePolicy = None) {
        this(TcpConnector(dialer, resolver: resolver, timeouts: timeouts, observer: observer, race: race))
    }

    public prop clock: Clock {
        get() { connector.clock }
    }

    func replacingResolver(resolver: Resolver): HttpCleartextAssembly {
        if (!refEq(clock.now().domain, resolver.clock.now().domain)) {
            throw IllegalArgumentException("HTTP route resolver belongs to another clock domain")
        }
        HttpCleartextAssembly(connector.withResolver(resolver))
    }

    func guardDial(stop: CancellationToken): HttpCleartextAssembly {
        HttpCleartextAssembly(connector.withDialCancellation(stop))
    }

    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        openWire(origin, options, None)
    }

    func openWire(origin: HttpOrigin, options: IOOptions, retirement: ?TcpDialRetirement): HttpDuplex {
        match (origin.scheme) {
            case HttpScheme.Https => throw HttpAssemblyException(
                HttpAssemblyErrorCode.SecureRouteUnavailable,
                "https cannot be assembled by the cleartext adapter")
            case HttpScheme.Http => ()
        }
        let port = UInt16(origin.port)
        let connection = if (let Some(witness) <- retirement) {
            connector.connect(origin.endpointHost, port, witness, options: options)
        } else { connector.connect(origin.endpointHost, port, options: options) }
        HttpDuplex.of(connection.views.direct)
    }
}
