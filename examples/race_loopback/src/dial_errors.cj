package oros_race_loopback

import oros.bytes.ByteView
import oros.concurrent.CancellationSource
import oros.io.{IOErrorKind, IOException, IOOptions, writeAllDirect}
import oros.net.{NetworkEventBuffer, NetworkEventKind, NetworkEventOutcome, NetworkIOException, NetworkObserver,
    ConnectRaceFailure, SocketEndpoint, SocketFailureStage, SocketOperation, TcpConnector, buildAttemptPlan,
    connectRacing, connectResolved}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.{getStdIn, getStdOut}
import std.net.IPSocketAddress

func qualifyDialError(endpoint: IPSocketAddress): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 1)
        try {
            checkStoppedDialHasNoEndpointClassification(net, endpoint)
            let buffer = NetworkEventBuffer()
            let observer = NetworkObserver(buffer)
            let options = IOOptions().withTimeout(6 * Duration.second, net.clock)
            try {
                let unexpected = connectResolved(net, [endpoint], options: options, observer: Some(observer))
                unexpected.views.direct.abort()
                throw IllegalStateException("A bound, non-listening port accepted a connection")
            } catch (error: NetworkIOException) {
                match ((error.phase, error.code)) {
                    case (TcpConnect, ConnectRefused) => ()
                    case _ => throw error
                }
                if (error.kind != IOErrorKind.Other || error.nativeStatus != 111 || error.transferred != 0) { throw error }
                let location = error.endpoints.getOrThrow()
                if (let Some(SocketEndpoint.Internet(target)) <- location.attemptedRemote && target == endpoint &&
                    location.attemptedLocal.isNone() && location.observedLocal.isNone() && location.observedRemote.isNone()) {
                    ()
                } else { throw IllegalStateException("Dial target was missing or presented as an observed peer") }
            }
            let failed = buffer.drain()
            if (failed.size != 2 || !match ((failed[1].kind, failed[1].outcome, failed[1].errorCode, failed[1].phase)) {
                case (NetworkEventKind.ConnectAttemptCompleted, NetworkEventOutcome.Failed, Some(ConnectRefused), Some(TcpConnect)) => true
                case _ => false
            }) { throw IllegalStateException("The observer lost the source of the connection refusal") }
            checkRefusalStages(net, endpoint, options)
            getStdOut().write("REFUSED\n".toArray())
            let permission = Array<Byte>(1, repeat: 0)
            if (getStdIn().read(permission) != 1 || permission[0] != b'1') { throw IllegalStateException("Missing peer readiness") }
            let connector = TcpConnector(net, observer: Some(observer))
            let successor = connector.connect(endpoint.address.toString(), endpoint.port, options: options).views.direct
            try {
                let succeeded = buffer.drain()
                if (succeeded.size != 4 || !match ((succeeded[0].kind, succeeded[0].outcome,
                    succeeded[2].kind, succeeded[2].outcome)) {
                    case (NetworkEventKind.DnsCompleted, NetworkEventOutcome.NotExecuted,
                        NetworkEventKind.ConnectAttemptCompleted, NetworkEventOutcome.Succeeded) => true
                    case _ => false
                }) { throw IllegalStateException("The numeric route emitted the wrong DNS or TCP outcome") }
                let handoff = succeeded[3]
                if (!match ((handoff.kind, handoff.outcome, handoff.phase)) {
                    case (NetworkEventKind.TcpConnected, NetworkEventOutcome.Succeeded, Some(TcpConnect)) =>
                        handoff.attemptId == succeeded[2].attemptId && handoff.connectionId.isSome() &&
                            handoff.connectionId != handoff.attemptId
                    case _ => false
                }) { throw IllegalStateException("The successful TCP handoff lost its independent observation") }
                for (event in succeeded) {
                    if (event.connectionId != handoff.connectionId || event.errorCode.isSome()) {
                        throw IllegalStateException("The successor route lost correlation or inherited a previous error")
                    }
                }
                writeAllDirect(successor.writer.getOrThrow(), ByteView("live"), options: options)
            } finally { successor.close(options: options) }
            println("PASS dial-error")
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func checkRefusalStages(net: LinuxNetworkEngine, endpoint: IPSocketAddress, options: IOOptions): Unit {
    let ordered = try {
        connectResolved(net, [endpoint, endpoint], options: options).views.direct.abort()
        throw IllegalStateException("Unexpected successful sequential dial")
    } catch (error: NetworkIOException) { error }
    let causes = ordered.causes
    if (causes.size != 2 || refEq(causes[0], causes[1])) {
        throw IllegalStateException("Sequential failure lost an attempt")
    }
    let race = try {
        connectRacing(net, buildAttemptPlan([endpoint]), options: options).connection.views.direct.abort()
        throw IllegalStateException("Unexpected successful racing dial")
    } catch (error: ConnectRaceFailure) { error }
    let attempts = race.attempts
    if (!race.allCandidatesFailed || attempts.size != 1) { throw race }
    let failures: Array<Exception> = [ordered, causes[0], causes[1], attempts[0].error.getOrThrow()]
    for (item in failures) {
        let failure = (item as NetworkIOException) ?? throw item
        if (let Some(detail) <- failure.socketFailure && detail.stage == SocketFailureStage.Connecting &&
            detail.operation == SocketOperation.Connect && detail.cause.nativeStatus == 111 &&
            let Some(SocketEndpoint.Internet(target)) <- failure.endpoints.getOrThrow().attemptedRemote &&
            target == endpoint && failure.nativeStatus == 111 && failure.transferred == 0) {
            continue
        }
        throw failure
    }
}

private func checkStoppedDialHasNoEndpointClassification(net: LinuxNetworkEngine, endpoint: IPSocketAddress): Unit {
    let stop = CancellationSource()
    stop.cancel()
    try { net.connect(endpoint, options: IOOptions(token: stop.token)).views.direct.abort() }
    catch (failure: IOException) {
        if (failure.kind == IOErrorKind.Cancelled && failure.transferred == 0 && failure.nativeStatus == 0 &&
            !(failure is NetworkIOException)) { return }
        throw failure
    }
    throw IllegalStateException("Stopped dial acquired a TCP transport")
}
