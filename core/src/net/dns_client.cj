/*
 * Bounded DNS client over the existing Oros datagram and stream interfaces,
 * adapted from Wirestack `src/net/dns_client.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-network.md).
 *
 * Changed for Oros: addresses are already-resolved `IPSocketAddress` values;
 * the platform system-resolver fallback is only the resolver the caller injects
 * (never an implicit `getaddrinfo` call); the transport is the public
 * `DatagramSocket` and `TcpDialer` interfaces rather than `std.net` sockets;
 * every operation registers one Oros `CancellationSource` with the caller and
 * the owner stops, so `close` wakes a blocked receive, read, connect or
 * admission wait without polling; per-attempt deadlines are captured and
 * attributed to the attempt that produced them; cache keys carry the search
 * policy generation. Message parsing, response-code handling, identity rules,
 * CNAME bounds, RFC 2308 negative duration and TTL clamping are the upstream
 * ones.
 *
 * Nothing here resolves a name by itself when no nameserver is configured: an
 * empty nameserver list is a configuration error unless the caller injected a
 * fallback resolver.
 */
package oros.net

import oros.concurrent.CancellationSource
import oros.bytes.ByteView
import oros.binary.{getU16BE, putU16BE}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.time.{Clock, MonotonicInstant, SystemClock}
import std.collection.ArrayList
import std.net.{IPAddress, IPSocketAddress, IPv4Address, IPv6Address}
import std.sync.Monitor

/* Maximum message bytes the client will send or accept. */
private const DnsClientMaximumMessage: Int64 = 65535
/* Datagrams tolerated per UDP attempt before a temporary failure. */
private const DnsClientPacketsPerAttempt: Int64 = 16
/* CNAME hops tolerated in one lookup. */
private const DnsClientMaximumHops: Int64 = 8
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


/*
 * Bounded DNS resolver over injected transports.
 *
 * `udp` binds one datagram endpoint per query; `tcp` carries only a truncated
 * answer's retry. `fallback` is consulted only when the configuration holds no
 * nameserver, and only because the caller supplied it.
 */
public class DnsClient <: Resolver {
    private static let MaximumWorkers: Int64 = 32
    private static let MaximumQueue: Int64 = 1024

    private let gate = Monitor()
    private let configValue: DnsClientConfig
    private let udpFactory: (IPSocketAddress) -> DatagramSocket
    private let tcpDialer: TcpDialer
    private let transactionIds: DnsTransactionIds
    private let clockValue: Clock
    private let fallbackValue: ?Resolver
    private let workerLimit: Int64
    private let queueLimit: Int64
    private let up = CancellationSource()
    private var active: Int64 = 0
    /* Retained entries, most recently used last. */
    private let cache = ArrayList<DnsCacheEntry>()
    private var waiting: Int64 = 0
    private var closed = false
    private var closedDone = false

    public init(config!: DnsClientConfig,
        udp!: (IPSocketAddress) -> DatagramSocket,
        tcp!: TcpDialer,
        ids!: DnsTransactionIds,
        clock!: Clock = SystemClock(),
        workerCount!: Int64 = 4,
        queueCapacity!: Int64 = 64,
        fallback!: ?Resolver = None<Resolver>) {
        if (workerCount <= 0 || workerCount > MaximumWorkers) {
            throw IllegalArgumentException("DNS worker count must be between 1 and ${MaximumWorkers}")
        }
        if (queueCapacity <= 0 || queueCapacity > MaximumQueue) {
            throw IllegalArgumentException("DNS queue capacity must be between 1 and ${MaximumQueue}")
        }
        this.configValue = config
        this.udpFactory = udp
        this.tcpDialer = tcp
        this.transactionIds = ids
        this.clockValue = clock
        this.fallbackValue = fallback
        this.workerLimit = workerCount
        this.queueLimit = queueCapacity
    }

    public prop clock: Clock { get() { clockValue } }

    public prop config: DnsClientConfig { get() { configValue } }

    public func isClosed(): Bool { synchronized(gate) { closed } }

    /*
     * Stops admission, wakes every blocked wait, and returns only after every
     * registered operation retired. Cancellation runs outside the monitor, and
     * the final wait uses the same monitor as admission, so a `close` racing an
     * admission either admits first and then cancels it, or is observed by the
     * admission loop before any socket exists.
     */
    public func close(): Unit {
        synchronized(gate) {
            if (closed) {
                while (!closedDone) { gate.wait() }
                return
            }
            closed = true
            gate.notifyAll()
        }
        up.cancel()
        synchronized(gate) {
            while (active != 0 || waiting != 0) { gate.wait() }
            closedDone = true
            cache.clear()
            gate.notifyAll()
        }
    }

