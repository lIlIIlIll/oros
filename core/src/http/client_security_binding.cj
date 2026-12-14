package oros.http

import oros.io.IOOptions
import std.deriving.Derive
import std.sync.Monitor

/** The protocol role fixed by offline preparation, before any socket opens. */
@Derive[Equatable]
public enum HttpClientSecurityRole { | Http1 | Http2 | Adaptive }

/** Authority for one physical opening. A TLS provider calls `requireOpen`
 * immediately before its actual engine factory, not before entering setup
 * code or from the wake notification. */
public class HttpClientSecurityStart {
    private let authority: HttpConfigurationFence

    init(authority: HttpConfigurationFence) { this.authority = authority }

    public func requireOpen(): Unit { authority.requireOpen() }
}

/** One provisional provider pin and its role-bound authentication procedure.
 * The procedure takes only a supplied wire; the HTTP pool owns acquisition.
 * Providers create this binding after offline validation. An application
 * either submits it once to a matching HTTP pool or discards it. A refused
 * publication releases the reservation without retiring the source profile. */
public class HttpClientSecurityBinding {
    public let role: HttpClientSecurityRole
    public let contextVersion: UInt64
    private let pin: HttpClientSecurityPin
    private let release: () -> Unit
    private let authenticate: (HttpOrigin, HttpDuplex, HttpClientSecurityStart, (() -> Unit) -> Unit, IOOptions) ->
        HttpAuthenticatedSelection
    private let gate = Monitor()
    private var available = true

    public init(role: HttpClientSecurityRole, contextVersion: UInt64, pin: HttpClientSecurityPin,
        release: () -> Unit, authenticate: (HttpOrigin, HttpDuplex, HttpClientSecurityStart, (() -> Unit) -> Unit,
            IOOptions) -> HttpAuthenticatedSelection) {
        this.role = role
        this.contextVersion = contextVersion
        this.pin = pin
        this.release = release
        this.authenticate = authenticate
    }

    /** Returns an unused reservation; it cannot release a pool's active pin. */
    public func discard(): Unit { if (take()) { release() } }

    func claim(): Unit {
        if (!take()) { throw IllegalStateException("The prepared TLS binding has already been used") }
    }

    private func take(): Bool {
        synchronized(gate) {
            if (!available) { return false }
            available = false
            true
        }
    }

    func activate(): Unit { pin.activate() }
    func retire(): Unit { release() }

    func onWire(origin: HttpOrigin, wire: HttpDuplex, retirement: HttpAssemblyRetirement, authority: HttpConfigurationFence,
        options: IOOptions): HttpAuthenticatedSelection {
        authenticate(origin, wire, HttpClientSecurityStart(authority), retirement.trackSecurity, options)
    }
}
