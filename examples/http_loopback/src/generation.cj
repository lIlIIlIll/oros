package oros_http_loopback_example

import oros.http.{Http1ClientRequest, Http1PoolPolicy, Http1Release, HttpAssemblyException, HttpCleartextAssembly,
    HttpClient, HttpMethod, HttpPoolRetirementMode, HttpRoute}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine

private func testGenerationBody(client: HttpClient, url: String, mode: HttpPoolRetirementMode, options: IOOptions): Unit {
    let request = Http1ClientRequest(HttpMethod("GET"))
    let response = client.request(url + "/old", request, options: options)
    try {
        requireFixture("expected the real old response", response.head.status == 200)
        let receipt = client.retireGeneration(mode, options: options)
        let rejected = try {
            client.request(url + "/forbidden", request, options: options).abort()
            false
        } catch (_: HttpAssemblyException) { true }
        requireFixture("sealed generation accepted another request", rejected)
        if (mode == HttpPoolRetirementMode.Graceful) {
            requireFixture("graceful retirement reclaimed the active TCP connection", !receipt.isRetired)
            requireFixture("old body did not finish", String.fromUtf8(readAll(response, options)) == "old-data")
            requireFixture("the old connection was placed back in idle",
                response.release(options: options) == Http1Release.Discarded)
        } else {
            let stored: Array<Byte> = [b'X', b'Y']
            let stopped = try { response.body.read(stored, options: options); false }
                catch (failure: IOException) { failure.kind == IOErrorKind.Closed && failure.transferred == 0 }
            requireFixture("security replacement delivered old payload", stopped && stored == [b'X', b'Y'])
        }
        receipt.awaitRetired(options: options)
        requireFixture("generation changed its receipt", receipt.isRetired &&
            refEq(receipt, client.retireGeneration(mode, options: options)))
    } finally { response.close(options: options) }
}

func qualifyHttpGeneration(url: String, modeName: String): Int64 {
    let mode = match (modeName) {
        case "graceful" => HttpPoolRetirementMode.Graceful
        case "security" => HttpPoolRetirementMode.SecurityReplacement
        case _ => throw IllegalArgumentException("expected graceful or security generation")
    }
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let policy = Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
                maximumIdleConnections: 1, maximumWaiters: 1)
            let client = HttpClient(HttpRoute(HttpCleartextAssembly(net)), poolPolicy: Some(policy))
            let options = boundedOptions(net.clock, budget: 8 * Duration.second)
            try { testGenerationBody(client, url, mode, options) }
            finally { client.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS http1-generation-${modeName}")
    0
}
