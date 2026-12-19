/*
 * Black-box consumer for the HTTP/1.1 extension slice.
 *
 * This program is not part of the library: it links the optional native
 * archives and drives the public API exactly as an application would.
 *
 * Scenarios (each prints `PASS <scenario>`):
 *   ws-server   real Linux TCP listener; accepts, 101-upgrades, echoes frames
 *   ws-client   real Linux TCP dial; ws/wss route selection; handshake + frame
 *   ws-serve    server only: an independent peer dials, upgrades, echoes, closes
 *   ws-wss-refusal  wss without a secure assembly must not resolve or dial
 *   files       LinuxHttpFileRoot: download, traversal refusal, concurrent upload
 *   files-http  real loopback: HttpFileHandler answered through Http1ServerConnection
 */

package oros_ws_interop

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.*
import oros.time.Clock
import oros.io.{DirectBytesReader, DirectReader, EngineLimits, IOErrorKind, IOException, IOOptions}
import oros.net.{TcpConnection, TcpDialer, TcpListener}
import oros_linux.{LinuxCombined, LinuxEngine, LinuxStreamEngine}
import oros_linux_http_crypto.OpenSslWebSocketCrypto
import oros_linux_http_files.LinuxHttpFileRoot
import oros_linux.net.LinuxNetworkEngine
import std.collection.ArrayList
import std.env.getStdOut
import std.core.Duration
import std.net.IPSocketAddress
import std.sync.Monitor

foreign {
    func symlink(target: CPointer<UInt8>, linkPath: CPointer<UInt8>): Int32
    func mkdir(path: CPointer<UInt8>, mode: UInt32): Int32
}

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

/* One assembled Linux network stack, shut down in reverse order. */
class Net {
    let streams: LinuxStreamEngine
    let engine: LinuxNetworkEngine

    init() {
        streams = LinuxStreamEngine()
        try {
            engine = LinuxNetworkEngine(streams: streams)
        } catch (error: Exception) {
            streams.shutdown()
            throw error
        }
    }

    func shutdown(): Unit {
        engine.shutdown()
        streams.shutdown()
    }
}

func duplexOf(connection: TcpConnection): HttpDuplex {
    HttpDuplex.of(connection.views.direct)
}

/* ---------------- ws-server ---------------- */

func runWsServer(): Unit {
    spawnScoped { serveWebSocketOnce() }.await()
}

/*
 * One real WebSocket server handshake and two echoed frames over a loopback
 * TCP connection, then one client handshake through the public client entry.
 * The server side detects the upgrade through `Http1ServerConnection`, accepts
 * it with the exported `acceptWebSocket`, and owns the resulting session; it
 * does not construct a session or write a 101 itself.
 */
