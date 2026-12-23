/* DNS client policy, error and result types adapted from Wirestack d496a242,
 * src/net/dns_client.cj (Apache-2.0). */
package oros.net

import oros.io.{IOErrorKind, IOException}
import oros.time.MonotonicInstant
import std.collection.ArrayList
import std.net.{IPAddress, IPSocketAddress}

/* Maximum message bytes the client will send or accept. */
private const DnsClientMaximumMessage: Int64 = 65535
/* Port every nameserver is contacted on. */
private const DnsClientServerPort: UInt16 = 53

/*
 * Source of unpredictable 16-bit DNS transaction identifiers.
 *
 * `oros.net` is platform-neutral and therefore has no default: a caller that
 * links it without a provider cannot perform a query, which is the intended
 * requirement rather than a hidden `/dev/urandom` dependency. The Linux
 * platform package supplies a `/dev/urandom` implementation; a test may supply
 * a deterministic sequence because it never talks to a real nameserver.
 */
public interface DnsTransactionIds {
    func next(): UInt16
}

/* Why a DNS operation failed, distinct from the I/O class it maps to. */
public enum DnsResolveReason {
    | NameNotFound
    | NoData
    | TemporaryFailure
    | InvalidName
    | Cancelled
    | TimedOut
    | Closed
    | SystemFailure
}

/*
 * One DNS failure. A cache hit, local validation or stop before a wire attempt
 * has no peer. Once an exchange starts, transport failure (including local
 * cancellation during that exchange) retains the attempted nameserver.
 */
public class DnsError <: IOException {
    public let reason: DnsResolveReason
    public let nameserver: ?IPSocketAddress
    /** Bound UDP address (possibly wildcard) or connected TCP local endpoint
     * for this failed transport attempt only. Never inferred from a prior attempt. */
    public let localAddress: ?IPSocketAddress
    private let cachedValue: Bool
    // Only set when the DNS layer actually observed this deadline expire.
    let expiredDeadline: ?MonotonicInstant

    internal init(reason: DnsResolveReason, message: String, nameserver!: ?IPSocketAddress = None<IPSocketAddress>,
        cached!: Bool = false, causes!: Array<Exception> = [], expiredDeadline!: ?MonotonicInstant = None) {
        super(dnsReasonKind(reason), message, causes: causes)
        this.reason = reason
        this.nameserver = nameserver
        this.cachedValue = cached
        this.expiredDeadline = expiredDeadline
        localAddress = None
    }

    internal init(reason: DnsResolveReason, server: IPSocketAddress, local: ?IPSocketAddress,
        cause: IOException, expired: ?MonotonicInstant) {
        super(dnsReasonKind(reason), "DNS transport failed before a valid response was received", causes: [cause])
        this.reason = reason
        nameserver = Some(server)
        localAddress = local
        cachedValue = false
        expiredDeadline = expired
    }

    /* True only for an answer served from the negative cache. */
    public prop servedFromCache: Bool { get() { cachedValue } }
}

/* One retained answer: positive addresses or a negative kind. */
internal enum DnsCacheValue {
    | Positive(Array<IPAddress>, String)
    | Negative(DnsResolveReason)
}

internal class DnsCacheEntry {
    let generation: Int64
    let name: String
    let typeCode: Int64
    /* Name-wide NXDOMAIN entries ignore the record type. */
    let nameWide: Bool
    let value: DnsCacheValue
    let expiresAt: MonotonicInstant
    let aliases: Array<String>

    init(generation: Int64, name: String, typeCode: Int64, nameWide: Bool,
        value: DnsCacheValue, expiresAt: MonotonicInstant, aliases!: Array<String> = []) {
        this.generation = generation
        this.name = name
        this.typeCode = typeCode
        this.nameWide = nameWide
        this.value = value
        this.expiresAt = expiresAt
        this.aliases = aliases
    }
}

/* Immutable client policy; construction validates every bound. */
public struct DnsClientConfig {
    /* Up to eight nameservers with nonzero numeric ports, in attempt order. */
    private let servers: Array<IPSocketAddress>
    public prop nameservers: Array<IPSocketAddress> { get() { servers.clone() } }
    internal prop count: Int64 { get() { servers.size } }
    internal func serverAt(index: Int64): IPSocketAddress { servers[index] }
    /* Search/ndots snapshot used for candidate generation and cache identity. */
    public let namePolicy: DnsNamePolicy
    /* Total budget of one logical lookup, including retries and both families. */
    public let queryTimeout: Duration
    /* Passes over the nameserver list, one through four. */
    public let attempts: Int64
    /* Positive and negative cache entries; zero disables caching. */
    public let cacheCapacity: Int64
    /* Upper bound applied to every retained TTL. */
    public let maximumCacheTtl: Duration
    /* Parser bound for one response; also the UDP receive buffer size. */
    public let maximumMessageBytes: Int64

