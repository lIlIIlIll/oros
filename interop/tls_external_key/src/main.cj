package oros_tls_external_key_interop

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.env.Args
import oros.http.HttpDuplex
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessCommand, ProcessExit}
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsClientContext, TlsContextErrorCode, TlsContextException,
    TlsDecryptionRequest, TlsErrorCode,
    TlsException, TlsExternalDecryptor, TlsExternalSigner, TlsLocalIdentity, TlsPrivateKey, TlsProvider,
    TlsReferenceIdentity, TlsServerContext, TlsServerContextSelector, TlsServerNameRoute, TlsSession,
    TlsSignatureAlgorithm, TlsSignatureRequest, TlsTrustPolicy, TlsVersion}
import oros_awslc.openAwsLcProvider
import oros_linux.{LinuxProcessEngine, LinuxStreamEngine}
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.env.{getStdIn, getStdOut}
import std.fs.{File, FileInfo, OpenMode}
import std.net.IPSocketAddress

private func fixture(path: String): Array<Byte> {
    let size = FileInfo(path).size
    if (size < 1 || size > 16384) { throw IllegalArgumentException("Unexpected DER fixture size") }
    let bytes = Array<Byte>(size, repeat: 0)
    let file = File(path, OpenMode.Read)
    try {
        if (file.read(bytes) != size) { throw IllegalStateException("Short DER fixture") }
    } finally { file.close() }
    bytes
}

private class BinaryOracle {
    private let engine: LinuxProcessEngine
    private let command: ProcessCommand

    init(engine: LinuxProcessEngine, binary: String, arguments: Array<String>) {
        this.engine = engine
        command = ProcessCommand(Path(binary), Args("openssl", arguments))
    }

    func run(input: Array<Byte>, options: IOOptions): Array<Byte> {
        if (options.deadline.isNone()) { throw IllegalStateException("Missing handshake budget") }
        let result = engine.capturePipeline([command], ByteView(input), ProcessCaptureLimits(1024, 512, 1536))
            .waitResult(options: options)
        let stream = result.streams
        let exit = match (result.stage(0).requireExit()) { case ProcessExit.Exited(code) => code; case _ => -1i32 }
        if (exit != 0 || stream.stdinBytes != input.size || stream.stdinFailure.isSome() ||
            stream.stdout.overflow || stream.stdout.failure.isSome() || stream.stdout.observedBytes == 0 ||
            stream.stderr.observedBytes != 0 || stream.stderr.failure.isSome()) {
            throw IllegalStateException("OpenSSL private key oracle failed")
        }
        stream.stdout.prefix.toArray()
    }
}

private class OracleSigner <: TlsExternalSigner {
    private let oracle: BinaryOracle
    let scheme: TlsSignatureAlgorithm
    private let rejects: Bool
    var calls: Int64 = 0

    init(engine: LinuxProcessEngine, binary: String, pem: String, rejects!: Bool = false, rsa!: Bool = false) {
        this.rejects = rejects
        let args = ["dgst", "-sha256", "-sign", pem]
        if (rsa) {
            scheme = TlsSignatureAlgorithm.RsaPssRsaeSha256
            oracle = BinaryOracle(engine, binary, args.concat(["-sigopt", "rsa_padding_mode:pss",
                "-sigopt", "rsa_pss_saltlen:digest"]))
        } else {
            scheme = TlsSignatureAlgorithm.EcdsaSecp256r1Sha256
            oracle = BinaryOracle(engine, binary, args)
        }
    }

    public func sign(request: TlsSignatureRequest, options: IOOptions): Array<Byte> {
        calls++
        if (rejects) { throw IllegalArgumentException("selected route rejects signing") }
        if (request.algorithm != scheme) { throw IllegalStateException("Unexpected signing scheme") }
        oracle.run(request.inputBytes(), options)
    }
}

private class OracleDecryptor <: TlsExternalDecryptor {
    private let oracle: BinaryOracle
    var calls: Int64 = 0

    init(engine: LinuxProcessEngine, binary: String, pem: String) {
        oracle = BinaryOracle(engine, binary, ["pkeyutl", "-decrypt", "-inkey", pem, "-pkeyopt", "rsa_padding_mode:none"])
    }

    public func decrypt(request: TlsDecryptionRequest, options: IOOptions): Array<Byte> {
        calls++
        let ciphertext = request.ciphertextBytes()
        if (ciphertext.size != 256 || request.algorithm != "RSA_RAW") {
            throw IllegalStateException("Unexpected raw RSA request")
        }
        oracle.run(ciphertext, options)
    }
}

private func context(provider: TlsProvider, chain: TlsCertificateChain, spki: Array<Byte>, signer: OracleSigner,
    decryptor!: ?TlsExternalDecryptor = None): TlsServerContext {
    let key = TlsPrivateKey.external(provider, spki, [signer.scheme], signer, decryptor: decryptor)
    try { TlsServerContext.builder(provider.capabilities()).identity(TlsLocalIdentity(chain, key)).build() }
    finally { key.close() }
}