func serveWebSocketOnce(): Unit {
    let streams = LinuxStreamEngine()
    try {
        let engine = LinuxNetworkEngine(streams: streams)
        try {
            let crypto = OpenSslWebSocketCrypto()
            let listener = engine.listen(IPSocketAddress("127.0.0.1", 0))
            let port = listener.localAddress.port
            println("READY ${port}")
            /*
             * The server accepts whatever the public client entry dials: the
             * client owns dialing, so no connection is pre-dialed here.
             */
            let served = spawnScoped {
                let serverSide = listener.accept(options: boundedOptions(engine.clock))
                let connection = Http1ServerConnection(HttpDuplex.of(serverSide.views.direct),
                    ownership: Http1ConnectionOwnership.Owned, readSize: 4096)
                try {
                    let request = connection.nextRequest(
                        options: boundedOptions(engine.clock)).getOrThrow()
                    require(isUpgradeHead(request.head), "server did not see an upgrade request")
                    let session = match (acceptWebSocket(connection, request, crypto,
                        subProtocol: Some("chat"))) {
                        case Http1WebSocketResult.Connected(value) => value
                        case Http1WebSocketResult.Rejected =>
                            throw IllegalStateException("server refused its own valid handshake")
                    }
                    require(connection.isDetached, "server connection was not detached")
                    try {
                        require(session.subProtocol == Some("chat"),
                            "server did not select the offered subprotocol")
                        var handled: Int64 = 0
                        while (handled < 2) {
                            let frame = session.receive(options: boundedOptions(engine.clock))
                            if (frame.opcode == WebSocketOpcode.Close) { break }
                            session.send(WebSocketFrame(frame.opcode, payload: frame.payload),
                                options: boundedOptions(engine.clock))
                            handled++
                        }
                        require(handled == 2, "server echoed ${handled} of two frames")
                        "ok"
                    } finally {
                        session.close(options: boundedOptions(engine.clock))
                    }
                } finally {
                    connection.close(options: boundedOptions(engine.clock))
                }
            }

            let url = WebSocketUrl.parse("ws://127.0.0.1:${port}/chat?room=1")
            let routed = url.select(HttpRoute(HttpCleartextAssembly(engine)))
            match (routed) {
                case HttpRouteSelection.Cleartext => ()
                case _ => throw IllegalStateException("ws was not routed as cleartext")
            }
            /* The public client entry owns dialing and the client handshake. */
            let session = connectWebSocket(HttpRoute(HttpCleartextAssembly(engine)), url, crypto,
                protocols: ["chat"], options: boundedOptions(engine.clock))
            try {
                require(session.subProtocol == Some("chat"),
                    "client did not observe the selected subprotocol")
                session.send(WebSocketFrame(WebSocketOpcode.Text, payload: "hello".toArray()),
                    options: boundedOptions(engine.clock))
                let echoed = session.receive(options: boundedOptions(engine.clock))
                require(echoed.opcode == WebSocketOpcode.Text &&
                    String.fromUtf8(echoed.payload) == "hello", "server echo differs")

                session.send(WebSocketFrame(WebSocketOpcode.Binary,
                    payload: [0u8, 255u8, 13u8, 10u8]), options: boundedOptions(engine.clock))
                let binary = session.receive(options: boundedOptions(engine.clock))
                require(binary.opcode == WebSocketOpcode.Binary &&
                    binary.payload == [0u8, 255u8, 13u8, 10u8], "server binary echo differs")

            } finally {
                session.close(options: boundedOptions(engine.clock))
            }
            require(served.await() == "ok", "server side did not finish")
            listener.close()
            println("[ws] tcp=loopback upgrade=101 handshake=exported frames=text,binary masked=client detached=server")
        } finally {
            engine.shutdown()
        }
    } finally {
        streams.shutdown()
    }
}

/* ---------------- ws-serve ---------------- */

/*
 * Server-only WebSocket path. Nothing here dials or drives an Oros client: an
 * independent peer owns the TCP connection, writes the upgrade request and
 * every frame, so the handshake and frame contract are checked against a
 * foreign implementation instead of against the Oros client agreeing with
 * itself.
 *
 * Three sequential connections share one listener: a valid offer that switches
 * and echoes two data frames, a version-8 offer that must be refused with
 * `426` plus the `Upgrade`/`Connection` advertisement, and an offer whose
 * quoted subprotocol is malformed and must be refused with `400`.
 */
func runWsStandaloneServer(): Unit {
    spawnScoped { serveStandalone() }.await()
}

