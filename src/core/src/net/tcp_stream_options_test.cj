package oros.net

@When[test]
import oros.io.{AdmittedRequest, AttachedProvider, AttachedTcpStreamOptions, CapabilitySet, Completion, EngineLimits,
    IOErrorKind, IOException, IOOptions, ProviderBinding, ProviderEngine, ProviderHost, ProviderTcpOption,
    ProviderTcpSetting, StreamViews}
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.runtime.{gc, getGCCount}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/*
 * A minimal opted-in adapter. The application layer above it only translates
 * names, units and the batch policy; it must never see a descriptor or an
 * option number, so this double answers with fixed effective values.
 */
@When[test]
private class FacetAdapter <: AttachedTcpStreamOptions {
    private let host: ProviderHost
    private let gate = Monitor()
    private var queries = 0
    private var batches = 0
    private var lastBatch: Array<ProviderTcpSetting> = []

    init(host: ProviderHost) { this.host = host }

    public func invoke(admitted: AdmittedRequest): Unit {
        if (let Close <- admitted.request) { host.publish(admitted.admission, Completion(0), true) }
        else { host.publish(admitted.admission, Completion(0, transferred: 1, value: 1), true) }
    }

    public func invokeTcpOptionQuery(admitted: AdmittedRequest, option: ProviderTcpOption): Unit {
        synchronized(gate) { queries++ }
        let value = match (option) {
            case ProviderTcpOption.NoDelay => 1
            case ProviderTcpOption.KeepAlive => 0
            case ProviderTcpOption.ReceiveBuffer => 65536
            case ProviderTcpOption.SendBuffer => 32768
        }
        host.publish(admitted.admission, Completion(0, transferred: 0, value: value), true)
    }

    public func invokeTcpOptionBatch(admitted: AdmittedRequest, settings: Array<ProviderTcpSetting>): Unit {
        synchronized(gate) {
            batches++
            lastBatch = settings.clone()
        }
        host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
    }

    public func shutdown(): Unit { () }

    prop queryCount: Int64 { get() { synchronized(gate) { queries } } }
    prop batchCount: Int64 { get() { synchronized(gate) { batches } } }
    prop batch: Array<ProviderTcpSetting> { get() { synchronized(gate) { lastBatch } } }
}

@When[test]
private class FacetBinding <: ProviderBinding {
    private var adapter: ?FacetAdapter = None

    public func attach(host: ProviderHost): AttachedProvider {
        let created = FacetAdapter(host)
        adapter = Some(created)
        created
    }

    prop created: Option<FacetAdapter> { get() { adapter } }
}

@When[test]
private class PlainBinding <: ProviderBinding {
    public func attach(host: ProviderHost): AttachedProvider { PlainAdapter(host) }
}

@When[test]
private class PlainAdapter <: AttachedProvider {
    private let host: ProviderHost

    init(host: ProviderHost) { this.host = host }

    public func invoke(admitted: AdmittedRequest): Unit {
        if (let Close <- admitted.request) { host.publish(admitted.admission, Completion(0), true) }
        else { host.publish(admitted.admission, Completion(0, transferred: 1, value: 1), true) }
    }

    public func shutdown(): Unit { () }
}

@When[test]
private func netDuplex(): CapabilitySet {
    CapabilitySet(CapabilitySet.StreamDuplexOperations, 64, 4096)
}

/*
 * `TcpConnection.socketOptions` is computed from the delivered views: an
 * ordinary duplex connection has none, an opted-in one has the capability, and
 * the delivered struct stores no extra field for it.
 */
@When[test]
@Test
func connectionSocketOptionsAreComputedFromTheBinding(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    let address = IPSocketAddress("192.0.2.30", 443)
    let binding = FacetBinding()
    let connection = TcpConnection(address, address, engine.bindTcpStream(binding, netDuplex()))
    try {
        let ordinary = TcpConnection(address, address, engine.bindStream(PlainBinding(), netDuplex()))
        @Expect(ordinary.socketOptions.isNone())
        let options = connection.socketOptions.getOrThrow()
        @Expect(options.clock is Clock)
        /* Control admission is ordinary I/O: it needs the same caller scope. */
        spawnScoped {
            options.configure([TcpStreamSetting.NoDelay(false), TcpStreamSetting.ReceiveBuffer(65536)])
            let batch = binding.created.getOrThrow().batch
            @Expect(batch.size == 2)
            @Expect(match (batch[1]) {
                case ReceiveBuffer(bytes) => bytes == 65536
                case _ => false
            })
            @Expect(options.get(TcpStreamOptionName.SendBuffer) == 32768)
        }.await()
        spawnScopedClose(ordinary)
    } finally {
        spawnScopedClose(connection)
        engine.shutdown()
    }
}