private func emit(line: String): Unit { getStdOut().write("${line}\n".toArray()) }

private func exchange(provider: TlsProvider, selector: TlsServerContextSelector, wire: HttpDuplex,
    options: IOOptions): Unit {
    let tls = try { TlsSession.accept(provider, selector, wire.reader, wire.writer, wire.resource, options: options) }
        catch (error: TlsException) {
            if (error.tlsCode != TlsErrorCode.PrivateKeyFailure || error.causes.size != 1 ||
                !(error.causes[0] is IllegalArgumentException) || !wire.resource.isClosed()) { throw error }
            emit("REJECT PrivateKeyFailure")
            return
        }
    try {
        let byte = Array<Byte>(1, repeat: 0)
        if (tls.read(byte, options: options) != 1 || byte[0] != 0xa5 ||
            tls.write(ByteView(byte), options: options) != 1) {
            throw IllegalStateException("Wrong application exchange on authenticated connection")
        }
        tls.close(options: options)
        emit("OK ${tls.handshakeInfo().getOrThrow().version}")
    } finally { if (!tls.isClosed()) { tls.abort() } }
}

private func serve(provider: TlsProvider, selector: TlsServerContextSelector): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
            try {
                emit(listener.localAddress.port.toString())
                for (_ in 0..7) {
                    let options = IOOptions(deadline: Some(net.clock.now() + 10 * Duration.second))
                    let wire = HttpDuplex.of(listener.accept(options: options).views.direct)
                    exchange(provider, selector, wire, options)
                }
            } finally { listener.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func stoppedKeyHandshake(provider: TlsProvider, context: TlsServerContext, wire: HttpDuplex,
    options: IOOptions): Unit {
    let stop = CancellationSource()
    let control = spawnScoped {
        let permit = Array<Byte>(1, repeat: 0)
        if (getStdIn().read(permit) != 1 || permit[0] != b'C') {
            throw IllegalStateException("missing pending-key cancel permit")
        }
        stop.cancel()
        emit("CANCELLED")
    }
    try {
        let tls = TlsSession.accept(provider, context, wire.reader, wire.writer, wire.resource,
            options: IOOptions(token: stop.token, deadline: options.deadline))
        tls.abort()
        throw IllegalStateException("stopped pending key exchange produced a session")
    } catch (error: IOException) {
        if (error.kind != IOErrorKind.Cancelled || error.transferred != 0) { throw error }
    }
    control.await()
}

private func cancelPendingExchange(provider: TlsProvider, context: TlsServerContext, signer: OracleSigner): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
            try {
                emit(listener.localAddress.port.toString())
                let options = IOOptions(deadline: Some(net.clock.now() + 12 * Duration.second))
                let wire = HttpDuplex.of(listener.accept(options: options).views.direct)
                stoppedKeyHandshake(provider, context, wire, options)
                if (signer.calls != 0 || !wire.resource.isClosed()) {
                    throw IllegalStateException("stopped exchange invoked a signer or retained its TCP owner")
                }
                emit("RETIRED Cancelled(0) callbacks=0")
            } finally { listener.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func servePendingKey(args: Array<String>): Int64 {
    if (args.size != 5) { return 2 }
    let provider = openAwsLcProvider()
    let processes = LinuxProcessEngine(maxChildren: 1)
    try {
        let signer = OracleSigner(processes, args[1], args[2])
        let leaf = TlsCertificateChain([TlsCertificate(fixture(args[3]))])
        let bound = context(provider, leaf, fixture(args[4]), signer)
        spawnScoped { cancelPendingExchange(provider, bound, signer) }.await()
        0
    } finally { try { processes.shutdown() } finally { provider.close() } }
}

private func checkWrongLeaf(provider: TlsProvider, leaf: TlsCertificateChain, badLeaf: TlsCertificateChain,
    spki: Array<Byte>, signer: OracleSigner): Unit {
    let key = TlsPrivateKey.external(provider, spki, [signer.scheme], signer)
    try {
        let _ = TlsLocalIdentity(leaf, key)
        try {
            let _ = TlsLocalIdentity(badLeaf, key)
            throw IllegalStateException("a different TLS leaf reused another identity's SPKI check")
        } catch (error: TlsException) { if (error.tlsCode != TlsErrorCode.IdentityMismatch) { throw error } }
    } finally { key.close() }
}

private func checkKeyPreflight(provider: TlsProvider, leaf: TlsCertificateChain, spki: Array<Byte>,
    wrongSpki: Array<Byte>, signer: OracleSigner): Unit {
    try {
        let key = TlsPrivateKey.external(provider, spki, [signer.scheme, signer.scheme], signer)
        key.close()
        throw IllegalStateException("duplicate external signature scheme was accepted")
    } catch (error: TlsContextException) {
        if (error.code != TlsContextErrorCode.InvalidHook) { throw error }
    }
    let mutated = spki.clone()
    mutated[mutated.size - 1] = mutated[mutated.size - 1] ^ 1u8
    for (unmatched in [wrongSpki, mutated]) {
        try {
            let _ = context(provider, leaf, unmatched, signer)
            throw IllegalStateException("mismatched external SPKI was accepted")
        } catch (error: TlsException) {
            if (error.tlsCode != TlsErrorCode.IdentityMismatch) { throw error }
        }
    }
}

private func serveKeys(args: Array<String>): Int64 {
    if (args.size != 8) { return 2 }
    let provider = openAwsLcProvider()
    let processes = LinuxProcessEngine(maxChildren: 1)
    try {
        let good = OracleSigner(processes, args[0], args[1])
        let bad = OracleSigner(processes, args[0], args[1], rejects: true)
        let rsa = OracleSigner(processes, args[0], args[5], rsa: true)
        let decryptor = OracleDecryptor(processes, args[0], args[5])
        let leaf = TlsCertificateChain([TlsCertificate(fixture(args[2]))])
        let spki = fixture(args[3])
        checkKeyPreflight(provider, leaf, spki, fixture(args[4]), good)
        let rsaLeaf = TlsCertificateChain([TlsCertificate(fixture(args[6]))])
        checkWrongLeaf(provider, leaf, rsaLeaf, spki, good)
        if (good.calls != 0) { throw IllegalStateException("key mismatch reached signing service") }
        emit("KEY-PREFLIGHT duplicate=InvalidHook spki=IdentityMismatch callbacks=0")
        let rsaIdentity = context(provider, rsaLeaf, fixture(args[7]), rsa, decryptor: Some(decryptor))
        let selector = TlsServerContextSelector([
            TlsServerNameRoute("peer.example.test", context(provider, leaf, spki, good)),
            TlsServerNameRoute("reject.example.test", context(provider, leaf, spki, bad)),
            TlsServerNameRoute("rsa.example.test", rsaIdentity)
        ])
        spawnScoped { serve(provider, selector) }.await()
        emit("COUNTS ${good.calls} ${bad.calls} ${rsa.calls} ${decryptor.calls}")
        0
    } finally { try { processes.shutdown() } finally { provider.close() } }
}

private func clientExchange(provider: TlsProvider, ctx: TlsClientContext, port: UInt16): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let options = IOOptions(deadline: Some(net.clock.now() + 10 * Duration.second))
            let wire = HttpDuplex.of(net.connect(IPSocketAddress("127.0.0.1", port), options: options).views.direct)
            let host = "peer.example.test"
            let tls = TlsSession.connect(provider, ctx, TlsReferenceIdentity.dns(host), wire.reader, wire.writer,
                wire.resource, serverName: Some(host), options: options)
            try {
                let byte = Array<Byte>(1, repeat: 0)
                if (tls.write(ByteView([0xa5u8]), options: options) != 1 ||
                    tls.read(byte, options: options) != 1 || byte[0] != 0xa5) {
                    throw IllegalStateException("Wrong application exchange on authenticated connection")
                }
                tls.close(options: options)
                emit("OK ${tls.handshakeInfo().getOrThrow().version}")
            } finally { if (!tls.isClosed()) { tls.abort() } }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func dialWithClientKey(args: Array<String>): Int64 {
    if (args.size != 8) { return 2 }
    let version = match (args[7]) {
        case "12" => TlsVersion.Tls12
        case "13" => TlsVersion.Tls13
        case _ => throw IllegalArgumentException("Expected an explicit TLS version")
    }
    let provider = openAwsLcProvider()
    let processes = LinuxProcessEngine(maxChildren: 1)
    try {
        let signer = OracleSigner(processes, args[1], args[2])
        let key = TlsPrivateKey.external(provider, fixture(args[4]), [signer.scheme], signer)
        let ctx = try {
            let roots = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(fixture(args[5]))]))
            let identity = TlsLocalIdentity(TlsCertificateChain([TlsCertificate(fixture(args[3]))]), key)
            TlsClientContext.builder(provider.capabilities()).versions(version, version).identity(identity).trust(roots).build()
        } finally { key.close() }
        spawnScoped { clientExchange(provider, ctx, UInt16.parse(args[6])) }.await()
        emit("CLIENT ${signer.calls}")
        0
    } finally { try { processes.shutdown() } finally { provider.close() } }
}

main(args: Array<String>): Int64 {
    if (args.size > 0 && args[0] == "client") { dialWithClientKey(args) }
    else if (args.size > 0 && args[0] == "pending-key") { servePendingKey(args) }
    else { serveKeys(args) }
}