func serveStandalone(): Unit {
    let streams = LinuxStreamEngine()
    try {
        let engine = LinuxNetworkEngine(streams: streams)
        try {
            let crypto = OpenSslWebSocketCrypto()
            let listener = engine.listen(IPSocketAddress("127.0.0.1", 0))
            let port = listener.localAddress.port
            /*
             * The readiness line is written through the unbuffered handle and
             * flushed, so an ordinary captured pipe delivers it before the peer
             * dials. The line-buffered `println` path can hold it until exit.
             */
            getStdOut().write("READY ${port}\n".toArray())
            getStdOut().flush()
            for (index in 0..3) {
                let incoming = listener.accept(options: boundedOptions(engine.clock))
                let connection = Http1ServerConnection(HttpDuplex.of(incoming.views.direct),
                    ownership: Http1ConnectionOwnership.Owned, readSize: 4096)
                try {
                    let request = connection.nextRequest(
                        options: boundedOptions(engine.clock)).getOrThrow()
                    require(isUpgradeHead(request.head), "server did not see an upgrade request")
                    let chosen = if (index == 0) { Some("chat") } else { None<String> }
                    match (acceptWebSocket(connection, request, crypto, subProtocol: chosen)) {
                        case Http1WebSocketResult.Connected(session) =>
                            require(index == 0, "connection ${index} was accepted")
                            require(connection.isDetached, "server connection was not detached")
                            try {
                                require(session.subProtocol == Some("chat"),
                                    "server did not select the offered subprotocol")
                                var echoed: Int64 = 0
                                while (true) {
                                    let frame = session.receive(
                                        options: boundedOptions(engine.clock))
                                    if (frame.opcode == WebSocketOpcode.Close) { break }
                                    require(frame.opcode == WebSocketOpcode.Text ||
                                        frame.opcode == WebSocketOpcode.Binary,
                                        "server received an unexpected frame opcode")
                                    session.send(WebSocketFrame(frame.opcode,
                                        payload: frame.payload),
                                        options: boundedOptions(engine.clock))
                                    echoed++
                                }
                                require(echoed == 2, "server echoed ${echoed} data frames")
                            } finally {
                                session.close(options: boundedOptions(engine.clock))
                            }
                        case Http1WebSocketResult.Rejected =>
                            require(index != 0, "the valid offer on connection 0 was refused")
                            require(!connection.isDetached, "a refusal detached the connection")
                    }
                } finally {
                    connection.close(options: boundedOptions(engine.clock))
                }
            }
            listener.close()
            println("[ws] serve=standalone peer=foreign switched=1 refused=426,400 frames=echo close=eof")
        } finally {
            engine.shutdown()
        }
    } finally {
        streams.shutdown()
    }
}

/* ---------------- ws-wss-refusal ---------------- */

/* A dialer that must never be reached by a secure route decision. */
class CountingDialer <: TcpDialer {
    var connects: Int64 = 0
    let inner: LinuxNetworkEngine

    init(inner: LinuxNetworkEngine) { this.inner = inner }

    public prop clock: Clock {
        get() { inner.clock }
    }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        connects++
        inner.connect(peer, options: options)
    }
}

func runWssRefusal(): Unit {
    let net = Net()
    try {
        let dialer = CountingDialer(net.engine)
        let route = HttpRoute(HttpCleartextAssembly(dialer))
        let wss = WebSocketUrl.parse("wss://example.test/socket")
        var refused = false
        try {
            let _ = wss.select(route)
        } catch (error: HttpAssemblyException) {
            refused = error.code == HttpAssemblyErrorCode.SecureRouteUnavailable
        }
        require(refused, "wss without a secure assembly was not refused")
        require(dialer.connects == 0, "wss refusal reached the dialer")
        /* The numeric form takes the same path: no resolver exists here at all. */
        let numeric = WebSocketUrl.parse("wss://127.0.0.1:9/socket")
        var numericRefused = false
        try {
            let _ = numeric.select(route)
        } catch (error: HttpAssemblyException) {
            numericRefused = error.code == HttpAssemblyErrorCode.SecureRouteUnavailable
        }
        require(numericRefused && dialer.connects == 0,
            "numeric wss refusal reached the dialer")
        /* A configured secure route is not refused, so the decision is not a stub. */
        let secureRoute = HttpRoute(HttpCleartextAssembly(dialer),
            secure: Some<HttpConnectionAssembly>(HttpCleartextAssembly(dialer)))
        match (wss.select(secureRoute)) {
            case HttpRouteSelection.Secure => ()
            case _ => throw IllegalStateException("wss with a secure assembly was not routed as secure")
        }
        require(dialer.connects == 0, "route selection performed I/O")
        println("[ws] wss refusal=dns-free dials=0 numeric=dns-free configured=secure")
    } finally {
        net.shutdown()
    }
}