    /*
     * Resolves a name and returns endpoints at `port`, with search expansion.
     * With no configured nameserver only the caller's fallback may answer; no
     * platform resolver is reached implicitly.
     */
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        if (configValue.count == 0 && IPAddress.tryParse(host).isNone()) {
            let fallback = match (fallbackValue) {
                case Some(value) => value
                case None => throw DnsError(DnsResolveReason.SystemFailure,
                    "DNS client has no nameserver and no injected fallback")
            }
            return withAdmission(options, { budget => fallback.resolve(host, port, options: budget.options) })
        }
        let lookup = resolveName(host, options: options)
        let endpoints = Array<IPSocketAddress>(lookup.addresses.size,
            { index => IPSocketAddress(lookup.addresses[index], port) })
        endpoints
    }

    /*
     * One address answer for `host`, including search candidates in policy
     * order. A literal address bypasses every query and every cache.
     */
    public func resolveName(host: String, options!: IOOptions = IOOptions()): DnsLookupResult {
        if (host.isEmpty() || host.contains("\u{0}")) {
            throw IllegalArgumentException("A DNS lookup requires a nonempty host without NUL")
        }
        checkDnsActive(options.trackingDeadline())
        if (let Some(literal) <- IPAddress.tryParse(host)) {
            synchronized(gate) {
                if (closed) { throw DnsError(DnsResolveReason.Closed, "DNS client is closed") }
            }
            return DnsLookupResult([canonicalDnsPolicyAddress(literal)], literal.toString())
        }
        if (configValue.count == 0) {
            throw DnsError(DnsResolveReason.SystemFailure,
                "DNS name lookup requires a nameserver or an injected fallback")
        }
        try { let _ = dnsCanonicalName(host) } catch (_: DnsWireError) {
            throw DnsError(DnsResolveReason.InvalidName, "DNS name is outside the supported profile")
        }
        let candidates = configValue.namePolicy.candidates(host)
        withAdmission(options, { budget => lookupCandidates(candidates, budget) })
    }

    private func lookupCandidates(candidates: Array<String>, budget: NetworkBudget): DnsLookupResult {
        var lastError: ?DnsError = None
        for (candidate in candidates) {
            try {
                return lookupCandidate(candidate, budget)
            } catch (error: DnsError) {
                match (error.reason) {
                    case DnsResolveReason.NameNotFound | DnsResolveReason.NoData => ()
                    case _ => throw error
                }
                lastError = Some(error)
            }
        }
        match (lastError) {
            case Some(error) => throw error
            case None => throw DnsError(DnsResolveReason.NameNotFound,
                "resolver exhausted its search candidates")
        }
    }

    /*
     * Sends one explicit query for a modeled record type and returns the
     * strictly parsed answer. Requires at least one configured nameserver: the
     * injected fallback is a name resolver, not a raw query transport.
     */
    public func query(name: String, recordType: DnsRecordType,
        options!: IOOptions = IOOptions()): DnsMessageSummary {
        if (configValue.count == 0) {
            throw DnsError(DnsResolveReason.SystemFailure,
                "DNS query requires at least one configured nameserver")
        }
        checkDnsActive(options.trackingDeadline())
        let canonical = try {
            dnsCanonicalName(name)
        } catch (_: DnsWireError) {
            throw DnsError(DnsResolveReason.InvalidName, "DNS name is outside the supported profile")
        }
        withAdmission(options, { budget => queryWire(canonical, recordType, budget).summary })
    }

    /* ---- admission and stop plumbing ---- */

    /* One slot and one absolute budget span queueing, search, both families
     * and every wire attempt. Only state decisions run under the monitor. */
    private func withAdmission<T>(options: IOOptions, body: (NetworkBudget) -> T): T {
        let tracked = options.trackingDeadline()
        checkDnsActive(tracked)
        tracked.withAdditionalCancellation(up.token, { joined =>
            let budget = stageBudget(joined)
            budget.options.withStopNotifications(clockValue, { => synchronized(gate) { gate.notifyAll() } }, { =>
                synchronized(gate) {
                    if (closed) { throw DnsError(DnsResolveReason.Closed, "DNS client is closed") }
                    if (active >= workerLimit) {
                        if (waiting >= queueLimit) { throw DnsError(DnsResolveReason.TemporaryFailure, "DNS queue full") }
                        waiting++
                        try {
                            while (!closed && active >= workerLimit) {
                                checkDnsActive(budget.options)
                                gate.wait()
                            }
                        } finally { waiting--; gate.notifyAll() }
                    }
                    if (closed) { throw DnsError(DnsResolveReason.Closed, "DNS client is closed") }
                    checkDnsActive(budget.options)
                    active++
                }
                try { body(budget) } finally { synchronized(gate) { active--; gate.notifyAll() } }
            })
        })
    }

    /* One total budget for the logical lookup; never restarted downstream. */
    private func stageBudget(options: IOOptions): NetworkBudget {
        NetworkBudget(clockValue, options: options,
            policy: NetworkTimeoutPolicy(dns: Some(configValue.queryTimeout))).forStage(NetworkStage.Dns).trackingDeadline()
    }

    /* ---- lookup ---- */

    private func lookupCandidate(candidate: String, budget: NetworkBudget): DnsLookupResult {
        checkDnsActive(budget.options)
        let types: Array<DnsRecordType> = [DnsRecordType.A, DnsRecordType.AAAA]
        let addresses = ArrayList<IPAddress>()
        var canonical: ?String = None
        var peer: ?IPSocketAddress = None
        var usedTcp = false
        var allCached = true
        var firstExpiry: ?MonotonicInstant = None
        var noData: ?DnsError = None
        var familyError: ?DnsError = None
        for (recordType in types) {
            let typeCode = dnsTypeCode(recordType)
            checkDnsActive(budget.options)
            let answer = try {
                match (cachedAnswer(candidate, typeCode: typeCode)) {
                    case Some(hit) => hit
                    case None => resolveAddressType(candidate, recordType, budget)
                }
            } catch (error: DnsError) {
                if (!error.servedFromCache) { allCached = false }
                match (error.reason) {
                    case DnsResolveReason.NoData => if (noData.isNone() || error.nameserver.isSome()) { noData = Some(error) }
                    case DnsResolveReason.TemporaryFailure | DnsResolveReason.SystemFailure => familyError = Some(error)
                    case _ => throw error
                }
                continue
            }
            if (let Some(prior) <- canonical) {
                if (prior != answer.canonicalHost) {
                    throw DnsError(DnsResolveReason.SystemFailure, "DNS address families disagree on canonical name",
                        nameserver: if (answer.nameserver.isSome()) { answer.nameserver } else { peer })
                }
            } else { canonical = Some(answer.canonicalHost) }
            if (peer.isNone()) { peer = answer.nameserver }
            usedTcp = usedTcp || answer.usedTcpFallback
            allCached = allCached && answer.servedFromCache
            if (let Some(expiry) <- answer.expiresAt) { firstExpiry = Some(earliestExpiry(firstExpiry, expiry)) }
            for (address in answer.addresses) {
                if (addresses.size >= 16) { break }
                if (!addresses.contains(address)) { addresses.add(address) }
            }
            if (addresses.size >= 16) { break }
        }
        if (addresses.isEmpty()) {
            if (let Some(error) <- familyError) { throw error }
            if (let Some(error) <- noData) { throw error }
            throw DnsError(DnsResolveReason.NoData, "DNS response contained no address records")
        }
        DnsLookupResult(addresses.toArray(), canonical.getOrThrow(), expiresAt: firstExpiry,
            servedFromCache: allCached, usedTcpFallback: usedTcp, nameserver: peer)
    }

    /*
     * Follows CNAMEs for one record type. Owner names, class, hop bound, loop
     * detection and the minimum TTL along the chain are the upstream rules; a
     * live answer `expiresAt` is the receive instant plus that minimum.
     */
    private func resolveAddressType(initial: String, recordType: DnsRecordType,
        budget: NetworkBudget): DnsLookupResult {
        var current = initial
        let visited = ArrayList<String>()
        visited.add(initial)
        var chainExpiry: ?MonotonicInstant = None<MonotonicInstant>
        var usedTcp = false
        while (true) {
            checkDnsActive(budget.options)
            let exchange = queryWire(current, recordType, budget)
            usedTcp = usedTcp || exchange.framed
            let received = clockValue.now()
            let summary = exchange.summary
            match (summary.responseCode) {
                case 0 | 3 => ()
                case 2 | 5 => throw DnsError(DnsResolveReason.TemporaryFailure,
                    "DNS server reported a temporary failure", nameserver: exchange.peer)
                case _ => throw DnsError(DnsResolveReason.SystemFailure,
                    "DNS response uses an unsupported response code", nameserver: exchange.peer)
            }
            /*
             * Answer-section verdicts are raised while the selected peer's
             * exchange is still in hand, so they are attributable to it: an
             * accepted response that contradicts itself is that nameserver's
             * failure, not an unattributed local one.
             */
            let answer = try {
                addressAnswer(summary, current, recordType, visited)
            } catch (error: DnsError) {
                if (error.nameserver.isSome()) { throw error }
                throw DnsError(error.reason, error.message, nameserver: exchange.peer, causes: error.causes)
            }
            match (answer) {
                case DnsAddressAnswerDecomposition.Addresses(values, finalName, ttl) =>
                    if (summary.responseCode == 3) {
                        throw DnsError(DnsResolveReason.SystemFailure,
                            "NXDOMAIN contains an address answer", nameserver: exchange.peer)
                    }
                    let expiry = earliestExpiry(chainExpiry, received + ttlDuration(ttl))
                    let result = DnsLookupResult(values, finalName, expiresAt: Some(expiry),
                        usedTcpFallback: usedTcp, nameserver: exchange.peer)
                    /* A zero TTL never becomes a positive cache entry. */
                    if (ttl > 0 && configValue.cacheCapacity > 0) {
                        retainPositive(initial, dnsTypeCode(recordType), result, expiry, visited)
                    }
                    return result
                case DnsAddressAnswerDecomposition.Alias(target, ttl) =>
                    chainExpiry = Some(earliestExpiry(chainExpiry, received + ttlDuration(ttl)))
                    if (summary.responseCode == 3) {
                        cacheNegative(initial, target, dnsTypeCode(recordType), DnsResolveReason.NameNotFound,
                            summary, received, chainExpiry, visited)
                        throw DnsError(DnsResolveReason.NameNotFound, "DNS name does not exist",
                            nameserver: exchange.peer)
                    }
                    current = target
                case DnsAddressAnswerDecomposition.NoData =>
                    let kind = if (summary.responseCode == 3) {
                        DnsResolveReason.NameNotFound
                    } else {
                        DnsResolveReason.NoData
                    }
                    cacheNegative(initial, current, dnsTypeCode(recordType), kind, summary, received, chainExpiry, visited)
                    let message = match (kind) {
                        case DnsResolveReason.NameNotFound => "DNS name does not exist"
                        case _ => "DNS name has no records for the requested family"
                    }
                    throw DnsError(kind, message, nameserver: exchange.peer)
            }
        }
        throw DnsError(DnsResolveReason.SystemFailure, "DNS CNAME traversal terminated unexpectedly")
    }

    /* ---- wire exchange ---- */

    private func queryWire(name: String, recordType: DnsRecordType,
        budget: NetworkBudget): DnsWireExchange {
        let transactionId = transactionIds.next()
        let request = try {
            dnsEncodeQuery(name, recordType, transactionId)
        } catch (_: DnsWireError) {
            throw DnsError(DnsResolveReason.InvalidName, "DNS query name cannot be encoded")
        }
        let serverCount = configValue.count
        var remaining = configValue.attempts * serverCount
        var lastError: ?DnsError = None<DnsError>
        var pass: Int64 = 0
        while (pass < configValue.attempts) {
            var index: Int64 = 0
            while (index < serverCount) {
                let server = configValue.serverAt(index)
                remaining--
                let attemptOptions = attemptBudget(budget, remaining)
                let failure = try {
                    let exchange = queryOnce(server, request, name, recordType, transactionId, attemptOptions)
                    match (exchange.summary.responseCode) {
                        case 2 | 5 => DnsError(DnsResolveReason.TemporaryFailure,
                            "DNS server reported a temporary failure", nameserver: Some(server))
                        case _ => return exchange
                    }
                } catch (error: DnsError) {
                    error
                }
                match (failure.reason) {
                    case DnsResolveReason.Cancelled | DnsResolveReason.Closed => throw failure
                    case DnsResolveReason.TimedOut =>
                        if (failure.expiredDeadline.isNone() || expiredDnsDeadline(budget.options).isSome()) {
                            throw failure
                        }
                    case _ => ()
                }
                lastError = Some(failure)
                index++
            }
            pass++
        }
        match (lastError) {
            case Some(error) => throw error
            case None => throw DnsError(DnsResolveReason.TemporaryFailure,
                "DNS query exhausted its bounded attempts")
        }
    }

    /*
     * Captures this attempt's own absolute deadline. When the parent budget is
     * shorter than an equal share, the parent remains the effective bound and
     * the attempt is not given a distinct due instant, which keeps timeout
     * attribution honest: a transport timeout can then never be claimed as
     * this attempt's share expiring.
     */
    private func attemptBudget(parent: NetworkBudget, remaining: Int64): IOOptions {
        let base = parent.options
        checkDnsActive(base)
        if (remaining <= 0) { return base }
        if (let Some(outer) <- base.deadline) {
            let now = clockValue.now()
            let due = now + ((outer - now) / (remaining + 1))
            if (due < outer) { return base.withEarlierDeadline(due).trackingDeadline() }
        }
        base
    }

    /* Failure to satisfy the caller's own stop is raised before any socket. */
    private func checkDnsActive(options: IOOptions): Unit {
        try { options.checkActive(clockValue) } catch (error: IOException) {
            match (error.kind) {
                case IOErrorKind.Cancelled => throw DnsError(DnsResolveReason.Cancelled, "DNS operation cancelled", causes: [error])
                case IOErrorKind.TimedOut => throw DnsError(DnsResolveReason.TimedOut, "DNS deadline expired",
                    causes: [error], expiredDeadline: witnessedDnsDeadline(options, error))
                case _ => throw error
            }
        }
    }

    private func expiredDnsDeadline(options: IOOptions): ?MonotonicInstant {
        if (let Some(due) <- options.deadline && due <= clockValue.now()) { return Some(due) }
        None
    }

    private static func witnessedDnsDeadline(options: IOOptions, error: IOException): ?MonotonicInstant {
        if (options.deadlineCaused(error)) { options.deadline } else { None }
    }

    private func queryOnce(server: IPSocketAddress, request: Array<Byte>, name: String,
        recordType: DnsRecordType, transactionId: UInt16, options: IOOptions): DnsWireExchange {
        let wildcard = if (server.isIPv6()) {
            IPSocketAddress(IPv6Address.readBigEndian(Array<Byte>(16, repeat: 0u8)), 0)
        } else {
            IPSocketAddress(IPv4Address.readBigEndian([0u8, 0u8, 0u8, 0u8]), 0)
        }
        checkDnsActive(options)
        let socket = try { udpFactory(wildcard) } catch (error: IOException) {
            throw transportError(error, server, options)
        }
        withDnsResource({ => socket.close() }, { =>
            try {
                socket.sendTo(server, ByteView(request), options: options)
            } catch (error: IOException) {
                throw transportError(error, server, options)
            }
            var malformed: ?DnsError = None<DnsError>
            var packets: Int64 = 0
            let buffer = Array<Byte>(configValue.maximumMessageBytes, repeat: 0u8)
            while (packets < DnsClientPacketsPerAttempt) {
                checkDnsActive(options)
                let datagram = try {
                    socket.receiveFrom(buffer, options: options)
                } catch (error: IOException) {
                    throw transportError(error, server, options)
                }
                packets++
                /* A datagram that does not come from the chosen server is noise. */
                let source = datagram.source
                if (source.port != server.port || canonicalDnsPolicyAddress(source.address) != server.address) {
                    continue
                }
                if (datagram.transferred >= 2 && (buffer[0] != request[0] || buffer[1] != request[1])) { continue }
                if (datagram.truncated) {
                    malformed = Some(DnsError(DnsResolveReason.SystemFailure,
                        "DNS datagram exceeded the parser message bound", nameserver: Some(server)))
                    continue
                }
                let payload = buffer[0..datagram.transferred]
                let envelope = try {
                    dnsParseResponseEnvelope(payload, limits: DnsParserLimits(
                        maximumMessageBytes: configValue.maximumMessageBytes))
                } catch (error: DnsWireError) {
                    malformed = Some(malformedResponse(server, error))
                    continue
                }
                if (!dnsIdentityMatches(envelope, name, recordType, transactionId)) { continue }
                if (envelope.truncated) {
                    /* Only a validated TC answer may move this query to TCP. */
                    return queryFramed(server, request, name, recordType, transactionId, options)
                }
                /*
                 * The envelope already matched this transaction, and its strict
                 * body decode failed: the selected peer answered with bytes it
                 * cannot itself account for, so this attempt ends here with the
                 * exact codec exception. Later datagrams cannot replace that
                 * verdict, which keeps a timeout or unrelated packet from
                 * masking an attributable protocol failure.
                 */
                let summary = try {
                    dnsParse(payload, limits: DnsParserLimits(
                        maximumMessageBytes: configValue.maximumMessageBytes))
                } catch (error: DnsWireError) {
                    throw malformedResponse(server, error)
                }
                if (!dnsIdentityMatches(summary, name, recordType, transactionId)) { continue }
                return DnsWireExchange(summary, Some(server))
            }
            match (malformed) {
                case Some(error) => throw error
                case None => throw DnsError(DnsResolveReason.TemporaryFailure,
                    "DNS response packet limit was exhausted by unrelated datagrams", nameserver: Some(server))
            }
        })
    }

    /*
     * TCP retry for one validated truncated answer: two-byte length prefix in
     * both directions, exact reads, and a full identity re-check of the framed
     * answer. The connection belongs to this query and is closed here.
     */
    private func queryFramed(server: IPSocketAddress, request: Array<Byte>, name: String,
        recordType: DnsRecordType, transactionId: UInt16, options: IOOptions): DnsWireExchange {
        let connection = try {
            tcpDialer.connect(server, options: options)
        } catch (error: IOException) {
            throw transportError(error, server, options)
        }
        let direct = connection.views.direct
        withDnsResource({ => direct.close() }, { =>
            let writer = match (direct.writer) {
                case Some(value) => value
                case None => throw DnsError(DnsResolveReason.SystemFailure,
                    "DNS TCP stream has no write direction", nameserver: Some(server))
            }
            let reader = match (direct.reader) {
                case Some(value) => value
                case None => throw DnsError(DnsResolveReason.SystemFailure,
                    "DNS TCP stream has no read direction", nameserver: Some(server))
            }
            let frame = Array<Byte>(request.size + 2, repeat: 0u8)
            putU16BE(frame, 0, UInt16(request.size))
            request.copyTo(frame, 0, 2, request.size)
            try {
                writeAllDirect(writer, ByteView(frame), options: options)
            } catch (error: IOException) {
                throw transportError(error, server, options)
            }
            let lengthBytes = Array<Byte>(2, repeat: 0u8)
            try {
                readExactDirect(reader, lengthBytes, options: options)
            } catch (error: IOException) {
                throw transportError(error, server, options)
            }
            let length = Int64(getU16BE(ByteView(lengthBytes), 0))
            if (length < 12 || length > configValue.maximumMessageBytes) {
                throw invalidTcpResponse(server, "DNS TCP response length is outside the parser bounds")
            }
            let response = Array<Byte>(length, repeat: 0u8)
            try {
                readExactDirect(reader, response, options: options)
            } catch (error: IOException) {
                throw transportError(error, server, options)
            }
            let summary = try {
                dnsParse(response, limits: DnsParserLimits(
                    maximumMessageBytes: configValue.maximumMessageBytes))
            } catch (error: DnsWireError) {
                throw DnsError(DnsResolveReason.SystemFailure, "DNS TCP response is malformed",
                    nameserver: Some(server), causes: [error])
            }
            if (!dnsIdentityMatches(summary, name, recordType, transactionId)) {
                throw invalidTcpResponse(server, "DNS TCP response identity does not match the query")
            }
            if (summary.truncated) {
                throw invalidTcpResponse(server, "DNS TCP response repeated the truncation flag")
            }
            DnsWireExchange(summary, Some(server), framed: true)
        })
    }

    private func invalidTcpResponse(server: IPSocketAddress, message: String): DnsError {
        DnsError(DnsResolveReason.SystemFailure, message, nameserver: Some(server),
            causes: [DnsWireError(DnsWireProblem.Malformed, message)])
    }

    /*
     * One rejected datagram from the selected peer. The exact codec exception
     * is retained as the cause, so the surfaced failure and the bytes that
     * produced it are attributable to the same packet; the last rejected
     * datagram wins, as before.
     */
    private func malformedResponse(server: IPSocketAddress, error: DnsWireError): DnsError {
        DnsError(DnsResolveReason.SystemFailure, "DNS response from the selected server is malformed",
            nameserver: Some(server), causes: [error])
    }

    /* A stop keeps its own class; anything else becomes a transport failure. */
    private func transportError(error: IOException, server: IPSocketAddress, options: IOOptions): DnsError {
        let reason = match (error.kind) {
            case IOErrorKind.Cancelled => DnsResolveReason.Cancelled
            case IOErrorKind.TimedOut => DnsResolveReason.TimedOut
            case IOErrorKind.Closed => DnsResolveReason.Closed
            case _ => DnsResolveReason.TemporaryFailure
        }
        DnsError(reason, "DNS transport failed before a valid response was received", nameserver: Some(server),
            causes: [error], expiredDeadline: witnessedDnsDeadline(options, error))
    }

    /* ---- answer extraction ---- */

    private func addressAnswer(summary: DnsMessageSummary, queryName: String,
        recordType: DnsRecordType, visited: ArrayList<String>): DnsAddressAnswerDecomposition {
        var current = queryName
        var chainTtl: ?UInt32 = None<UInt32>
        while (true) {
            let addresses = ArrayList<IPAddress>()
            var alias: ?String = None<String>
            var ownerTtl: ?UInt32 = None<UInt32>
            let records = summary.records
            let answerEnd = summary.answerCount
            for (index in 0..answerEnd) {
                let record = records[index]
                if (record.recordClass != 1) { continue }
                let owner = try {
                    dnsCanonicalName(record.name)
                } catch (_: DnsWireError) {
                    continue
                }
                if (owner != current) { continue }
                let isAddressType = match (recordType) {
                    case DnsRecordType.A | DnsRecordType.AAAA => true
                    case _ => false
                }
                if (dnsTypeCode(record.recordType) == dnsTypeCode(recordType) && isAddressType) {
                    let data = record.data()
                    let expected: Int64 = match (recordType) {
                        case DnsRecordType.A => 4
                        case _ => 16
                    }
                    if (data.size != expected) {
                        throw DnsError(DnsResolveReason.SystemFailure,
                            "DNS address record has the wrong length")
                    }
                    let address: IPAddress = match (recordType) {
                        case DnsRecordType.A => IPv4Address.readBigEndian(data)
                        case _ => IPv6Address.readBigEndian(data)
                    }
                    var duplicate = false
                    for (existing in addresses) { if (existing == address) { duplicate = true } }
                    if (!duplicate) { addresses.add(address) }
                    ownerTtl = minimumTtl(ownerTtl, record.ttl)
                } else {
                    match (record.recordType) {
                        case DnsRecordType.CNAME =>
                            let target = match (record.targetName) {
                                case Some(value) => value
                                case None => throw DnsError(DnsResolveReason.SystemFailure,
                                    "DNS CNAME answer has no decoded target")
                            }
                            match (alias) {
                                case Some(existing) =>
                                    if (existing != target) {
                                        throw DnsError(DnsResolveReason.SystemFailure,
                                            "DNS answer contains conflicting CNAME targets")
                                    }
                                case None => alias = Some(target)
                            }
                            ownerTtl = minimumTtl(ownerTtl, record.ttl)
                        case _ => ()
                    }
                }
            }
            if (!addresses.isEmpty() && alias.isSome()) {
                throw DnsError(DnsResolveReason.SystemFailure,
                    "DNS answer contains both CNAME and address data for one owner")
            }
            if (!addresses.isEmpty()) {
                let ttl = match (ownerTtl) {
                    case Some(value) => value
                    case None => 0u32
                }
                let chain = match (chainTtl) {
                    case Some(value) => if (value < ttl) { value } else { ttl }
                    case None => ttl
                }
                return DnsAddressAnswerDecomposition.Addresses(addresses.toArray(), current, chain)
            }
            match (alias) {
                case Some(target) =>
                    let ttl = match (ownerTtl) {
                        case Some(value) => value
                        case None => 0u32
                    }
                    chainTtl = minimumTtl(chainTtl, ttl)
                    for (seen in visited) {
                        if (seen == target) {
                            throw DnsError(DnsResolveReason.SystemFailure, "DNS CNAME loop detected")
                        }
                    }
                    if (visited.size > DnsClientMaximumHops) {
                        throw DnsError(DnsResolveReason.SystemFailure,
                            "DNS CNAME chain exceeds the bounded hop limit")
                    }
                    visited.add(target)
                    current = target
                case None =>
                    match (chainTtl) {
                        case Some(ttl) => return DnsAddressAnswerDecomposition.Alias(current, ttl)
                        case None => return DnsAddressAnswerDecomposition.NoData
                    }
            }
        }
        DnsAddressAnswerDecomposition.NoData
    }

    /* ---- cache ---- */

    /*
     * Entries are isolated by search-policy generation, name and type. A
     * generation change therefore never returns an old answer and never lets an
     * old invalidation delete a new generation's entry.
     */
    private func cachedAnswer(name: String, typeCode!: Int64): ?DnsLookupResult {
        if (configValue.cacheCapacity <= 0) { return None<DnsLookupResult> }
        let generation = configValue.namePolicy.generation
        let now = clockValue.now()
        var found: ?DnsCacheEntry = None<DnsCacheEntry>
        synchronized(gate) {
            var index = 0
            while (found.isNone() && index < cache.size) {
                let entry = cache[index]
                if (entry.generation == generation && entry.name == name &&
                    (entry.nameWide || entry.typeCode == typeCode)) {
                    if (entry.expiresAt <= now) {
                        cache.remove(at: index)
                        continue
                    }
                    let recent = cache.remove(at: index)
                    cache.add(recent)
                    found = Some(recent)
                }
                index++
            }
        }
        match (found) {
            case Some(entry) => match (entry.value) {
                case DnsCacheValue.Positive(addresses, canonical) =>
                    return Some(DnsLookupResult(addresses.clone(), canonical, expiresAt: Some(entry.expiresAt),
                        servedFromCache: true))
                case DnsCacheValue.Negative(kind) =>
                    throw DnsError(kind, "DNS negative cache hit", cached: true)
            }
            case None => ()
        }
        None<DnsLookupResult>
    }

    private func retainPositive(name: String, typeCode: Int64, result: DnsLookupResult,
        expiresAt: MonotonicInstant, visited: ArrayList<String>): Unit {
        if (configValue.cacheCapacity <= 0) { return }
        let now = clockValue.now()
        let remaining = expiresAt - now
        if (remaining <= Duration.Zero) { return }
        let bounded = now + capTtl(remaining)
        if (bounded <= now) { return }
        putEntry(DnsCacheEntry(configValue.namePolicy.generation, name, typeCode, false,
            DnsCacheValue.Positive(result.addresses.clone(), result.canonicalHost), bounded,
            aliases: if (visited.size > 1) { visited.toArray() } else { [] }))
    }

    private func cacheNegative(initial: String, denied: String, typeCode: Int64, kind: DnsResolveReason,
        summary: DnsMessageSummary, received: MonotonicInstant, chainExpiry: ?MonotonicInstant,
        visited: ArrayList<String>): Unit {
        if (configValue.cacheCapacity <= 0) { return }
        let nameWideKind = match (kind) {
            case DnsResolveReason.NameNotFound => true
            case _ => false
        }
        if (visited.size > 1 && nameWideKind) {
            synchronized(gate) {
                for (index in 1..visited.size) {
                    invalidateLocked(visited[index], true, retainNegative: true)
                }
            }
        }
        let duration = match (negativeDuration(summary, denied)) {
            case Some(value) => Some(capTtl(value))
            case None => None<Duration>
        }
        match (duration) {
            case Some(value) =>
                let expiry = earliestExpiry(chainExpiry, received + value)
                if (expiry > clockValue.now()) {
                    let nameWide = nameWideKind
                    putEntry(DnsCacheEntry(configValue.namePolicy.generation, initial, typeCode, nameWide,
                        DnsCacheValue.Negative(kind), expiry))
                    return
                }
            case None => ()
        }
        if (nameWideKind) {
            synchronized(gate) { invalidateLocked(initial, true) }
        }
    }

    private func putEntry(entry: DnsCacheEntry): Unit {
        synchronized(gate) {
            if (closed || configValue.cacheCapacity <= 0) { return }
            let nameWide = entry.nameWide
            invalidateLocked(entry.name, nameWide, typeCode: entry.typeCode)
            if (entry.expiresAt <= clockValue.now()) { return }
            while (cache.size >= configValue.cacheCapacity) { cache.remove(at: 0) }
            cache.add(entry)
        }
    }

    /* Removes this generation's entry for one name; callers hold the monitor. */
    private func invalidateLocked(name: String, nameWide: Bool, retainNegative!: Bool = false, typeCode!: Int64 = -1): Unit {
        let generation = configValue.namePolicy.generation
        var index = cache.size
        while (index > 0) {
            index--
            let entry = cache[index]
            if (entry.generation != generation) { continue }
            if (retainNegative && entry.nameWide) { continue }
            var dependent = false
            if (nameWide) {
                for (alias in entry.aliases) { if (alias == name) { dependent = true; break } }
            }
            if ((entry.name == name && (nameWide || entry.nameWide || entry.typeCode == typeCode)) || dependent) {
                cache.remove(at: index)
            }
        }
    }

    /* RFC 2308 minimum from a matching SOA authority record. */
    private func negativeDuration(summary: DnsMessageSummary, denied: String): ?Duration {
        var minimum: ?UInt32 = None<UInt32>
        let start = summary.answerCount
        let end = start + summary.authorityCount
        let records = summary.records
        for (index in start..end) {
            let record = records[index]
            if (record.recordClass != 1) { continue }
            let owner = try {
                dnsCanonicalName(record.name)
            } catch (_: DnsWireError) {
                continue
            }
            if (owner != "." && !sameOrParent(owner, denied)) { continue }
            match (record.recordType) {
                case DnsRecordType.SOA =>
                    if (let Some(soaMinimum) <- record.soaMinimum) {
                        let bounded = if (record.ttl < soaMinimum) { record.ttl } else { soaMinimum }
                        minimum = minimumTtl(minimum, bounded)
                    }
                case _ => ()
            }
        }
        match (minimum) {
            case Some(value) => Some(ttlDuration(value))
            case None => None<Duration>
        }
    }

    private func ttlDuration(ttl: UInt32): Duration {
        let wire = Duration.second * Int64(ttl)
        if (wire < configValue.maximumCacheTtl) { wire } else { configValue.maximumCacheTtl }
    }

    private func capTtl(value: Duration): Duration {
        if (value < configValue.maximumCacheTtl) { value } else { configValue.maximumCacheTtl }
    }
}