@When[test]
@Test
func tcpBufferRequestsKeepAllInt32BitsDuringCollection(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    let binding = FacetBinding()
    let views = engine.bindTcpStream(binding, netDuplex())
    try {
        spawnScoped {
            let options = tcpStreamOptions(views).getOrThrow()
            let adapter = binding.created.getOrThrow()
            let sizes: Array<Int32> = [1, 65535, 65536, 65537, 131072, Int32.Max]
            // Exercise the optimized array store across GC cycles. A truncated
            // positive request can pass validation, so inspect the delivered packet.
            let before = getGCCount()
            for (i in 0..30000) {
                if (i % 2048 == 0) { gc(heavy: true) }
                let n = sizes[(i / 4) % sizes.size]
                let receive = TcpStreamSetting.ReceiveBuffer(n)
                let send = TcpStreamSetting.SendBuffer(n)
                let batch = match (i % 4) {
                    case 0 => [receive]
                    case 1 => [TcpStreamSetting.NoDelay(false), send]
                    case 2 => [receive, TcpStreamSetting.KeepAlive(true), send]
                    case _ => [TcpStreamSetting.NoDelay(false), receive, TcpStreamSetting.KeepAlive(true), send]
                }
                options.configure(batch)
                let seen = adapter.batch
                if (seen.size != batch.size) { throw IllegalStateException("TCP batch size changed") }
                for (j in 0..batch.size) {
                    if (!sameTcpSetting(batch[j], seen[j])) {
                        throw IllegalStateException("TCP setting changed at index ${j} for ${n} bytes")
                    }
                }
            }
            @Expect(adapter.batchCount, 30000)
            @Expect(getGCCount() > before)
        }.await()
    } finally {
        try { spawnScoped { views.direct.close() }.await() } finally { engine.shutdown() }
    }
}

@When[test]
private func sameTcpSetting(request: TcpStreamSetting, actual: ProviderTcpSetting): Bool {
    match ((request, actual)) {
        case (TcpStreamSetting.NoDelay(a), ProviderTcpSetting.NoDelay(b)) => a == b
        case (TcpStreamSetting.KeepAlive(a), ProviderTcpSetting.KeepAlive(b)) => a == b
        case (TcpStreamSetting.ReceiveBuffer(a), ProviderTcpSetting.ReceiveBuffer(b)) => a == b
        case (TcpStreamSetting.SendBuffer(a), ProviderTcpSetting.SendBuffer(b)) => a == b
        case _ => false
    }
}

@When[test]
private func spawnScopedClose(connection: TcpConnection): Unit {
    try { spawnScoped { connection.views.direct.close() }.await() } catch (_: Exception) {} catch (_: Error) {}
}

/*
 * The application layer owns the batch policy: duplicates and buffer requests
 * outside a positive Int32 are refused before any control admission, so the
 * provider sees no call at all.
 */
@When[test]
@Test
func connectionOptionBatchRejectsInvalidInputBeforeAdmission(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    let address = IPSocketAddress("192.0.2.31", 443)
    let binding = FacetBinding()
    let connection = TcpConnection(address, address, engine.bindTcpStream(binding, netDuplex()))
    let options = connection.socketOptions.getOrThrow()
    try {
        let cases: Array<Array<TcpStreamSetting>> = [
            [TcpStreamSetting.KeepAlive(true), TcpStreamSetting.KeepAlive(false)],
            [TcpStreamSetting.ReceiveBuffer(0)],
            [TcpStreamSetting.SendBuffer(-4)],
            [TcpStreamSetting.NoDelay(true), TcpStreamSetting.KeepAlive(true),
                TcpStreamSetting.ReceiveBuffer(1), TcpStreamSetting.SendBuffer(2), TcpStreamSetting.NoDelay(false)]
        ]
        spawnScoped {
            for (settings in cases) {
                let refused = try { options.configure(settings); false }
                    catch (_: IllegalArgumentException) { true }
                if (!refused) { throw IllegalStateException("An invalid TCP stream option batch was admitted") }
            }
            @Expect(binding.created.getOrThrow().batchCount == 0)
        }.await()
    } finally {
        spawnScopedClose(connection)
        engine.shutdown()
    }
}
