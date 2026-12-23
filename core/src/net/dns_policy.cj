/*
 * DNS name policy and hosts-file answers, adapted from Wirestack
 * `src/net/dns_resolver.cj` and `src/net/dns_resolver_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-network.md).
 *
 * Changed for Oros: this port covers the parts of the upstream resolver that
 * need no DNS transport — bounded `/etc/resolv.conf` search/ndots policy, the
 * bounded `/etc/hosts` snapshot with its family filter and result bound, the
 * ordered search-candidate generation and the explicit hosts-only resolver.
 * The upstream `DnsClient`, its UDP/TCP exchange, cache, TTL and negative
 * caching are not part of this file and no function here pretends to query a
 * nameserver. Names absent from the hosts snapshot fail; they are never sent
 * to an invented backend.
 *
 * Wire values, validation bounds, canonical lowercase-ASCII names, numeric
 * IPv6 scope handling, fail-closed file reads and the "last search/domain
 * directive wins" rule are the upstream ones.
 */
package oros.net

import oros.fs.capture.{RegularFileCapture, captureRegularFile}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, MonotonicInstant, SystemClock}
import std.collection.{ArrayList, HashMap}
import std.fs.Path
import std.net.{IPAddress, IPSocketAddress, IPv6Address}
import std.sync.AtomicInt64

private const DnsMaximumFileBytes: Int64 = 1024 * 1024
private const DnsMaximumFileLines: Int64 = 4096
private const DnsMaximumFileFields: Int64 = 128
private const DnsMaximumPathBytes: Int64 = 4096

/*
 * Identity of one immutable search policy. A cache key carries the generation
 * of the policy that produced the candidate, so a result admitted under one
 * snapshot can never be returned to, or invalidated by, another generation.
 */
let dnsPolicyGeneration = AtomicInt64(0)

/* Requested address family for one hosts lookup; numeric, not symbolic. */
public enum DnsAddressFamily {
    | Any
    | Ipv4
    | Ipv6
}

/* Family filter and result bound applied to one hosts answer. */
public struct DnsPolicyOptions {
    /* Address family kept in the answer. */
    public let family: DnsAddressFamily
    /* Maximum addresses returned; the hosts order is preserved. */
    public let maxResults: Int64

    public init(family!: DnsAddressFamily = DnsAddressFamily.Any, maxResults!: Int64 = 16) {
        if (maxResults <= 0 || maxResults > 64) {
            throw IllegalArgumentException("maxResults must be between 1 and 64")
        }
        this.family = family
        this.maxResults = maxResults
    }
}

/*
 * Canonicalizes one parsed address the way the upstream policy did: a numeric
 * IPv6 scope of zero is the same endpoint as no scope, so it is dropped. A
 * nonnumeric zone never reaches here, because `IPAddress.tryParse` refuses it.
 */
internal func canonicalDnsPolicyAddress(address: IPAddress): IPAddress {
    if (!address.isIPv6()) { return address }
    let ipv6 = (address as IPv6Address).getOrThrow()
    let scope = match (ipv6.scopeId) {
        case Some(value) => value
        case None => return address
    }
    if (scope != 0) { return address }
    let octets = Array<Byte>(16, repeat: 0u8)
    ipv6.writeBigEndian(octets)
    let plain: IPAddress = IPv6Address.readBigEndian(octets)
    plain
}

private func dnsPolicyFamilyMatches(address: IPAddress, family: DnsAddressFamily): Bool {
    match (family) {
        case DnsAddressFamily.Any => true
        case DnsAddressFamily.Ipv4 => !address.isIPv6()
        case DnsAddressFamily.Ipv6 => address.isIPv6()
    }
}

private func dnsPolicyByteIsSpace(value: Byte): Bool {
    value == b' ' || value == b'\t' || value == b'\r'
}

/* Whitespace-separated fields up to a `#` or `;` comment, bounded by count. */
internal func splitDnsPolicyFields(line: String): Array<String> {
    let fields = ArrayList<String>()
    let bytes = line.toArray()
    var start: Int64 = -1
    var index: Int64 = 0
    while (index < bytes.size && fields.size < DnsMaximumFileFields) {
        let value = bytes[index]
        if (value == b'#' || value == b';') { break }
        if (dnsPolicyByteIsSpace(value)) {
            if (start >= 0) {
                fields.add(line[start..index])
                start = -1
            }
        } else if (start < 0) {
            start = index
        }
        index++
    }
    if (start >= 0 && fields.size < DnsMaximumFileFields) { fields.add(line[start..bytes.size]) }
    fields.toArray()
}