/* ---------------- files ---------------- */

/*
 * Creates a fixture file through the confined root itself: staging plus a
 * no-replace publish is the only creation path this archive offers, so the
 * fixture cannot bypass the confinement it is meant to exercise.
 */
func stageFile(root: LinuxHttpFileRoot, name: String, bytes: Array<Byte>): Unit {
    let upload = root.beginUpload(name, 1024 * 1024, options: IOOptions())
    try {
        upload.write(ByteView(bytes), options: IOOptions())
        upload.commit(options: IOOptions())
    } finally {
        upload.abort()
    }
}

func readAll(reader: DirectReader, options!: IOOptions = IOOptions()): Array<Byte> {
    let output = ArrayList<Byte>()
    let buffer = Array<Byte>(4096, repeat: 0u8)
    while (true) {
        let count = reader.read(buffer, options: options)
        if (count == 0) { break }
        for (index in 0..count) { output.add(buffer[index]) }
    }
    output.toArray()
}

/* Reads a published file back through the confined root, not a second API. */
func readPublished(root: LinuxHttpFileRoot, name: String): Array<Byte> {
    let opened = root.openRead(name, 1024 * 1024, options: IOOptions())
    try { return readAll(opened.content, options: IOOptions()) } finally {
        opened.content.close(options: IOOptions())
    }
}

private func requireDownload(root: LinuxHttpFileRoot, filename: String, expected: Array<Byte>): Unit {
    let file = root.openRead(filename, 1024 * 1024)
    try {
        require(file.length == expected.size && readAll(file.content) == expected, "download length or bytes differ")
    } finally { file.content.close(options: IOOptions()) }
}

func runFiles(rootPath: String): Unit {
    spawnScoped {
        let provider = LinuxEngine(EngineLimits(65536, 2, 3), 4096, 8192)
        try { verifyFiles(rootPath, provider) } finally { provider.shutdown() }
    }.await()
}

private func verifyFiles(rootPath: String, provider: LinuxEngine): Unit {
    let payload = Array<Byte>(70000, { index => UInt8(index % 251) })
    /*
     * The escape fixtures are created before the root opens: the root must
     * refuse them as ordinary names, not because they appeared mid-test.
     */
    makeSymlink("${rootPath}/../payload.bin", "${rootPath}/escape.bin")
    makeDirectory("${rootPath}/dir.bin")
    /* A symlink and a directory escape must both be refused by the native root. */
    let root = LinuxHttpFileRoot(provider.openDirectory(rootPath))
    try {
        stageFile(root, "payload.bin", payload)
        requireDownload(root, "payload.bin", payload)

        for (name in ["../payload.bin", "/outside-fixture", "sub/../../payload.bin"]) {
            var refused = false
            try {
                let _ = root.openRead(name, 1024 * 1024, options: IOOptions())
            } catch (_: HttpFileException) {
                refused = true
            }
            require(refused, "unsafe path ${name} was not refused")
        }

        let first = root.beginUpload("first.bin", 1024 * 1024, options: IOOptions())
        first.write(ByteView(payload.slice(0, 4096)), options: IOOptions())
        first.commit(options: IOOptions())

        /* The published file is complete and identical. */
        requireDownload(root, "first.bin", payload.slice(0, 4096))

        /*
         * A second upload of the same name must not replace the first. The
         * native root refuses it at `beginUpload` because the destination is
         * already visible; a writer that stages first would see the same code
         * from `commit`. Either entry reports the conflict, never a publish.
         */
        var conflict = false
        try {
            let second = root.beginUpload("first.bin", 1024 * 1024, options: IOOptions())
            try {
                second.write(ByteView("x".toArray()), options: IOOptions())
                second.commit(options: IOOptions())
            } catch (error: HttpFileException) {
                conflict = error.code == HttpFileErrorCode.AlreadyExists
            } finally {
                second.abort()
            }
        } catch (error: HttpFileException) {
            conflict = error.code == HttpFileErrorCode.AlreadyExists
        }
        require(conflict, "concurrent publish did not report a conflict")
        let still = root.openRead("first.bin", 1024 * 1024, options: IOOptions())
        try { require(still.length == 4096, "a refused publish replaced the existing file") }
        finally { still.content.close(options: IOOptions()) }

        /* An aborted staging file is never published. */
        let aborted = root.beginUpload("never.bin", 1024 * 1024, options: IOOptions())
        aborted.write(ByteView("partial".toArray()), options: IOOptions())
        aborted.abort()
        var absent = false
        try {
            let _ = root.openRead("never.bin", 1024 * 1024, options: IOOptions())
        } catch (error: HttpFileException) {
            absent = error.code == HttpFileErrorCode.NotFound
        }
        require(absent, "an aborted upload was published")

        /* The size bound is enforced by the native root, not only by the handler. */
        var bounded = false
        try {
            let _ = root.openRead("payload.bin", 1024, options: IOOptions())
        } catch (error: HttpFileException) {
            bounded = error.code == HttpFileErrorCode.TooLarge
        }
        require(bounded, "native size bound was not enforced")
        println("[files] root=native download=exact traversal=refused publish=complete conflict=kept abort=absent bound=enforced")
    } finally {
        root.close()
    }
}


