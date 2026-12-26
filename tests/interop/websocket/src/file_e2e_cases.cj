package oros_ws_interop

import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, HttpCleartextAssembly, HttpClient, HttpFileHandler, HttpFileHandlerMode,
    HttpFileErrorCode, HttpFileException, HttpFileReader, HttpFileRoot, HttpFileUpload, HttpHeaders, HttpMethod,
    HttpRoute, MultipartPart, MultipartWriter}
import oros.io.IOOptions
import oros.net.TcpListener
import oros_linux.net.LinuxNetworkEngine
import oros_linux_http_files.LinuxHttpFileRoot
import std.fs.{Directory, FileInfo, exists}

/* An accepted download must not depend on the owner's root descriptor after
 * acquisition. Force that retirement before the real server sends its head. */
private class RootClosesAfterOpen <: HttpFileRoot {
    private let root: LinuxHttpFileRoot
    init(root: LinuxHttpFileRoot) { this.root = root }

    public func openRead(path: String, maximumBytes: Int64, options!: IOOptions): HttpFileReader {
        let result = root.openRead(path, maximumBytes, options: options)
        var retired = false
        try {
            root.close()
            retired = true
            return result
        } finally {
            if (!retired) { try { result.content.abort() } catch (_: Exception) {} catch (_: Error) {} }
        }
    }

    public func beginUpload(filename: String, maximumBytes: Int64, options!: IOOptions): HttpFileUpload {
        root.beginUpload(filename, maximumBytes, options: options)
    }
}

func verifyDownloadAfterRootClosed(engine: LinuxNetworkEngine, listener: TcpListener, root: LinuxHttpFileRoot,
    expected: Array<Byte>): Unit {
    var refused = false
    try { let _ = HttpFileHandler(HttpFileHandlerMode.Download("../outside-fixture"), root) }
    catch (error: HttpFileException) {
        if (error.code != HttpFileErrorCode.UnsafeName) { throw error }
        refused = true
    }
    require(refused, "Unsafe download configuration was accepted")
    let handler = HttpFileHandler(HttpFileHandlerMode.Download("payload.bin"), RootClosesAfterOpen(root))
    let served = spawnScoped { serveOneRequest(listener, handler, engine.clock) }
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(engine)), readSize: 4096)
    let options = boundedOptions(engine.clock)
    try {
        let response = client.request("http://127.0.0.1:${listener.localAddress.port}/payload.bin",
            Http1ClientRequest(HttpMethod("GET")), options: options)
        require(response.head.status == 200 && root.isClosed(), "Root did not retire before head publication")
        require(readAll(response.body, options: options) == expected, "Open download lost bytes after root retirement")
        let _ = response.release(options: options)
    } finally { client.close(options: options) }
    served.await()
    println("PASS file-root-close download retains real TCP body after root retirement")
}

private func postStatus(engine: LinuxNetworkEngine, listener: TcpListener, handler: HttpFileHandler,
    writer: MultipartWriter, expected: UInt16): Unit {
    let served = spawnScoped { serveOneRequest(listener, handler, engine.clock) }
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(engine)), readSize: 4096)
    let options = boundedOptions(engine.clock)
    try {
        let headers = HttpHeaders.builder().add("content-type", writer.contentType()).build()
        let request = Http1ClientRequest(HttpMethod("POST"), headers: headers, body: Some(writer.body()))
        let response = client.request("http://127.0.0.1:${listener.localAddress.port}/upload", request, options: options)
        require(response.head.status == expected, "Multipart status ${response.head.status}, expected ${expected}")
        let _ = response.release(options: options)
    } finally { client.close(options: options) }
    served.await()
}

func verifyMultipartRejections(engine: LinuxNetworkEngine, listener: TcpListener, root: LinuxHttpFileRoot,
    path: String): Unit {
    let handler = HttpFileHandler(HttpFileHandlerMode.Upload, root, maximumBytes: 64,
        bufferSize: 4096, maximumParts: 4, filenamePolicy: { file => file.endsWith(".bin") })
    let payload: Array<Byte> = [0, 255, 13, 10, 7]
    let accepted = MultipartWriter("accepted-live").add(MultipartPart("file", payload, filename: Some("accepted.bin")))
    postStatus(engine, listener, handler, accepted, 201)
    require(readPublished(root, "accepted.bin") == payload, "Binary upload did not publish exact bytes")

    let two = MultipartWriter("two-filenames")
        .add(MultipartPart("first", [b'a'], filename: Some("first-part.bin")))
        .add(MultipartPart("second", [b'b'], filename: Some("second-part.bin")))
    postStatus(engine, listener, handler, two, 400)
    let invalid = MultipartWriter("invalid-filename")
        .add(MultipartPart("file", [b'a'], filename: Some("invalid/name.bin")))
    postStatus(engine, listener, handler, invalid, 400)
    let tooLarge = MultipartWriter("exceeds-bound")
        .add(MultipartPart("file", Array<Byte>(65, repeat: 7), filename: Some("oversized.bin")))
    postStatus(engine, listener, handler, tooLarge, 413)
    for (name in ["first-part.bin", "second-part.bin", "name.bin", "invalid", "oversized.bin"]) {
        require(!exists("${path}/${name}"), "Rejected multipart created ${name}")
    }
    Directory.walk(path, { entry: FileInfo =>
        require(!entry.name.startsWith(".wirestack-upload-"), "Rejected multipart kept a staged file")
        true
    })
    println("PASS file-multipart binary=exact multiple=400 unsafe-name=400 limit=413 staged=0")
}
