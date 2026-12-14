package oros_http_loopback_example

import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1PoolPolicy, Http1Response, HttpCleartextAssembly, HttpClient,
    HttpDnsRoute, HttpMethod, HttpPoolRetirement, HttpRoute}
import oros.io.{EngineLimits, IOErrorKind, IOException, IOOptions}
import oros.net.Resolver
import oros.time.Clock
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.collection.ArrayList
import std.convert.Parsable
import std.net.IPSocketAddress

private let RetentionOrigin = "http://authority.example.test"
private let ResolverGenerations: Int64 = 64

private class RetainedResolver <: Resolver {
    private let target: IPSocketAddress
    private let time: Clock
    var calls: Int64 = 0

    init(target: IPSocketAddress, time: Clock) { this.target = target; this.time = time }
    public prop clock: Clock { get() { time } }
    func successor(): RetainedResolver { RetainedResolver(target, clock) }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        requireFixture("the physical endpoint replaced the logical authority",
            host == "authority.example.test" && port == 80u16)
        calls++
        [target]
    }
}

func qualifyResolverRetention(port: String): Int64 {
    let target = IPSocketAddress("127.0.0.1", UInt16.parse(port))
    spawnScoped {
        let streams = LinuxStreamEngine(limits: EngineLimits(65536, 8, ResolverGenerations))
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try { checkResolverRetention(net, target) } finally { net.shutdown() }
        } finally { streams.shutdown() }
    }.await()
    println("PASS http1 resolver retained ceiling")
    0
}

private func checkResolverRetention(net: LinuxNetworkEngine, target: IPSocketAddress): Unit {
    let original = RetainedResolver(target, net.clock)
    let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(original)))
    let policy = Http1PoolPolicy(maximumConnections: ResolverGenerations, maximumConnectionsPerOrigin: ResolverGenerations,
        maximumIdleConnections: 1, maximumWaiters: 0)
    let client = HttpClient(route, poolPolicy: Some(policy))
    let options = boundedOptions(net.clock, budget: 14 * Duration.second)
    let responses = ArrayList<Http1Response>()
    let retired = ArrayList<HttpPoolRetirement>()
    try {
        fillResolverGenerations(client, original, responses, retired, options)
        let rejected = RetainedResolver(target, net.clock)
        let refused = try { let _ = client.rotateResolver(rejected, side: HttpDnsRoute.Origin, options: options); false }
            catch (failure: IOException) { failure.kind == IOErrorKind.LimitExceeded && failure.transferred == 0 }
        requireFixture("publication changed the retained or active roster", refused && rejected.calls == 0 &&
            retired.all({ receipt => !receipt.isRetired }))
        readRetainedResponse(responses[0], 1, options)
        retired[0].awaitRetired(options: options)
        let replacement = client.rotateResolver(rejected, side: HttpDnsRoute.Origin, options: options)
        replacement.checkCleanup()
        requireFixture("refused publication consumed a generation", replacement.generation == 65u64 &&
            !replacement.previous.isRetired)
        let latest = requestRetention(client, 65, options)
        readRetainedResponse(latest, 65, options)
        requireFixture("replacement did not recover exactly once", rejected.calls == 1 && original.calls == 1)
        for (index in 1..responses.size) { readRetainedResponse(responses[index], index + 1, options) }
        for (receipt in retired) { receipt.awaitRetired(options: options) }
        replacement.previous.awaitRetired(options: options)
    } finally {
        for (response in responses) { response.close() }
        client.close(options: options)
    }
}

private func fillResolverGenerations(client: HttpClient, initial: RetainedResolver, responses: ArrayList<Http1Response>,
    retired: ArrayList<HttpPoolRetirement>, options: IOOptions): Unit {
    var resolver = initial
    for (generation in 1..=ResolverGenerations) {
        responses.add(requestRetention(client, generation, options))
        requireFixture("wrong resolver generation accepted", resolver.calls == 1)
        if (generation == ResolverGenerations) { return }
        resolver = resolver.successor()
        let change = client.rotateResolver(resolver, side: HttpDnsRoute.Origin, options: options)
        change.checkCleanup()
        requireFixture("retired before ownership returned", change.generation == UInt64(generation + 1) &&
            !change.previous.isRetired)
        retired.add(change.previous)
    }
}

private func requestRetention(client: HttpClient, generation: Int64, options: IOOptions): Http1Response {
    client.request("${RetentionOrigin}/generation/${generation}", Http1ClientRequest(HttpMethod("GET")), options: options)
}

private func readRetainedResponse(response: Http1Response, generation: Int64, options: IOOptions): Unit {
    try {
        requireFixture("retained response lost its actual peer bytes", response.head.status == 200u16 &&
            String.fromUtf8(readAll(response.body, options)) == "generation-${generation}")
    } finally { response.close(options: options) }
}
