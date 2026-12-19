package oros_dns_loopback

import oros.concurrent.spawnScoped
import oros.io.{IOException, IOOptions}
import oros.net.{DnsClient, DnsClientConfig, DnsError, DnsRecordType, DnsResolveReason, DnsWireError,
    DnsWireProblem, NetworkEventBuffer, NetworkEventKind, NetworkObserver, NetworkStage, NetworkTimeoutPolicy,
    NetworkTimeoutReason, dnsTypeCode, resolveEndpoints}
import oros.time.Clock
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxDnsTransactionIds, LinuxNetworkEngine}
import std.net.IPSocketAddress
import std.convert.Parsable

private func verifyTimeout(client: DnsClient, clock: Clock, server: IPSocketAddress, total: Bool,
    prefix!: ?Int64 = None): Unit {
    let duration = if (total) { 500 * Duration.millisecond } else { 6 * Duration.second }
    let budget = IOOptions(deadline: Some(clock.now() + duration))
    let events = NetworkEventBuffer()
    try {
        let _ = resolveEndpoints("peer.example.test.", 443, Some(client), NetworkTimeoutPolicy(),
            options: budget, observer: Some(NetworkObserver(events)))
        throw IllegalStateException("silent nameserver returned an answer")
    } catch (error: DnsError) {
        match (error.reason) {
            case DnsResolveReason.TimedOut => ()
            case _ => throw error
        }
        if (let Some(expected) <- prefix) {
            if (error.causes.size != 1) { throw IllegalStateException("DNS TCP timeout lost its I/O cause") }
            if (let Some(cause) <- (error.causes[0] as IOException) && cause.transferred == expected) { () }
            else { throw IllegalStateException("DNS TCP timeout lost the received frame prefix") }
        }
        let batch = events.drain()
        if (error.nameserver != Some(server) || batch.size != 2 || batch[0].attemptId.isNone() ||
            batch[0].attemptId != batch[1].attemptId) {
            throw IllegalStateException("DNS timeout lost its packet or observation identity")
        }
        match ((batch[1].kind, batch[1].timeoutReason, batch[1].timeoutStage)) {
            case (DnsCompleted, Some(TotalDeadline), None) where total => ()
            case (DnsCompleted, Some(StageLimit), Some(Dns)) where !total => ()
            case _ => throw IllegalStateException("DNS timeout attributed to the wrong cap")
        }
    }
}

private func verifyUdpRefusal(client: DnsClient, last: IPSocketAddress, options: IOOptions): Unit {
    try {
        let _ = client.query("peer.example.test", DnsRecordType.A, options: options)
        throw IllegalStateException("SERVFAIL and REFUSED were accepted")
    } catch (error: DnsError) {
        if (error.nameserver != Some(last)) { throw IllegalStateException("lost final responding DNS server") }
        match (error.reason) {
            case DnsResolveReason.TemporaryFailure => ()
            case _ => throw error
        }
    }
}

private func verifySilentFailover(client: DnsClient, clock: Clock): Unit {
    let until = clock.now() + 500 * Duration.millisecond
    let answer = client.query("peer.example.test", DnsRecordType.A, options: IOOptions(deadline: Some(until)))
    if (answer.records.size != 1 || answer.records[0].data() != [192u8, 0u8, 2u8, 44u8] || clock.now() >= until) {
        throw IllegalStateException("silent DNS attempt consumed the caller budget")
    }
}