/* Absolute, bounded, NUL-free configuration path or an argument error. */
internal func checkDnsPolicyPath(path: String, label: String): Unit {
    if (path.isEmpty() || path.size > DnsMaximumPathBytes || path.contains("\u{0}") ||
        !path.startsWith("/")) {
        throw IllegalArgumentException("${label} path must be absolute and bounded")
    }
}

/*
 * Reads at most 1 MiB / 4096 lines of UTF-8 text through the module's bounded
 * regular-file capture. A missing, unreadable, nonregular, oversized,
 * changed-during-read or non-UTF-8 file yields the empty string, which every
 * caller treats as "no settings": the upstream fail-closed rule.
 */
internal func readDnsPolicyText(path: String): String {
    let bytes = match (captureRegularFile(Path(path), 0, DnsMaximumFileBytes)) {
        case RegularFileCapture.Captured(value) => value
        /* Not regular, empty, oversized, changed during the read or unreadable. */
        case _ => return ""
    }
    /*
     * A newline is a single ASCII byte, so it never occurs inside a multi-byte
     * UTF-8 sequence: counting before decoding cannot disagree with decoding
     * first, and an over-long file is refused before any text is built.
     */
    var lines: Int64 = 0
    for (value in bytes) {
        if (value == b'\n') {
            lines++
            if (lines > DnsMaximumFileLines) { return "" }
        }
    }
    try {
        String.fromUtf8(bytes)
    } catch (_: Exception) {
        ""
    }
}

/* Parses `ndots:N`, clamping the value the way the upstream reader did. */
private func dnsPolicyNdots(field: String): Int64 {
    if (!field.startsWith("ndots:") || field.size == 6) { return -1 }
    var value: Int64 = 0
    var digits: Int64 = 0
    for (index in 6..field.size) {
        let byte = field[index]
        if (byte < b'0' || byte > b'9') { return -1 }
        /* Saturate on absurd input; anything above 15 clamps below. */
        if (value <= 15) { value = value * 10 + Int64(byte - b'0') }
        digits++
    }
    if (digits == 0) { return -1 }
    if (value > 15) { 15 } else { value }
}

/*
 * Search-suffix policy: canonical suffixes, the absolute-first dot threshold
 * and the ordered candidate list. The last `search`/`domain` directive of a
 * resolv.conf wins; unknown directives and invalid entries are ignored.
 */
public class DnsNamePolicy {
    /* Upstream bound on configured search suffixes. */
    public static let MaximumSearchDomains: Int64 = 16

    private let ownedSearchDomains: Array<String>
    /* Absolute-first threshold, zero through fifteen. */
    public let ndots: Int64
    /* Immutable snapshot identity used by cache keys and negative scoping. */
    internal let generation: Int64

    /*
     * Suffixes are canonicalized with the DNS name profile; an invalid suffix
     * is an argument error. Exact duplicates are removed in order.
     */
    public init(searchDomains!: Array<String> = Array<String>(), ndots!: Int64 = 1) {
        if (ndots < 0 || ndots > 15) {
            throw IllegalArgumentException("ndots must be between 0 and 15")
        }
        if (searchDomains.size > MaximumSearchDomains) {
            throw IllegalArgumentException("at most ${MaximumSearchDomains} search domains are permitted")
        }
        let canonical = ArrayList<String>()
        for (suffix in searchDomains) {
            let value = try {
                dnsCanonicalName(suffix)
            } catch (_: DnsWireError) {
                throw IllegalArgumentException("search domain is not a DNS name")
            }
            if (!canonical.contains(value)) { canonical.add(value) }
        }
        this.ownedSearchDomains = canonical.toArray()
        this.ndots = ndots
        this.generation = dnsPolicyGeneration.fetchAdd(1) + 1
    }

    /* Defensive copy of the canonical suffixes in configured order. */
    public prop searchDomains: Array<String> {
        get() { ownedSearchDomains.clone() }
    }

    /*
     * Reads bounded search/domain and ndots settings from a resolv.conf file.
     * Missing, unreadable, nonregular, oversized or non-UTF-8 files (and an
     * empty path) yield the default policy. Nameservers are not retained by
     * this policy: no function here sends a query.
     */
    public static func fromResolvConf(path!: String = "/etc/resolv.conf"): DnsNamePolicy {
        checkDnsPolicyPath(path, "resolv.conf")
        let contents = readDnsPolicyText(path)
        var search: Array<String> = Array<String>()
        var ndots: Int64 = 1
        for (line in contents.split("\n")) {
            let fields = splitDnsPolicyFields(line)
            if (fields.isEmpty()) { continue }
            match (fields[0]) {
                case "search" | "domain" =>
                    let parsed = ArrayList<String>()
                    let domainOnly = fields[0] == "domain"
                    for (index in 1..fields.size) {
                        if (parsed.size >= MaximumSearchDomains || (domainOnly && index > 1)) { break }
                        let suffix = try {
                            dnsCanonicalName(fields[index])
                        } catch (_: DnsWireError) {
                            continue
                        }
                        if (!parsed.contains(suffix)) { parsed.add(suffix) }
                    }
                    search = parsed.toArray()
                case "options" =>
                    for (field in fields) {
                        let value = dnsPolicyNdots(field)
                        if (value >= 0) { ndots = value }
                    }
                case _ => ()
            }
        }
        DnsNamePolicy(searchDomains: search, ndots: ndots)
    }

