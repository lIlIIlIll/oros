package oros_config_http

import oros.concurrent.spawnScoped
import oros.http.{Http1BodyReader, Http1ClientRequest, HttpCleartextAssembly, HttpClient, HttpLimits, HttpMethod, HttpRoute}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{TcpConnection, TcpDialer}
import oros.time.Clock
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getStdOut
import std.net.IPSocketAddress

private let BodyMax: Int64 = 65536
private let ChunkBytes: Int64 = 4096
private let ExchangeTime = Duration.second * 15

// There is one application task and the counter is read only after it joins.
private class DialCount {
    var attempts: Int64 = 0
}

private class CountingDialer <: TcpDialer {
    private let inner: TcpDialer
    private let count: DialCount

    init(inner: TcpDialer, count: DialCount) {
        this.inner = inner
        this.count = count
    }

    public prop clock: Clock { get() { inner.clock } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        count.attempts++
        inner.connect(peer, options: options)
    }
}

private func budget(clock: Clock): IOOptions { IOOptions(deadline: Some(clock.now() + ExchangeTime)) }

private func reportIo(error: IOException): Int64 {
    let kind = if (error.kind == IOErrorKind.UnexpectedEof) { "UnexpectedEof" }
        else if (error.kind == IOErrorKind.TimedOut) { "TimedOut" }
        else { "io" }
    eprintln("error=${kind} transferred=${error.transferred}")
    3
}

private func reportRuntime(): Int64 {
    // Library diagnostics can contain the URL, target, or peer-controlled text.
    eprintln("error=protocol-or-transport")
    3
}

private func streamBody(body: Http1BodyReader, options: IOOptions): Int64 {
    let out = getStdOut()
    let buffer = Array<Byte>(ChunkBytes, repeat: 0)
    while (true) {
        let remaining = BodyMax - body.bodyBytesRead
        // EOF is meaningful only from a nonempty read. At the limit read one
        // decoded byte to distinguish exact completion from overflow.
        let want = if (remaining == 0) { 1 } else { remaining }
        let target = if (want >= buffer.size) { buffer } else { buffer.slice(0, want) }
        let count = try { body.read(target, options: options) }
        catch (error: IOException) {
            let status = reportIo(error)
            if (remaining > 0 && error.transferred > 0) {
                try {
                    out.write(target.slice(0, error.transferred))
                    out.flush()
                } catch (_: Exception) { eprintln("error=stdout") }
                catch (_: Error) { eprintln("error=stdout") }
            }
            return status
        }
        if (count == 0) { return 0 }
        if (remaining == 0) {
            eprintln("error=body-limit")
            return 4
        }
        out.write(if (count == target.size) { target } else { target.slice(0, count) })
        out.flush()
    }
    3
}

// Each layer owns one release. A later failure is visible but cannot replace
// the exit status of the original failure.
private func withCleanup(name: String, use: () -> Int64, release: () -> Unit): Int64 {
    var released = false
    let status = try { use() }
    catch (error: IOException) { reportIo(error) }
    catch (_: Exception) { reportRuntime() }
    catch (_: Error) { reportRuntime() }
    finally {
        try {
            release()
            released = true
            eprintln("closed=${name}")
        } catch (_: Exception) { eprintln("error=cleanup resource=${name}") }
        catch (_: Error) { eprintln("error=cleanup resource=${name}") }
    }
    if (!released && status == 0) { 3 } else { status }
}

private func exchange(client: HttpClient, clock: Clock, url: String): Int64 {
    let options = budget(clock)
    let response = client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
    withCleanup("response", { =>
        try {
            eprintln("status=${response.head.status}")
            streamBody(response.body, options)
        } catch (_: Exception) { reportRuntime() }
        catch (_: Error) { reportRuntime() }
        finally { eprintln("bodyBytesRead=${response.body.bodyBytesRead}") }
    }, { => response.release(options: budget(clock)); () })
}

private func fetch(settings: Settings, count: DialCount): Int64 {
    let streams = LinuxStreamEngine()
    withCleanup("streams", { =>
        let network = LinuxNetworkEngine(streams: streams)
        withCleanup("network", { =>
            let route = HttpRoute(HttpCleartextAssembly(CountingDialer(network, count)))
            // The application limits delivered bytes, not the declared size of a chunk.
            // The decoder still reads bounded blocks and retains all other default limits.
            let client = HttpClient(route, limits: HttpLimits(maxBodyBytes: Int64.Max), readSize: ChunkBytes)
            withCleanup("client", { => exchange(client, route.clock, settings.url) },
                { => client.close(options: budget(route.clock)) })
        }, { => network.shutdown() })
    }, { => streams.shutdown() })
}

main(argv: Array<String>): Int64 {
    let count = DialCount()
    try {
        let settings = match (settingsFrom(argv)) {
            case Some(found) => found
            case None =>
                eprintln("error=invalid-config")
                return 2
        }
        eprintln("sources origin=${settings.originSource} target=${settings.targetSource}")
        if (settings.secure) {
            eprintln("error=secure-route-unavailable")
            return 2
        }
        spawnScoped {
            try { fetch(settings, count) }
            catch (error: IOException) { reportIo(error) }
            catch (_: Exception) { reportRuntime() }
            catch (_: Error) { reportRuntime() }
        }.await()
    } catch (_: Exception) { reportRuntime() }
    catch (_: Error) { reportRuntime() }
    finally { eprintln("dials=${count.attempts}") }
}