main(args: Array<String>): Int64 {
    if (args.size != 2 && args.size != 3) { return 2 }
    let mode = args[1]
    if ((mode == "silent-server" || mode == "refused" || mode == "tcp-stage-failover") != (args.size == 3)) {
        return 2
    }
    let server = IPSocketAddress("127.0.0.1", UInt16.parse(args[0]))
    let nameservers = if (args.size == 3) {
        [server, IPSocketAddress("127.0.0.1", UInt16.parse(args[2]))]
    } else { [server] }
    spawnScoped {
        let streams = LinuxStreamEngine()
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                if (mode == "snapshot-close" || mode == "snapshot-cache" || mode == "caller-cancel") {
                    verifyObservation(net, server, mode, IOOptions(deadline: Some(net.clock.now() + 6 * Duration.second)))
                    return
                }
                let silent = mode == "silent-pass" || mode == "silent-server"
                let phaseLimited = mode == "deadline-stage" || mode == "tcp-stage-failover" || silent
                let queryTimeout = if (phaseLimited) { 1 * Duration.second } else { 6 * Duration.second }
                let passes: Int64 = if (mode == "silent-pass") { 2 } else { 1 }
                let config = DnsClientConfig(nameservers: nameservers, attempts: passes,
                    maximumMessageBytes: 512, queryTimeout: queryTimeout)
                let client = DnsClient(config: config, udp: { local => net.bindDatagram(local) },
                    tcp: net, ids: LinuxDnsTransactionIds(), clock: net.clock)
                let options = IOOptions(deadline: Some(net.clock.now() + 6 * Duration.second))
                try {
                    if (mode == "query-cache") {
                        verifyQueryCache(client, server, options)
                    } else if (silent) {
                        verifySilentFailover(client, net.clock)
                    } else if (mode == "refused") {
                        verifyUdpRefusal(client, nameservers[1], options)
                    } else if (mode == "deadline-stage" || mode == "deadline-total") {
                        verifyTimeout(client, net.clock, server, mode == "deadline-total")
                    } else if (mode == "tcp-body-total") {
                        verifyTimeout(client, net.clock, server, true, prefix: Some(3))
                    } else if (mode == "tcp-stage-failover") {
                        let answer = client.query("peer.example.test", DnsRecordType.A, options: options)
                        if (answer.records.size != 1 || answer.records[0].data() != [192u8, 0u8, 2u8, 44u8]) {
                            throw IllegalStateException("TCP stage expiry did not visit the alternate nameserver")
                        }
                    } else if (mode == "dual") {
                        let live = client.resolveName("peer.example.test", options: options)
                        if (!live.usedTcpFallback || live.servedFromCache || live.nameserver != Some(server) ||
                            live.addresses.size != 2 || live.addresses[0].toString() != "192.0.2.42" ||
                            live.addresses[1].toString() != "2001:db8::42" || live.expiresAt.isNone()) {
                            throw IllegalStateException("DNS live answer or transport provenance differs")
                        }
                        let cached = client.resolveName("peer.example.test", options: options)
                        if (cached.addresses != live.addresses || cached.expiresAt != live.expiresAt ||
                            !cached.servedFromCache || cached.nameserver.isSome() || cached.usedTcpFallback) {
                            throw IllegalStateException("DNS cache changed answers or restarted expiry")
                        }
                    } else if (mode == "alias") {
                        let first = client.resolveName("a.example.test", options: options)
                        if (first.addresses.size != 1 || first.addresses[0].toString() != "192.0.2.42") {
                            throw IllegalStateException("multi-hop alias answer differs")
                        }
                        let denied = try {
                            let _ = client.resolveName("b.example.test", options: options)
                            throw IllegalStateException("negative alias accepted")
                        } catch (error: DnsError) { error }
                        match (denied.reason) {
                            case DnsResolveReason.NameNotFound => ()
                            case _ => throw denied
                        }
                        let second = client.resolveName("a.example.test", options: options)
                        if (second.servedFromCache || second.addresses.size != 1 ||
                            second.addresses[0].toString() != "192.0.2.43") {
                            throw IllegalStateException("NXDOMAIN retained dependent alias")
                        }
                    } else if (mode == "types") {
                        /*
                         * Upstream `publicQueryEncodesEveryModeledRecordType`,
                         * through the public `DnsClient.query` against the live
                         * peer: nine queries, one per modeled type, each reply
                         * carrying no answer and echoing the transmitted type.
                         */
                        let types: Array<DnsRecordType> = [
                            DnsRecordType.A, DnsRecordType.AAAA, DnsRecordType.CNAME, DnsRecordType.SRV,
                            DnsRecordType.TXT, DnsRecordType.MX, DnsRecordType.PTR, DnsRecordType.SOA,
                            DnsRecordType.Unknown(65280)
                        ]
                        let expected: Array<Int64> = [1, 28, 5, 33, 16, 15, 12, 6, 65280]
                        for (index in 0..types.size) {
                            let answer = client.query("_service._tcp.example.test", types[index], options: options)
                            if (answer.answerCount != 0 || answer.records.size != 0) {
                                throw IllegalStateException("a modeled-type query was answered with records")
                            }
                            if (answer.questionCount != 1 || answer.questions.size != 1 ||
                                dnsTypeCode(answer.questions[0].recordType) != expected[index] ||
                                answer.questions[0].name != "_service._tcp.example.test") {
                                throw IllegalStateException("a modeled-type query lost its question identity")
                            }
                        }
                    } else if (mode == "wrong-tc") {
                        let answer = client.query("peer.example.test", DnsRecordType.A, options: options)
                        if (answer.records.size != 1 || answer.records[0].data() != [192u8, 0u8, 2u8, 42u8]) {
                            throw IllegalStateException("unrelated TC displaced subsequent UDP response")
                        }
                    } else {
                        try {
                            let _ = client.query("peer.example.test", DnsRecordType.A, options: options)
                            throw IllegalStateException("invalid TCP DNS response accepted")
                        } catch (error: DnsError) {
                            match (error.reason) {
                                case DnsResolveReason.SystemFailure => if (mode == "noise") { throw error }
                                case DnsResolveReason.TemporaryFailure => if (mode != "noise") { throw error }
                                case _ => throw error
                            }
                            if (error.nameserver != Some(server)) { throw IllegalStateException("DNS failure lost its peer") }
                            if ((mode == "repeat-tc" || mode == "wrong-id" || mode == "short-length") &&
                                error.causes.size != 1) { throw IllegalStateException("DNS TCP failure lost its cause") }
                            /*
                             * The rejected UDP datagram from the selected peer is
                             * still attributable: the codec exception that refused
                             * those exact bytes must survive on the public error
                             * rather than being dropped at classification time.
                             */
                            if (mode == "oversized" && error.causes.size != 0) {
                                throw IllegalStateException("oversized datagram invented a wire cause")
                            }
                            if (mode == "malformed") {
                                if (error.causes.size != 1 || !(error.causes[0] is DnsWireError)) {
                                    throw IllegalStateException("malformed datagram lost its exact wire cause")
                                }
                                let wire = (error.causes[0] as DnsWireError).getOrThrow()
                                match (wire.problem) {
                                    case DnsWireProblem.Malformed => ()
                                    case _ => throw IllegalStateException("retained wire cause is not Malformed")
                                }
                            }
                        }
                    }
                } finally { client.close() }
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
    }.await()
    println("PASS DNS ${mode}")
    0
}
