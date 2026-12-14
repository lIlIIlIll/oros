package oros_http_loopback_example

import oros.http.{Http1ClientRequest, HttpCleartextAssembly, HttpClient, HttpMethod, HttpRetryPolicy, HttpRoute}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase, NetworkTimeoutPolicy, Resolver}
import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.net.IPSocketAddress

private class RetryBudgetResolver <: Resolver {
    private let manual: ManualClock
    private let endpoint: IPSocketAddress
    private let due: MonotonicInstant
    private let mode: String
    var calls = 0

    init(manual: ManualClock, endpoint: IPSocketAddress, due: MonotonicInstant, mode: String) {
        this.manual = manual
        this.endpoint = endpoint
        this.due = due
        this.mode = mode
    }

    public prop clock: Clock { get() { manual } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        requireFixture("DNS saw the wrong target or a restarted absolute deadline",
            host == "budget.example.test" && port == endpoint.port && options.deadline == Some(due))
        options.checkActive(clock)
        calls++
        if (mode != "redirect-expiry" && calls == 1) {
            manual.advance(75 * Duration.millisecond)
            throw NetworkIOException(NetworkPhase.Dns, NetworkErrorCode.TemporaryFailure, IOErrorKind.Other, 0)
        }
        if (calls == 2) { manual.advance(if (mode == "redirect-expiry") { 2 * Duration.second }
            else if (mode == "retry-expiry") { 30 * Duration.millisecond } else { Duration.Zero }) }
        options.checkActive(clock)
        [endpoint]
    }
}

private func driveRetryBudget(net: LinuxNetworkEngine, time: ManualClock, port: UInt16, mode: String): Unit {
    let total = if (mode == "retry-expiry") { 100 * Duration.millisecond } else { Duration.second }
    let deadline = time.now() + total
    let resolver = RetryBudgetResolver(time, IPSocketAddress("127.0.0.1", port), deadline, mode)
    let route = HttpRoute(HttpCleartextAssembly(net, NetworkTimeoutPolicy(dns: Some(5 * Duration.second)),
        resolver: Some(resolver)))
    let client = HttpClient(route)
    let request = Http1ClientRequest(HttpMethod("GET"))
    let options = IOOptions(deadline: Some(deadline))
    try {
        if (mode == "retry-success") {
            let response = client.request("http://budget.example.test:${port}/ready", request, options: options,
                retry: Some(HttpRetryPolicy()))
            requireFixture("recovered DNS lookup did not complete the exchange",
                response.head.status == 200 && String.fromUtf8(readAll(response.body, options)) == "ok")
            let _ = response.release(options: options)
        } else {
            let expired = try {
                if (mode == "redirect-expiry") {
                    let _ = client.requestFollowingRedirects("http://budget.example.test:${port}/start", request, options: options)
                } else {
                    let _ = client.request("http://budget.example.test:${port}/ready", request, options: options,
                        retry: Some(HttpRetryPolicy()))
                }
                false
            } catch (failure: IOException) { failure.kind == IOErrorKind.TimedOut && failure.transferred == 0 }
            requireFixture("second lookup did not time out against the original root",
                expired && time.now() - deadline >= Duration.Zero)
        }
        requireFixture("expected exactly two DNS lookups with the original deadline", resolver.calls == 2)
    } finally { client.close() }
}

func qualifyRetryBudget(port: String, mode: String): Int64 {
    let time = ManualClock()
    let streams = LinuxStreamEngine(clock: time)
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try { driveRetryBudget(net, time, UInt16.parse(port), mode) } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS http1-retry-budget-${mode}")
    0
}