    /*
     * Ordered candidates for one host: the name itself first when it is
     * absolute (a trailing root dot or `absolute`) or has at least `ndots`
     * dots; then each search suffix in configured order; then the original
     * name if it was not already emitted. The result stays within the
     * MaximumSearchDomains bound, and the same name appears at most once.
     */
    public func candidates(host: String, absolute!: Bool = false): Array<String> {
        let canonical = dnsCanonicalName(host)
        if (absolute || (host.size > 0 && host[host.size - 1] == b'.')) {
            return [canonical]
        }
        var dots: Int64 = 0
        for (index in 0..canonical.size) {
            if (canonical[index] == b'.') { dots++ }
        }
        let result = ArrayList<String>()
        if (dots >= ndots) { result.add(canonical) }
        for (suffix in ownedSearchDomains) {
            if (result.size >= MaximumSearchDomains) { break }
            if (suffix == canonical) { continue }
            let candidate = canonical + "." + suffix
            if (!result.contains(candidate)) { result.add(candidate) }
        }
        if (!result.contains(canonical) && result.size < MaximumSearchDomains) { result.add(canonical) }
        result.toArray()
    }
}

/* One hosts-file line name and its canonical address. */
public struct DnsHostsEntry {
    public let name: String
    public let address: IPAddress

    internal let duplicates: Int64

    internal init(name: String, address: IPAddress, duplicates!: Int64 = 0) {
        this.name = name
        this.address = address
        this.duplicates = duplicates
    }
}

private class HostsCapture {
    let entries = ArrayList<DnsHostsEntry>()
    private let positions = HashMap<String, Int64>()

    func record(name: String, address: IPAddress): Unit {
        let identity = name + "\u{0}" + address.toString()
        if (let Some(index) <- positions.get(identity)) {
            let first = entries[index]
            entries[index] = DnsHostsEntry(first.name, first.address, duplicates: first.duplicates + 1)
        } else {
            positions[identity] = entries.size
            entries.add(DnsHostsEntry(name, address))
        }
    }
}

/** An immutable answer from a captured hosts file, never DNS or NSS.
 * The name is the canonical query, not a reverse lookup or CNAME. */
public struct HostsLookupResult {
    public let canonicalHost: String
    private let owned: Array<IPAddress>
    /** Repeated occurrences of the returned pairs before the capture cutoff. */
    public let duplicatesRemoved: Int64

    internal init(name: String, addresses: Array<IPAddress>, duplicates: Int64) {
        canonicalHost = name
        owned = addresses
        duplicatesRemoved = duplicates
    }

    /** Independent copy in file order; O(candidateCount). */
    public prop addresses: Array<IPAddress> { get() { owned.clone() } }
    public prop candidateCount: Int64 { get() { owned.size } }
    /** Static entries have no TTL. Replace the snapshot to refresh them. */
    public prop expiresAt: ?MonotonicInstant { get() { None } }
}

/*
 * Immutable `/etc/hosts` snapshot. Construction reads the file once; later
 * edits require a new snapshot, which is the upstream generation rule. Names
 * are canonical DNS names, addresses are canonical IP values, and the first
 * occurrence of a name/address pair wins within the 4096-entry bound.
 */
public class DnsHostsFile {
    /* Upstream bound on retained hosts entries. */
    public static let MaximumEntries: Int64 = 4096

    private let entries: Array<DnsHostsEntry>

    /*
     * Captures one hosts file. A missing or unusable file is an empty snapshot;
     * a relative or NUL-bearing path is an argument error.
     */
    public static func load(path!: String = "/etc/hosts"): DnsHostsFile {
        checkDnsPolicyPath(path, "hosts")
        let contents = readDnsPolicyText(path)
        let capture = HostsCapture()
        for (line in contents.split("\n")) {
            let fields = splitDnsPolicyFields(line)
            if (fields.size < 2) { continue }
            let address = match (IPAddress.tryParse(fields[0])) {
                case Some(value) => canonicalDnsPolicyAddress(value)
                case None => continue
            }
            for (index in 1..fields.size) {
                if (capture.entries.size >= MaximumEntries) {
                    return DnsHostsFile(capture.entries.toArray())
                }
                let name = try {
                    dnsCanonicalName(fields[index])
                } catch (_: DnsWireError) {
                    continue
                }
                capture.record(name, address)
            }
        }
        DnsHostsFile(capture.entries.toArray())
    }

