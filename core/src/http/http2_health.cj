/* Caller-driven RFC 9113 PING tracking. This state owns no timer, socket,
 * queue or thread. Adapted from Wirestack's H2 health state machine. */
package oros.http

import std.deriving.Derive
import std.sync.Monitor
import oros.http.h2.{Http2Frame, encodeHttp2Ping, http2FrameTypeCode}
import oros.time.{Clock, MonotonicInstant}

public class Http2HealthPolicy {
    public let idleTimeout: Duration
    public let pingTimeout: Duration

    public init(idleTimeout!: Duration = 30 * Duration.second, pingTimeout!: Duration = 10 * Duration.second) {
        if (idleTimeout <= Duration.Zero || pingTimeout <= Duration.Zero) {
            throw IllegalArgumentException("HTTP/2 health budgets must be positive")
        }
        this.idleTimeout = idleTimeout
        this.pingTimeout = pingTimeout
    }
}

@Derive[Equatable, ToString]
public enum Http2HealthState {
    | Healthy
    | ProbePending
    | Unhealthy
    | Closed
}

public struct Http2HealthPoll {
    public let state: Http2HealthState
    public let probe: ?Http2WriteTicket
    public let nextCheck: ?MonotonicInstant

    init(state: Http2HealthState, probe: ?Http2WriteTicket, nextCheck: ?MonotonicInstant) {
        this.state = state
        this.probe = probe
        this.nextCheck = nextCheck
    }
}

class Http2HealthWatch {
    private let gate = Monitor()
    private let clock: Clock
    private let policy: Http2HealthPolicy
    private var current = Http2HealthState.Healthy
    private var due: MonotonicInstant
    private var payload: ?Array<Byte> = None
    private var sequence: UInt64 = 0u64

    init(clock: Clock, policy: Http2HealthPolicy) {
        this.clock = clock
        this.policy = policy
        due = clock.now() + policy.idleTimeout
    }

    func usable(): Bool {
        synchronized(gate) { current == Http2HealthState.Healthy || current == Http2HealthState.ProbePending }
    }

    func outbound(): Unit {
        synchronized(gate) {
            if (current == Http2HealthState.Healthy) { due = clock.now() + policy.idleTimeout }
        }
    }

    func inbound(frame: Http2Frame): Bool {
        synchronized(gate) {
            if (current == Http2HealthState.Healthy) {
                due = clock.now() + policy.idleTimeout
            } else if (current == Http2HealthState.ProbePending && http2FrameTypeCode(frame.header.frameType) == 6u8 &&
                frame.header.flags.isAck() && frame.payload == payload.getOrThrow()) {
                // Late or unsolicited ACKs cannot make an expired probe healthy.
                let now = clock.now()
                let expired = now >= due
                if (expired) { current = Http2HealthState.Unhealthy }
                else { current = Http2HealthState.Healthy; due = now + policy.idleTimeout }
                payload = None
                return expired
            }
            false
        }
    }

    func poll(writer: Http2WriteScheduler): Http2HealthPoll {
        synchronized(gate) {
            match (current) {
                case Http2HealthState.Closed | Http2HealthState.Unhealthy => return Http2HealthPoll(current, None, None)
                case _ => ()
            }
            let now = clock.now()
            if (now < due) { return Http2HealthPoll(current, None, Some(due)) }
            if (current == Http2HealthState.ProbePending) {
                current = Http2HealthState.Unhealthy
                payload = None
                return Http2HealthPoll(current, None, None)
            }
            // The high bit is reserved for cancelled Push-parent fences.
            let next = if (sequence == 0x7fffffffffffffffu64) { 1u64 } else { sequence + 1u64 }
            let bytes = Array<Byte>(8, { index => UInt8((next >> (56 - 8 * index)) & 0xffu64) })
            let ticket = writer.enqueue(encodeHttp2Ping(bytes))
            sequence = next
            current = Http2HealthState.ProbePending
            due = now + policy.pingTimeout
            payload = Some(bytes)
            Http2HealthPoll(current, Some(ticket), Some(due))
        }
    }

    func close(): Unit {
        synchronized(gate) { current = Http2HealthState.Closed; payload = None }
    }
}