/* One address answer after CNAME traversal, with its absolute expiry. */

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

/* Header, question and transaction identity of one parsed message. */
private func dnsIdentityMatches(summary: DnsMessageSummary, name: String,
    recordType: DnsRecordType, transactionId: UInt16): Bool {
    if (!summary.isResponse || summary.opcode != 0 || summary.transactionId != transactionId ||
        summary.questionCount != 1 || summary.questions.size != 1) {
        return false
    }
    let question = summary.questions[0]
    if (question.recordClass != 1) { return false }
    if (dnsTypeCode(question.recordType) != dnsTypeCode(recordType)) { return false }
    let owner = try {
        dnsCanonicalName(question.name)
    } catch (_: DnsWireError) {
        return false
    }
    owner == name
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

private func minimumTtl(current: ?UInt32, candidate: UInt32): ?UInt32 {
    match (current) {
        case Some(value) => Some(if (value < candidate) { value } else { candidate })
        case None => Some(candidate)
    }
}

private func earliestExpiry(current: ?MonotonicInstant, candidate: MonotonicInstant): MonotonicInstant {
    match (current) {
        case Some(value) => if (value < candidate) { value } else { candidate }
        case None => candidate
    }
}

/* True when `name` equals `owner` or is one of its subdomains. */
private func sameOrParent(owner: String, name: String): Bool {
    if (owner == name) { return true }
    if (name.size <= owner.size) { return false }
    let suffix = "." + owner
    if (!name.endsWith(suffix)) { return false }
    true
}

/* A failed query keeps its original failure even when release also fails.
 * A cleanup-only failure is observable; no successful result escapes it. */
private func withDnsResource<T>(close: () -> Unit, use: () -> T): T {
    var used = false
    try {
        let result = use()
        used = true
        result
    } finally {
        if (used) { close() } else {
            // An earlier query failure is in flight; preserve its exact identity.
            try { close() } catch (_: Exception) { () } catch (_: Error) { () }
        }
    }
}
