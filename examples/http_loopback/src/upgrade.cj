package oros_http_loopback_example

import oros.bytes.ByteView
import oros.http.{Http1ClientRequest, Http1StageTimeout, Http1UpgradeResult, HttpAssemblyErrorCode,
    HttpAssemblyException, HttpCleartextAssembly, HttpHeaders, HttpMethod, HttpOrigin,
    HttpUpgradedDuplex, upgradeHttp1}
import oros.io.{IOErrorKind, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{NetworkStage, NetworkTimeoutPolicy}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine

func fixtureUpgradeRequest(): Http1ClientRequest {
    let offered = HttpHeaders.builder().add("Connection", "keep-alive, Upgrade")
        .add("Upgrade", "demo/2, demo/3").add("Upgrade", "other").build()
    Http1ClientRequest(HttpMethod("GET"), headers: offered)
}

private func sendUpgrade(assembly: HttpCleartextAssembly, target: HttpOrigin, options: IOOptions): Http1UpgradeResult {
    upgradeHttp1(assembly.assemble(target, options: options), target, request: fixtureUpgradeRequest(), options: options)
}

private func checkSwitchedWire(tunnel: HttpUpgradedDuplex, options: IOOptions): Unit {
    let prefix = Array<Byte>(3, repeat: 0)
    readExactDirect(tunnel.reader, prefix, options: options)
    requireFixture("generic upgrade lost the first part of the protocol", prefix == [0u8, 0xffu8, 0x61u8])
    let selected = tunnel.readerWithStreamReadIdle(policy: NetworkTimeoutPolicy(streamReadIdle: Some(Duration.second)))
    let second = Array<Byte>(2, repeat: 0)
    readExactDirect(selected, second, options: options)
    requireFixture("borrowed reader replayed or skipped the prefetch", second == [0x62u8, 0x63u8])
    writeAllDirect(tunnel.writer, ByteView("hello"), options: options)
    requireFixture("generic upgrade did not retain the live TCP stream",
        String.fromUtf8(readAll(tunnel.reader, options)) == "following")
}

private func confirmRealSwitch(result: Http1UpgradeResult, options: IOOptions): Unit {
    match (result) {
        case Http1UpgradeResult.Upgraded(head, protocol, tunnel, interim) =>
            try {
                requireFixture("generic upgrade selected the wrong protocol", head.status == 101 && protocol == "DemO/3")
                requireFixture("generic upgrade lost the informational head", interim.size == 1 && interim[0].status == 103)
                checkSwitchedWire(tunnel, options)
            } finally { tunnel.close(options: options) }
        case Http1UpgradeResult.Refused(response) =>
            response.abort()
            throw IllegalStateException("switch was refused")
    }
}

private func confirmGenericRefusal(result: Http1UpgradeResult, options: IOOptions): Unit {
    match (result) {
        case Http1UpgradeResult.Refused(response) =>
            try {
                requireFixture("generic rejection lost its HTTP body",
                    response.head.status == 426 && String.fromUtf8(readAll(response, options)) == "denied")
            } finally { response.close(options: options) }
        case Http1UpgradeResult.Upgraded(_, _, tunnel, _) =>
            tunnel.abort()
            throw IllegalStateException("426 exported a tunnel")
    }
}

private func refuseWrongProtocol(assembly: HttpCleartextAssembly, target: HttpOrigin, options: IOOptions): Unit {
    try {
        match (sendUpgrade(assembly, target, options)) {
            case Http1UpgradeResult.Upgraded(_, _, tunnel, _) => tunnel.abort()
            case Http1UpgradeResult.Refused(response) => response.abort()
        }
    } catch (failure: HttpAssemblyException) {
        match (failure.code) { case HttpAssemblyErrorCode.UnsupportedUpgrade => return; case _ => throw failure }
    }
    throw IllegalStateException("the client did not reject an unoffered upgrade")
}

private func confirmGenericIdle(result: Http1UpgradeResult, options: IOOptions): Unit {
    match (result) {
        case Http1UpgradeResult.Upgraded(_, _, tunnel, _) =>
            try {
                let bounded = tunnel.readerWithStreamReadIdle(
                    policy: NetworkTimeoutPolicy(streamReadIdle: Some(160 * Duration.millisecond)))
                let scratch = Array<Byte>(1, repeat: 0)
                try { bounded.read(scratch, options: options) }
                catch (failure: Http1StageTimeout) {
                    if (let NetworkStage.StreamReadIdle <- failure.stage && failure.kind == IOErrorKind.TimedOut &&
                        failure.transferred == 0) { return }
                    throw failure
                }
                throw IllegalStateException("an idle real peer did not stop its reader")
            } finally { tunnel.close(options: options) }
        case Http1UpgradeResult.Refused(response) =>
            response.abort()
            throw IllegalStateException("idle switch was refused")
    }
}

func qualifyHttpUpgrade(url: String): Int64 {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let target = HttpOrigin.parse(url)
            let assembly = HttpCleartextAssembly(net)
            let options = boundedOptions(net.clock, budget: 7 * Duration.second)
            confirmRealSwitch(sendUpgrade(assembly, target, options), options)
            confirmGenericRefusal(sendUpgrade(assembly, target, options), options)
            refuseWrongProtocol(assembly, target, options)
            confirmGenericIdle(sendUpgrade(assembly, target, options), options)
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS http1-upgrade-interop")
    0
}
