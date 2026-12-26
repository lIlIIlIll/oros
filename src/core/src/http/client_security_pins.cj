package oros.http

import oros.io.{IOErrorKind, IOException}
import std.deriving.Derive
import std.sync.Monitor

@Derive[Equatable]
enum HttpClientSecurityPinState { | Reserved | Active | Returned }

/** Pin arbitration for a prepared client security profile. A provider still
 * owns its credential and live connection uses. No caller-supplied code runs
 * under this authority; pool configuration can arbitrate without entering
 * the provider's profile lock. */
public class HttpClientSecurityPins {
    private static let MaximumPins: Int64 = 65536
    private let gate = Monitor()
    private var prepared: Int64 = 0
    private var active: Int64 = 0
    private var sealed = false

    public init() {}

    /** Retain a prospective generation without authorizing a TLS attempt. */
    public func reserve(): HttpClientSecurityPin {
        let pin = HttpClientSecurityPin(this)
        synchronized(gate) {
            if (sealed) { throw IllegalStateException("the HTTP security profile is sealed") }
            if (prepared + active == MaximumPins) { throw IOException(IOErrorKind.Busy, 0) }
            prepared++
        }
        pin
    }

    /** Refuse new pins, promotions and factory claims. Idempotent. */
    public func seal(): Unit { synchronized(gate) { sealed = true } }

    /** Stable once true. The provider must also join its actual uses before
     * clearing the credential; this is not an engine or transport receipt. */
    public func retirementReady(): Bool { synchronized(gate) { sealed && prepared == 0 && active == 0 } }

    func activate(pin: HttpClientSecurityPin): Unit {
        synchronized(gate) {
            if (sealed || pin.state != HttpClientSecurityPinState.Reserved) {
                throw IllegalStateException("the HTTP security pin cannot activate")
            }
            prepared--
            active++
            pin.state = HttpClientSecurityPinState.Active
        }
    }

    func requireActive(pin: HttpClientSecurityPin): Unit {
        synchronized(gate) {
            if (sealed || pin.state != HttpClientSecurityPinState.Active) {
                throw IllegalStateException("the HTTP security pin does not authorize a connection")
            }
        }
    }

    func returned(pin: HttpClientSecurityPin): Bool {
        synchronized(gate) { pin.state == HttpClientSecurityPinState.Returned }
    }

    func giveBack(pin: HttpClientSecurityPin): Unit {
        synchronized(gate) {
            match (pin.state) {
                case HttpClientSecurityPinState.Returned => return
                case HttpClientSecurityPinState.Reserved => prepared--
                case HttpClientSecurityPinState.Active =>
                    active--
                    if (active == 0) { sealed = true }
            }
            pin.state = HttpClientSecurityPinState.Returned
        }
    }
}

/** One pin issued by a prepared client security profile. Reserving then
 * returning a pin without activation does not seal the profile. The last
 * active pin returning does permanently seal it. */
public class HttpClientSecurityPin {
    private let owner: HttpClientSecurityPins
    var state = HttpClientSecurityPinState.Reserved // guarded by owner

    init(owner: HttpClientSecurityPins) { this.owner = owner }

    public prop isReturned: Bool { get() { owner.returned(this) } }

    /** Promote once; fails with IllegalStateException if no longer eligible. */
    public func activate(): Unit { owner.activate(this) }

    /** Throws IllegalStateException for a provisional, returned or sealed pin. */
    public func requireActive(): Unit { owner.requireActive(this) }

    /** Idempotently return the reservation or the committed generation pin. */
    public func release(): Unit { owner.giveBack(this) }
}