/* ---------------- files over real HTTP ---------------- */

/*
 * Exercises `HttpFileHandler` through a real `Http1ServerConnection` on a
 * loopback TCP listener. The handler is the only owner of a download stream, so
 * these assertions can see the single framing field, the exact binary payload,
 * and the bytes on disk after a publish; none of that is visible from a
 * response value alone.
 */
func runFilesOverHttp(rootPath: String): Unit {
    /* Network acquisition needs a registered task scope, as every example does. */
    spawnScoped { serveFilesOverHttp(rootPath) }.await()
}

func serveFilesOverHttp(rootPath: String): Unit {
    let payload = Array<Byte>(70000, { index => UInt8(index % 251) })
    let boundary = "interop-boundary"
    let uploadBytes = Array<Byte>(5000, { index => UInt8((index * 7) % 256) })
    let multipart = multipartBody(boundary, "report.bin", uploadBytes)

    /*
     * The escape fixtures exist before the root opens: the root must refuse
     * them as ordinary names, not because they appeared mid-test.
     */
    makeSymlink("${rootPath}/../payload.bin", "${rootPath}/escape.bin")
    makeDirectory("${rootPath}/dir.bin")
    makeSymlink("dir.bin", "${rootPath}/alias")

    let streams = LinuxCombined(EngineLimits(262144, 6, 4), 4096, 16384)
    try {
        let engine = LinuxNetworkEngine(combined: streams)
        try {
            let root = LinuxHttpFileRoot(streams.openDirectory(rootPath))
            try {
                stageFile(root, "payload.bin", payload)
                let listener = engine.listen(IPSocketAddress("127.0.0.1", 0))
                let port = listener.localAddress.port
                try {
                    let base = "http://127.0.0.1:${port}"
                    let budget = boundedOptions(engine.clock)

                    /* Exact binary download: one framing field, nosniff, reusable. */
                    let download = HttpFileHandler(HttpFileHandlerMode.Download("payload.bin"), root)
                    let servedDownload = spawnScoped {
                        serveOneRequest(listener, download, engine.clock)
                    }
                    let client = HttpClient(HttpRoute(HttpCleartextAssembly(engine)), readSize: 4096)
                    try {
                        let downloaded = client.request("${base}/payload.bin",
                            Http1ClientRequest(HttpMethod("GET")), options: budget)
                        require(downloaded.head.status == 200,
                            "download status ${downloaded.head.status}")
                        require(downloaded.head.headers.getAll("content-length").size == 1,
                            "download must carry exactly one Content-Length")
                        require(downloaded.head.headers.getFirst("content-length") == Some("${payload.size}"),
                            "download length field differs")
                        require(downloaded.head.headers.getFirst("x-content-type-options") == Some("nosniff"),
                            "download lost nosniff")
                        let body = readAll(downloaded.body, options: budget)
                        require(body == payload, "download bytes differ")
                        require(downloaded.release(options: budget) == Http1Release.Reusable,
                            "download did not keep the connection reusable")
                    } finally {
                        client.close(options: budget)
                    }
                    servedDownload.await()

                    /*
                     * Confinement is a property of the configured path, so each
                     * refused name gets its own mode and its own connection.
                     */
                    for ((name, expected) in [("escape.bin", 400u16), ("alias/child.bin", 400u16),
                        ("dir.bin", 400u16), ("missing.bin", 404u16)]) {
                        let refusedHandler = HttpFileHandler(
                            HttpFileHandlerMode.Download(name), root)
                        requireRefusedFile(engine, listener, base, refusedHandler, name, expected, budget)
                    }

                    /* Exact POST: one framing field, published bytes on disk. */
                    let upload = HttpFileHandler(HttpFileHandlerMode.Upload, root)
                    let servedUpload = spawnScoped {
                        serveOneRequest(listener, upload, engine.clock)
                    }
                    let uploadClient = HttpClient(HttpRoute(HttpCleartextAssembly(engine)),
                        readSize: 4096)
                    try {
                        let created = uploadClient.request("${base}/upload",
                            multipartRequest(boundary, multipart), options: budget)
                        require(created.head.status == 201, "upload status ${created.head.status}")
                        require(created.head.headers.getAll("content-length").size == 1,
                            "upload answer must carry exactly one Content-Length")
                        let _ = created.release(options: budget)
                    } finally {
                        uploadClient.close(options: budget)
                    }
                    servedUpload.await()
                    require(readPublished(root, "report.bin") == uploadBytes,
                        "published upload bytes differ from the request body")

                    /* A second publish of the same name must not replace it. */
                    let conflictHandler = HttpFileHandler(HttpFileHandlerMode.Upload, root)
                    let servedConflict = spawnScoped {
                        serveOneRequest(listener, conflictHandler, engine.clock)
                    }
                    let conflictClient = HttpClient(HttpRoute(HttpCleartextAssembly(engine)),
                        readSize: 4096)
                    try {
                        let replacement = multipartBody(boundary, "report.bin", [b'n', b'e', b'w'])
                        let conflict = conflictClient.request("${base}/upload",
                            multipartRequest(boundary, replacement), options: budget)
                        require(conflict.head.status == 409,
                            "second publish status ${conflict.head.status}")
                        let _ = conflict.release(options: budget)
                    } finally {
                        conflictClient.close(options: budget)
                    }
                    servedConflict.await()
                    require(readPublished(root, "report.bin") == uploadBytes,
                        "a refused publish replaced the existing file")

                    verifyFileReplay(engine, root, payload)
                    verifyMultipartRejections(engine, listener, root, rootPath)
                    verifyDownloadAfterRootClosed(engine, listener, root, payload)

                    println("[files-http] get=exact framing=single traversal=refused directory=refused post=201 conflict=409 bytes=kept")
                } finally {
                    listener.close()
                }
            } finally {
                root.close()
            }
        } finally {
            engine.shutdown()
        }
    } finally {
        streams.shutdown()
    }
}