    private init(entries: Array<DnsHostsEntry>) {
        this.entries = entries
    }

    /* Number of retained name/address pairs. */
    public prop entryCount: Int64 {
        get() { entries.size }
    }

    /*
     * Addresses for one canonical name in file order, filtered by family and
     * capped by `maxResults`. Exact duplicates keep their first position; an
     * empty answer means no retained address matches the name and family.
     */
    public func addresses(host: String, options!: DnsPolicyOptions = DnsPolicyOptions()): Array<IPAddress> {
        let (values, _, _) = select(checkedName(host), options)
        values
    }

    /** Local O(entryCount) scan. Invalid names are argument errors. DnsError
     * distinguishes an absent name from a known name with no matching family.
     * No I/O, cache or search expansion. Only returned pairs contribute counts. */
    public func lookup(host: String, options!: DnsPolicyOptions = DnsPolicyOptions()): HostsLookupResult {
        let name = checkedName(host)
        let (values, found, duplicates) = select(name, options)
        if (!found) { throw DnsError(DnsResolveReason.NameNotFound, "Name absent from hosts snapshot") }
        if (values.isEmpty()) { throw DnsError(DnsResolveReason.NoData, "No matching address family in hosts") }
        HostsLookupResult(name, values, duplicates)
    }

    /** Borrow the client's clock and DNS policy. Only an exact hosts miss
     * delegates the original query and options. The caller closes the client. */
    public func withDns(client: DnsClient): Resolver { HostsThenDns(this, client) }

    private func checkedName(host: String): String {
        try {
            dnsCanonicalName(host)
        } catch (_: DnsWireError) {
            throw IllegalArgumentException("hosts lookup needs a DNS name")
        }
    }

    private func select(name: String, options: DnsPolicyOptions): (Array<IPAddress>, Bool, Int64) {
        let result = ArrayList<IPAddress>()
        var found = false
        var duplicates = 0i64
        for (entry in entries) {
            if (entry.name != name) { continue }
            found = true
            if (!dnsPolicyFamilyMatches(entry.address, options.family)) { continue }
            result.add(entry.address)
            duplicates += entry.duplicates
            if (result.size == options.maxResults) { break }
        }
        (result.toArray(), found, duplicates)
    }
}

/*
 * Explicit resolver over one captured hosts snapshot. It never performs DNS:
 * a name that the snapshot does not hold fails with the `Other` I/O class and
 * a stated cause, so a caller cannot mistake it for a transport failure. This
 * is the resolver to select when a program must resolve only from a pinned
 * hosts file; it is not the system resolver.
 */
public class HostsFileResolver <: Resolver {
    private let hosts: DnsHostsFile
    private let clockValue: Clock

    public init(hosts: DnsHostsFile, clock!: Clock = SystemClock()) {
        this.hosts = hosts
        this.clockValue = clock
    }

    public prop clock: Clock { get() { clockValue } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        if (let Some(answer) <- exact(host, port, options)) { return answer }
        throw IOException(IOErrorKind.Other, 0, causes: [
            IllegalStateException("The hosts snapshot holds no address for the requested name")
        ])
    }

    internal func exact(host: String, port: UInt16, options: IOOptions): ?Array<IPSocketAddress> {
        if (host.isEmpty() || host.contains("\u{0}")) {
            throw IllegalArgumentException("A hosts lookup requires a nonempty host without NUL")
        }
        options.checkActive(clockValue)
        if (let Some(address) <- IPAddress.tryParse(host)) {
            return Some([IPSocketAddress(canonicalDnsPolicyAddress(address), port)])
        }
        let addresses = hosts.addresses(host)
        if (addresses.isEmpty()) { return None }
        Some(Array<IPSocketAddress>(addresses.size, { index => IPSocketAddress(addresses[index], port) }))
    }
}

private class HostsThenDns <: Resolver {
    private let localResolver: HostsFileResolver
    private let client: DnsClient

    init(hosts: DnsHostsFile, client: DnsClient) {
        localResolver = HostsFileResolver(hosts, clock: client.clock)
        this.client = client
    }

    public prop clock: Clock { get() { client.clock } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        if (let Some(answer) <- localResolver.exact(host, port, options)) { return answer }
        client.resolve(host, port, options: options)
    }
}