    public init(nameservers!: Array<IPSocketAddress> = Array<IPSocketAddress>(),
        namePolicy!: DnsNamePolicy = DnsNamePolicy(),
        queryTimeout!: Duration = 5 * Duration.second,
        attempts!: Int64 = 2,
        cacheCapacity!: Int64 = 256,
        maximumCacheTtl!: Duration = 300 * Duration.second,
        maximumMessageBytes!: Int64 = DnsClientMaximumMessage) {
        if (nameservers.size > 8 || queryTimeout <= Duration.Zero || queryTimeout > 300 * Duration.second ||
            attempts < 1 || attempts > 4 || cacheCapacity < 0 || cacheCapacity > 4096 ||
            maximumCacheTtl < Duration.Zero || maximumCacheTtl > 86400 * Duration.second ||
            maximumMessageBytes < 512 || maximumMessageBytes > DnsClientMaximumMessage) {
            throw IllegalArgumentException("DNS client settings exceed their bounds")
        }
        this.servers = Array<IPSocketAddress>(nameservers.size, { index =>
            let server = nameservers[index]
            if (server.port == 0) { throw IllegalArgumentException("DNS server port must be nonzero") }
            // Preserve ordering and retries; use the same scope identity as DNS policy.
            let address = canonicalDnsPolicyAddress(server.address)
            if (address == server.address) { server } else { IPSocketAddress(address, server.port) }
        })
        this.namePolicy = namePolicy
        this.queryTimeout = queryTimeout
        this.attempts = attempts
        this.cacheCapacity = cacheCapacity
        this.maximumCacheTtl = maximumCacheTtl
        this.maximumMessageBytes = maximumMessageBytes
    }

    /*
     * Reads bounded nameservers from a trusted local resolv.conf. Missing,
     * unreadable, nonregular, oversized or non-UTF-8 files yield no nameserver,
     * and an invalid entry is skipped rather than invented.
     */
    public static func fromResolvConf(path!: String = "/etc/resolv.conf",
        namePolicy!: DnsNamePolicy = DnsNamePolicy.fromResolvConf(path: path)): DnsClientConfig {
        checkDnsPolicyPath(path, "resolv.conf")
        let servers = ArrayList<IPSocketAddress>()
        for (line in readDnsPolicyText(path).split("\n")) {
            let fields = splitDnsPolicyFields(line)
            if (fields.isEmpty() || fields[0] != "nameserver" || fields.size < 2) { continue }
            if (servers.size >= 8) { break }
            let address = match (IPAddress.tryParse(fields[1])) {
                case Some(value) => canonicalDnsPolicyAddress(value)
                case None => continue
            }
            let endpoint = IPSocketAddress(address, DnsClientServerPort)
            if (!servers.contains(endpoint)) { servers.add(endpoint) }
        }
        DnsClientConfig(nameservers: servers.toArray(), namePolicy: namePolicy)
    }
}

/*
 * One lookup's verifiable result: the addresses, the canonical name the CNAME
 * chain ended on, the absolute expiry the answer was admitted with, whether the
 * answer came from the negative cache, whether the validated answer needed the
 * TCP retry, and the nameserver that produced it (absent for a cache hit).
 */
public struct DnsLookupResult {
    public let addresses: Array<IPAddress>
    public let canonicalHost: String
    /* Absolute expiry of the retained answer, when it may be cached. */
    public let expiresAt: ?MonotonicInstant
    /* True when this answer was served from the cache instead of the wire. */
    public let servedFromCache: Bool
    /* True when at least one address family needed the TCP retry. */
    public let usedTcpFallback: Bool
    /* The nameserver that produced a live answer; absent for a cached one. */
    public let nameserver: ?IPSocketAddress

    internal init(addresses: Array<IPAddress>, canonicalHost: String,
        expiresAt!: ?MonotonicInstant = None<MonotonicInstant>, servedFromCache!: Bool = false,
        usedTcpFallback!: Bool = false, nameserver!: ?IPSocketAddress = None<IPSocketAddress>) {
        this.addresses = addresses
        this.canonicalHost = canonicalHost
        this.expiresAt = expiresAt
        this.servedFromCache = servedFromCache
        this.usedTcpFallback = usedTcpFallback
        this.nameserver = nameserver
    }
}


/* One validated exchange plus the peer that answered it. */
internal struct DnsWireExchange {
    let summary: DnsMessageSummary
    let peer: ?IPSocketAddress
    let framed: Bool

    init(summary: DnsMessageSummary, peer: ?IPSocketAddress, framed!: Bool = false) {
        this.summary = summary
        this.peer = peer
        this.framed = framed
    }
}

/* The three shapes one answer section can take for the queried owner. */
internal enum DnsAddressAnswerDecomposition {
    | Addresses(Array<IPAddress>, String, UInt32)
    | Alias(String, UInt32)
    | NoData
}

private func dnsReasonKind(reason: DnsResolveReason): IOErrorKind {
    match (reason) {
        case DnsResolveReason.Cancelled => IOErrorKind.Cancelled
        case DnsResolveReason.TimedOut => IOErrorKind.TimedOut
        case DnsResolveReason.Closed => IOErrorKind.Closed
        case DnsResolveReason.InvalidName => IOErrorKind.InvalidData
        case DnsResolveReason.NameNotFound | DnsResolveReason.NoData => IOErrorKind.Other
        case DnsResolveReason.TemporaryFailure => IOErrorKind.Other
        case DnsResolveReason.SystemFailure => IOErrorKind.Faulted
    }
}