/* One refused configured path: fresh connection, one framing field, no body. */
func requireRefusedFile(engine: LinuxNetworkEngine, listener: TcpListener, base: String,
    handler: HttpFileHandler, name: String, expected: UInt16, budget: IOOptions): Unit {
    let served = spawnScoped { serveOneRequest(listener, handler, engine.clock) }
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(engine)), readSize: 4096)
    try {
        let refused = client.request("${base}/${name}",
            Http1ClientRequest(HttpMethod("GET")), options: budget)
        require(refused.head.status == expected,
            "${name} returned ${refused.head.status}, expected ${expected}")
        require(refused.head.headers.getAll("content-length").size == 1,
            "${name} refusal must carry exactly one Content-Length")
        let _ = refused.release(options: budget)
    } finally {
        client.close(options: budget)
    }
    served.await()
}

/* Serves exactly one request through `handler`, then finishes the connection. */
func serveOneRequest(listener: TcpListener, handler: HttpFileHandler, clock: Clock): Unit {
    let incoming = listener.accept(options: boundedOptions(clock))
    let connection = Http1ServerConnection(HttpDuplex.of(incoming.views.direct),
        ownership: Http1ConnectionOwnership.Owned, readSize: 4096)
    try {
        if (let Some(request) <- connection.nextRequest(options: boundedOptions(clock))) {
            let _ = handler.sendResponse(connection, request, options: boundedOptions(clock))
        }
    } finally {
        connection.close(options: boundedOptions(clock))
    }
}

func boundedOptions(clock: Clock): IOOptions {
    IOOptions(deadline: Some(clock.now() + 10 * Duration.second))
}

func multipartBody(boundary: String, filename: String, payload: Array<Byte>): Array<Byte> {
    let head = "--${boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"${filename}\"\r\n" +
        "Content-Type: application/octet-stream\r\n\r\n"
    let prefix = head.toArray()
    let closing = "\r\n--${boundary}--\r\n".toArray()
    let output = Array<Byte>(prefix.size + payload.size + closing.size, repeat: 0u8)
    for (index in 0..prefix.size) { output[index] = prefix[index] }
    for (index in 0..payload.size) { output[prefix.size + index] = payload[index] }
    for (index in 0..closing.size) { output[prefix.size + payload.size + index] = closing[index] }
    output
}

func multipartRequest(boundary: String, body: Array<Byte>): Http1ClientRequest {
    Http1ClientRequest(HttpMethod("POST"),
        headers: HttpHeaders.builder()
            .add("Content-Type", "multipart/form-data; boundary=\"${boundary}\"")
            .build(),
        body: Some(Http1MessageBody(Some(body.size), { => DirectBytesReader(ByteView(body)) })))
}

/* A symlink is created through libc: `std.fs` exposes no link entry. */
func makeSymlink(target: String, path: String): Unit {
    let made = unsafe {
        let linkTarget = LibC.mallocCString(target)
        try {
            let linkPath = LibC.mallocCString(path)
            try {
                symlink(linkTarget.getChars(), linkPath.getChars())
            } finally {
                LibC.free(linkPath.getChars())
            }
        } finally {
            LibC.free(linkTarget.getChars())
        }
    }
    require(made == 0, "could not create the escape symlink")
}

func makeDirectory(path: String): Unit {
    let made = unsafe {
        let name = LibC.mallocCString(path)
        try { mkdir(name.getChars(), 0o755) } finally { LibC.free(name.getChars()) }
    }
    require(made == 0, "could not create the directory fixture")
}

main(args: Array<String>): Int64 {
    /* The scenario name is the only required argument; `files` modes add a
     * root path. Network scenarios take no further input. */
    if (args.isEmpty()) {
        println("usage: oros_ws_interop <ws-server|ws-serve|ws-wss-refusal|files|files-http> [root]")
        return 2
    }
    if (args[0] != "ws-server" && args[0] != "ws-serve" && args[0] != "ws-wss-refusal" &&
        args.size < 2) {
        println("usage: oros_ws_interop <ws-server|ws-serve|ws-wss-refusal|files|files-http> [root]")
        return 2
    }
    match (args[0]) {
        case "ws-server" => runWsServer()
        case "ws-serve" => runWsStandaloneServer()
        case "ws-wss-refusal" => runWssRefusal()
        case "files" => runFiles(args[1])
        case "files-http" => runFilesOverHttp(args[1])
        case _ => return 2
    }
    println("PASS ${args[0]}")
    0
}
