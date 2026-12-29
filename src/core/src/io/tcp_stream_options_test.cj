package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/*
 * A scripted opted-in TCP binding. It owns the closed facet, records exactly the
 * calls the host dispatches, and can hold one request until the test settles it
 * or its own stop notification arrives. Holding is the same shape a native
 * provider has: the host latches a stop, the provider decides the record.
 */
@When[test]
private class TcpOptionProbeBinding <: ProviderBinding {
    private let gate = Monitor()
    private var hostValue: ?ProviderHost = None
    private var queryCalls: Int64 = 0
    private var batchCalls: Int64 = 0
    private var lastBatchValue: Array<ProviderTcpSetting> = []
    private var lastOptionValue: ?ProviderTcpOption = None
    private var heldValue: ?HeldControl = None
    private var heldDataValue: ?HeldControl = None
    private var closeCalls: Int64 = 0
    private var shutdownCalls: Int64 = 0
    private var lastOwner: Int64 = 0
    private var lastControlDirection = false
    private var lastSuspendable = false
    private var holdNextControl = false
    private var holdNextClose = false
    private var heldCloseValue: ?HeldControl = None
    private var holdNextData = false
    private var dataCalls: Int64 = 0
    private var shutdownWriteCalls: Int64 = 0
    private var facetAttached = true

    init(facet!: Bool = true) { this.facetAttached = facet }

    public func attach(host: ProviderHost): AttachedProvider {
        synchronized(gate) { hostValue = Some(host) }
        TcpOptionProbeAdapter(host, this, facetAttached)
    }

    func noteAttachedFacet(): Bool { synchronized(gate) { facetAttached } }

    func noteOwner(context: CallContext): Unit {
        synchronized(gate) {
            lastOwner = context.owner
            lastControlDirection = match (context.direction) {
                case Control => true
                case _ => false
            }
            lastSuspendable = context.suspendable
        }
    }

    func beginQuery(host: ProviderHost, admitted: AdmittedRequest, option: ProviderTcpOption): Unit {
        noteOwner(admitted.context)
        let hold = synchronized(gate) {
            queryCalls++
            lastOptionValue = Some(option)
            let armed = holdNextControl
            holdNextControl = false
            gate.notifyAll()
            armed
        }
        if (hold) { holdRecord(host, admitted, 9) }
        else {
            /* Effective values are provider facts: a stable sentinel per name. */
            let value = match (option) {
                case ProviderTcpOption.NoDelay => 1
                case ProviderTcpOption.KeepAlive => 0
                case ProviderTcpOption.ReceiveBuffer => 4096
                case ProviderTcpOption.SendBuffer => 8192
            }
            host.publish(admitted.admission, Completion(0, transferred: 0, value: value), true)
        }
    }

    func beginBatch(host: ProviderHost, admitted: AdmittedRequest, settings: Array<ProviderTcpSetting>): Unit {
        noteOwner(admitted.context)
        let order = settings.clone()
        let hold = synchronized(gate) {
            batchCalls++
            lastBatchValue = order
            let armed = holdNextControl
            holdNextControl = false
            gate.notifyAll()
            armed
        }
        if (hold) { holdRecord(host, admitted, 0) }
        else { host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true) }
    }

    /* Keep one control record live until `settleHeld` or the host's stop. The
     * settle-ready record is published before any waiter is signalled, so an
     * observing test can never reach an empty slot. */
    private func holdRecord(host: ProviderHost, admitted: AdmittedRequest, value: Int64): Unit {
        let record = HeldControl(host, admitted, value, readBytes: false)
        synchronized(gate) { heldValue = Some(record); gate.notifyAll() }
        let token = admitted.context.stop.register({ => record.settleStopped() })
        record.setToken(admitted.context.stop, token)
        record.settleIfAlreadyStopped()
    }

    func holdDataRecord(host: ProviderHost, admitted: AdmittedRequest): Unit {
        /* An admission is either a byte read or a payload-free control such as
         * the half-close; the held record must project the same shape. */
        let readBytes = match (admitted.request) {
            case ReadSeq(_, _) => true
            case _ => false
        }
        let record = HeldControl(host, admitted, 0, readBytes: readBytes)
        synchronized(gate) { heldDataValue = Some(record); gate.notifyAll() }
        let token = admitted.context.stop.register({ => record.settleStopped() })
        record.setToken(admitted.context.stop, token)
        record.settleIfAlreadyStopped()
    }

    func armHoldNextControl(): Unit { synchronized(gate) { holdNextControl = true } }

    /* Observe an actually installed held record, not the dispatch count: the
     * count is bumped before `holdRecord` runs, so a count wait can reach
     * `settleHeld` first and observe an empty slot. */
    func awaitHeldControl(): Unit {
        synchronized(gate) {
            while (heldValue.isNone()) { gate.wait() }
        }
    }

    func awaitHeldData(): Unit {
        synchronized(gate) {
            while (heldDataValue.isNone()) { gate.wait() }
        }
    }

    func awaitHeldClose(): Unit {
        synchronized(gate) {
            while (heldCloseValue.isNone()) { gate.wait() }
        }
    }

    func armHoldData(): Unit { synchronized(gate) { holdNextData = true } }

    func takeDataHold(): Bool {
        synchronized(gate) {
            let armed = holdNextData
            holdNextData = false
            armed
        }
    }

    func settleHeld(bytes!: Int64 = 7): Unit {
        let record = synchronized(gate) {
            let captured = heldValue
            heldValue = None
            captured
        }
        record.getOrThrow().settle(bytes)
    }

    func settleHeldData(bytes!: Int64): Unit {
        let record = synchronized(gate) {
            let captured = heldDataValue
            heldDataValue = None
            captured
        }
        record.getOrThrow().settle(bytes)
    }

    func closeArmed(): Bool {
        synchronized(gate) {
            gate.notifyAll()
            let armed = holdNextClose
            holdNextClose = false
            armed
        }
    }

    func armHoldNextClose(): Unit { synchronized(gate) { holdNextClose = true } }

    func holdCloseRecord(host: ProviderHost, admitted: AdmittedRequest): Unit {
        let record = HeldControl(host, admitted, 0, readBytes: false)
        synchronized(gate) { heldCloseValue = Some(record); gate.notifyAll() }
        let token = admitted.context.stop.register({ => record.settleStopped() })
        record.setToken(admitted.context.stop, token)
        record.settleIfAlreadyStopped()
    }

    func settleHeldClose(): Unit {
        let record = synchronized(gate) {
            let captured = heldCloseValue
            heldCloseValue = None
            captured
        }
        record.getOrThrow().settle(0)
    }

    func noteClose(): Unit {
        synchronized(gate) {
            closeCalls++
            gate.notifyAll()
        }
    }

    func noteShutdown(): Unit { synchronized(gate) { shutdownCalls++ } }

    func noteData(): Unit {
        synchronized(gate) {
            dataCalls++
            gate.notifyAll()
        }
    }


    func noteShutdownWrite(): Unit {
        synchronized(gate) {
            shutdownWriteCalls++
            gate.notifyAll()
        }
    }

    prop queryCount: Int64 { get() { synchronized(gate) { queryCalls } } }
    prop batchCount: Int64 { get() { synchronized(gate) { batchCalls } } }
    prop lastBatch: Array<ProviderTcpSetting> { get() { synchronized(gate) { lastBatchValue } } }
    prop lastOption: ?ProviderTcpOption { get() { synchronized(gate) { lastOptionValue } } }
    prop closeCount: Int64 { get() { synchronized(gate) { closeCalls } } }
    prop shutdownCount: Int64 { get() { synchronized(gate) { shutdownCalls } } }
    prop dataCount: Int64 { get() { synchronized(gate) { dataCalls } } }
    prop halfCloseCount: Int64 { get() { synchronized(gate) { shutdownWriteCalls } } }
    prop owner: Int64 { get() { synchronized(gate) { lastOwner } } }
    prop controlDirection: Bool { get() { synchronized(gate) { lastControlDirection } } }
    prop suspendable: Bool { get() { synchronized(gate) { lastSuspendable } } }
}

@When[test]
private class HeldControl {
    private let gate = Monitor()
    private let host: ProviderHost
    private let admitted: AdmittedRequest
    private let value: Int64
    private let readBytes: Bool
    private var context: ?StopContext = None
    private var token: ?RegistrationToken = None
    private var done = false

    init(host: ProviderHost, admitted: AdmittedRequest, value: Int64, readBytes!: Bool) {
        this.host = host
        this.admitted = admitted
        this.value = value
        this.readBytes = readBytes
    }

    func setToken(context: StopContext, token: RegistrationToken): Unit {
        synchronized(gate) {
            this.context = Some(context)
            this.token = Some(token)
        }
    }

    func settleIfAlreadyStopped(): Unit {
        if (let Some(kind) <- synchronized(gate) { context }) {
            let state = kind.state()
            if (let Some(stop) <- state.kind) { settleWith(stop.statusCode) }
        }
    }

    func settleStopped(): Unit {
        let stop = synchronized(gate) { context }
        if (let Some(context) <- stop) {
            if (let Some(kind) <- context.state().kind) { settleWith(kind.statusCode, fromStop: true) }
        }
    }

    func settle(bytes: Int64): Unit { settleWith(0, bytes: bytes) }

    private func settleWith(status: Int32, bytes!: Int64 = 0, fromStop!: Bool = false): Unit {
        var registration: Option<(StopContext, RegistrationToken)> = None
        synchronized(gate) {
            if (done) { return }
            done = true
            /* Unregistering from inside this record's own stop callback would
             * wait for the very delivery it is running in. */
            if (!fromStop) {
                registration = if (let Some(context) <- context && let Some(token) <- token) {
                    Some((context, token))
                } else { None }
            }
            token = None
        }
        if (let Some((context, token)) <- registration) { context.unregister(token) }
        let transferred = if (readBytes && status == 0) { bytes } else { 0 }
        let result = if (status == 0) { if (readBytes) { transferred } else { value } } else { 0 }
        host.publish(admitted.admission, Completion(status, transferred: transferred, value: result), true)
    }
}

@When[test]
private class TcpOptionProbeAdapter <: AttachedTcpStreamOptions {
    private let host: ProviderHost
    private let owner: TcpOptionProbeBinding
    private let facet: Bool

    init(host: ProviderHost, owner: TcpOptionProbeBinding, facet: Bool) {
        this.host = host
        this.owner = owner
        this.facet = facet
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case Close =>
                owner.noteClose()
                if (owner.closeArmed()) { owner.holdCloseRecord(host, admitted) }
                else { host.publish(admitted.admission, Completion(0), true) }
            case ShutdownWrite =>
                owner.noteShutdownWrite()
                host.publish(admitted.admission, Completion(0), true)
            case _ =>
                owner.noteData()
                if (owner.takeDataHold()) { owner.holdDataRecord(host, admitted) }
                else { host.publish(admitted.admission, Completion(0, transferred: 1, value: 1), true) }
        }
    }

    public func invokeTcpOptionQuery(admitted: AdmittedRequest, option: ProviderTcpOption): Unit {
        if (!facet) { throw IllegalStateException("No facet was attached") }
        owner.beginQuery(host, admitted, option)
    }

    public func invokeTcpOptionBatch(admitted: AdmittedRequest, settings: Array<ProviderTcpSetting>): Unit {
        if (!facet) { throw IllegalStateException("No facet was attached") }
        owner.beginBatch(host, admitted, settings)
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

/* A plain duplex adapter: it provides no option facet at all. */
@When[test]
private class PlainDuplexBinding <: ProviderBinding {
    private var host: ?ProviderHost = None
    private var attachedValue = false
    private var shutdownValue = false

    public func attach(host: ProviderHost): AttachedProvider {
        this.host = Some(host)
        attachedValue = true
        PlainDuplexAdapter(host, this)
    }

    func noteShutdown(): Unit { shutdownValue = true }

    prop attached: Bool { get() { attachedValue } }
    prop shutdowns: Bool { get() { shutdownValue } }
}

@When[test]
private class PlainDuplexAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: PlainDuplexBinding

    init(host: ProviderHost, owner: PlainDuplexBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        if (let Close <- admitted.request) { host.publish(admitted.admission, Completion(0), true) }
        else { host.publish(admitted.admission, Completion(0, transferred: 1, value: 1), true) }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

@When[test]
private func tcpOptionCapabilities(payload!: Int64 = 64, native!: Int64 = 4096): CapabilitySet {
    CapabilitySet(CapabilitySet.StreamDuplexOperations, payload, native)
}

/*
 * The opt-in entry point is a duplex profile plus a closed facet. A plain
 * duplex binding is refused before commit, and an ordinary `bindStream` never
 * advertises the capability, so no existing adapter can be misreported.
 */
@When[test]
@Test
func tcpOptionBindingRequiresTheClosedFacetAndDuplexProfile(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    try {
        var refusedProfile = false
        try {
            engine.bindTcpStream(TcpOptionProbeBinding(), CapabilitySet(CapabilitySet.StreamReadOperations, 8, 4096))
        } catch (_: IllegalArgumentException) { refusedProfile = true }
        @Expect(refusedProfile)

        let plain = PlainDuplexBinding()
        var refusedFacet = false
        try { engine.bindTcpStream(plain, tcpOptionCapabilities()) }
        catch (_: IllegalArgumentException) { refusedFacet = true }
        @Expect(refusedFacet)
        @Expect(plain.attached && plain.shutdowns)
        /* The refusal rolled back: the same engine still admits a real one. */
        let probe = TcpOptionProbeBinding()
        let views = engine.bindTcpStream(probe, tcpOptionCapabilities())
        @Expect(tcpStreamSocketOptions(views).isSome())
        spawnScoped { views.direct.close() }.await()
    } finally { engine.shutdown() }

    let other = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    try {
        let ordinary = other.bindStream(TcpOptionProbeBinding(), tcpOptionCapabilities())
        @Expect(tcpStreamSocketOptions(ordinary).isNone())
        spawnScoped { ordinary.direct.close() }.await()
    } finally { other.shutdown() }
}

/*
 * Query and batch reach exactly the closed facet, in the caller's order, with
 * no `OperationRequest` case invented for them. The Direct caller sees the
 * provider's effective value, and the control admission reports itself as a
 * control-direction request from a real scope.
 */
@When[test]
@Test
func tcpOptionQueryAndBatchDispatchTheClosedFacetInOrder(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    let binding = TcpOptionProbeBinding()
    let views = engine.bindTcpStream(binding, tcpOptionCapabilities())
    let capability = tcpStreamSocketOptions(views).getOrThrow()
    try {
        spawnScoped {
            let noDelay = capability.query(ProviderTcpOption.NoDelay)
            let buffer = capability.query(ProviderTcpOption.ReceiveBuffer)
            capability.configure([ProviderTcpSetting.NoDelay(false), ProviderTcpSetting.KeepAlive(true),
                ProviderTcpSetting.SendBuffer(16384)])
            if (noDelay != 1 || buffer != 4096) {
                throw IllegalStateException("The query projection did not carry effective kernel values")
            }
        }.await()
        let batch = binding.lastBatch
        @Expect(batch.size == 3)
        @Expect(match (batch[2]) {
            case SendBuffer(bytes) => bytes == 16384
            case _ => false
        })
        @Expect(binding.queryCount == 2 && binding.batchCount == 1)
        @Expect(binding.owner > 0 && binding.controlDirection && binding.suspendable)
        spawnScoped { views.direct.close() }.await()
    } finally { engine.shutdown() }
}

/*
 * The public batch policy belongs to `oros.net`, but the closed packet is also
 * a trust boundary: duplicates, oversized lists and non-positive buffers are
 * refused before any admission, so zero facet calls and zero bytes are charged.
 */
/*
 * A caller can keep its array and mutate it from a custom `Clock.scheduleWake`.
 * Admission registers that deadline after validation, so validating the caller's
 * array and dispatching it would let the callback swap a validated value for
 * another one the kernel also accepts. The provider must receive exactly the
 * validated snapshot.
 */
/* Caller-owned storage a test keeps reachable from a clock callback. */
@When[test]
private class CallerSettings {
    let values: Array<ProviderTcpSetting>

    init(values: Array<ProviderTcpSetting>) { this.values = values }

    func replaceFirst(setting: ProviderTcpSetting): Unit { values[0] = setting }
}

@When[test]
private class MutatingWakeClock <: Clock {
    private let source = SystemClock()
    private let gate = Monitor()
    private var mutate: () -> Unit = { => () }

    public func now(): MonotonicInstant { source.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let action = synchronized(gate) {
            let captured = mutate
            mutate = { => () }
            captured
        }
        action()
        source.scheduleWake(at, onDue)
    }

    func arm(action: () -> Unit): Unit { synchronized(gate) { mutate = action } }
}

@When[test]
@Test
func tcpOptionBatchDispatchesTheValidatedSnapshotNotTheCallerArray(): Unit {
    let clock = MutatingWakeClock()
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), clock)
    let binding = TcpOptionProbeBinding()
    let views = engine.bindTcpStream(binding, tcpOptionCapabilities())
    let capability = tcpStreamSocketOptions(views).getOrThrow()
    try {
        spawnScoped {
            let original = CallerSettings([ProviderTcpSetting.NoDelay(false), ProviderTcpSetting.KeepAlive(true)])
            clock.arm({ => original.replaceFirst(ProviderTcpSetting.NoDelay(true)) })
            capability.configure(original.values, options: IOOptions(deadline: Some(clock.now() + Duration.hour)))
            /* The callback really ran on the caller's array... */
            @Expect(match (original.values[0]) {
                case NoDelay(on) => on
                case _ => false
            })
            /* ...but the provider saw the value that was validated. */
            let batch = binding.lastBatch
            @Expect(batch.size == 2)
            @Expect(match (batch[0]) {
                case NoDelay(on) => !on
                case _ => false
            })
            spawnScoped { views.direct.close() }.await()
        }.await()
    } finally { engine.shutdown() }
}

@When[test]
@Test
func tcpBatchReadsEachSettingInOrderBeforeValidation(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    let binding = TcpOptionProbeBinding()
    let views = engine.bindTcpStream(binding, tcpOptionCapabilities())
    try {
        spawnScoped {
            let options = tcpStreamSocketOptions(views).getOrThrow()
            let settings = [ProviderTcpSetting.NoDelay(false), ProviderTcpSetting.ReceiveBuffer(65536),
                ProviderTcpSetting.KeepAlive(true), ProviderTcpSetting.SendBuffer(Int32.Max)]
            let calls = [0]
            for (count in 0..=4) {
                calls[0] = 0
                options.configureFrom(count, { i =>
                    @Assert(i, calls[0])
                    calls[0]++
                    settings[i]
                })
                @Assert(calls[0], count)
                @Assert(binding.lastBatch.size, count)
            }
            let original = IllegalStateException("setting source failed")
            calls[0] = 0
            let failure = @AssertThrows[IllegalStateException](options.configureFrom(5, { i =>
                @Assert(i, calls[0])
                calls[0]++
                if (i == 4) { throw original }
                ProviderTcpSetting.ReceiveBuffer(0)
            }))
            @Expect(refEq(failure, original))
            @Expect(calls[0], 5)
            let _ = @AssertThrows[IllegalArgumentException](options.configureFrom(-1, { _ => throw original }))
            @Expect(binding.batchCount, 5)
        }.await()
    } finally {
        try { spawnScoped { views.direct.close() }.await() } finally { engine.shutdown() }
    }
}

@When[test]
@Test
func tcpOptionBatchRejectsDuplicatesAndNonPositiveBuffersBeforeAdmission(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    let binding = TcpOptionProbeBinding()
    let views = engine.bindTcpStream(binding, tcpOptionCapabilities())
    let capability = tcpStreamSocketOptions(views).getOrThrow()
    try {
        spawnScoped {
            let cases: Array<Array<ProviderTcpSetting>> = [
                [ProviderTcpSetting.NoDelay(true), ProviderTcpSetting.NoDelay(false)],
                [ProviderTcpSetting.ReceiveBuffer(0)],
                [ProviderTcpSetting.SendBuffer(-1)],
                [ProviderTcpSetting.NoDelay(true), ProviderTcpSetting.KeepAlive(true),
                    ProviderTcpSetting.ReceiveBuffer(1), ProviderTcpSetting.SendBuffer(2), ProviderTcpSetting.NoDelay(false)]
            ]
            for (settings in cases) {
                let refused = try { capability.configure(settings); false }
                    catch (_: IllegalArgumentException) { true }
                if (!refused) { throw IllegalStateException("An invalid TCP option batch was admitted") }
            }
        }.await()
        @Expect(binding.batchCount == 0 && binding.queryCount == 0)
        spawnScoped { views.direct.close() }.await()
    } finally { engine.shutdown() }
}

/*
 * Control is exclusive with non-empty duplex data. An empty read performs no
 * I/O, so it observes its own empty result instead of competing.
 */
@When[test]
@Test
func tcpOptionHeldControlExcludesRealDataButNotAnEmptyRead(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    let binding = TcpOptionProbeBinding()
    let views = engine.bindTcpStream(binding, tcpOptionCapabilities())
    let capability = tcpStreamSocketOptions(views).getOrThrow()
    try {
        spawnScoped {
            binding.armHoldNextControl()
            let control = spawnScoped { capability.query(ProviderTcpOption.NoDelay) }
            binding.awaitHeldControl()
            let busy = try {
                views.direct.writer.getOrThrow().write(ByteView("x"), options: IOOptions())
                false
            } catch (error: IOException) { error.kind == IOErrorKind.Busy && error.transferred == 0 }
            @Expect(busy)
            @Expect(binding.dataCount == 0)
            let empty = views.direct.reader.getOrThrow().read(Array<Byte>(0, repeat: 0), options: IOOptions())
            @Expect(empty == 0)
            binding.settleHeld()
            @Expect(control.await() == 9)
            spawnScoped { views.direct.close() }.await()
        }.await()
    } finally { engine.shutdown() }
}

/*
 * A held byte read blocks control in both directions, and so does the first
 * half-close while it owns the write transition.
 */
@When[test]
@Test
func tcpOptionHeldDataAndFirstHalfCloseExcludeControl(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    let binding = TcpOptionProbeBinding()
    let views = engine.bindTcpStream(binding, tcpOptionCapabilities())
    let capability = tcpStreamSocketOptions(views).getOrThrow()
    try {
        spawnScoped {
            binding.armHoldData()
            let read = spawnScoped {
                views.direct.reader.getOrThrow().read(Array<Byte>(4, repeat: 0), options: IOOptions())
            }
            binding.awaitHeldData()
            let blocked = try { capability.query(ProviderTcpOption.KeepAlive); false }
                catch (error: IOException) { error.kind == IOErrorKind.Busy && error.transferred == 0 }
            @Expect(blocked)
            @Expect(binding.queryCount == 0)
            binding.settleHeldData(bytes: 1)
            read.await()

            let half = spawnScoped { views.direct.writer.getOrThrow().shutdownWrite(options: IOOptions()) }
            half.await()
            @Expect(binding.halfCloseCount == 1)
            /* A completed half-close is not an in-flight write transition. */
            @Expect(capability.query(ProviderTcpOption.NoDelay) == 1)
            spawnScoped { views.direct.close() }.await()
        }.await()
    } finally { engine.shutdown() }
}

/*
 * A completed half-close leaves TCP readable, so the connection stays
 * configurable, and a repeated half-close performs no I/O at all.
 */
@When[test]
@Test
func tcpOptionControlSurvivesACompletedHalfClose(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    let binding = TcpOptionProbeBinding()
    let views = engine.bindTcpStream(binding, tcpOptionCapabilities())
    let capability = tcpStreamSocketOptions(views).getOrThrow()
    try {
        spawnScoped {
            views.direct.writer.getOrThrow().shutdownWrite(options: IOOptions())
            @Expect(binding.halfCloseCount == 1)
            @Expect(capability.query(ProviderTcpOption.NoDelay) == 1)
            /* A repeated half-close is short-circuited before admission. */
            views.direct.writer.getOrThrow().shutdownWrite(options: IOOptions())
            @Expect(binding.halfCloseCount == 1)
            spawnScoped { views.direct.close() }.await()
        }.await()
    } finally { engine.shutdown() }
}

/*
 * The control admission borrows neither ordinary completions nor native bytes,
 * is stopped by the terminal path, and holds the binding alive until it really
 * retires. A live data request can exhaust the only ordinary credit while a
 * control call still succeeds.
 */
@When[test]
@Test
func tcpOptionControlIsUnchargedAndRetiresWithItsBinding(): Unit {
    /*
     * The only ordinary completion credit is held by a data read on another
     * binding. A control query on this binding still succeeds, so the control
     * admission borrows neither the completion ledger nor native bytes.
     */
    let engine = ProviderEngine(EngineLimits(8192, 1, 2), SystemClock())
    let dataBinding = TcpOptionProbeBinding()
    let controlBinding = TcpOptionProbeBinding()
    let dataViews = engine.bindTcpStream(dataBinding, tcpOptionCapabilities())
    let controlViews = engine.bindTcpStream(controlBinding, tcpOptionCapabilities())
    let capability = tcpStreamSocketOptions(controlViews).getOrThrow()
    try {
        spawnScoped {
            dataBinding.armHoldData()
            let read = spawnScoped {
                dataViews.direct.reader.getOrThrow().read(Array<Byte>(4, repeat: 0), options: IOOptions())
            }
            dataBinding.awaitHeldData()
            /* Its own live data slot excludes control; another binding is free. */
            let sameBinding = try { tcpStreamSocketOptions(dataViews).getOrThrow().query(ProviderTcpOption.NoDelay); false }
                catch (error: IOException) { error.kind == IOErrorKind.Busy && error.transferred == 0 }
            @Expect(sameBinding)
            let value = capability.query(ProviderTcpOption.SendBuffer)
            @Expect(value == 8192)
            @Expect(controlBinding.queryCount == 1)
            dataBinding.settleHeldData(bytes: 1)
            read.await()

            /*
             * The terminal path stops a held control request: `Close` commits
             * before it waits for the control slot, so the held record settles
             * as an ordinary stop and the binding then retires normally.
             */
            controlBinding.armHoldNextControl()
            let held = spawnScoped { capability.query(ProviderTcpOption.NoDelay) }
            controlBinding.awaitHeldControl()
            spawnScoped { controlViews.direct.close() }.await()
            let stopped = try { held.await(); false }
                catch (error: IOException) { error.kind == IOErrorKind.Closed && error.transferred == 0 }
            @Expect(stopped)
            @Expect(controlViews.direct.isClosed())

            /*
             * The reverse direction: a control request admitted first delays the
             * binding's Close until it really retires. The provider hands the
             * Close its own record only after this control is settled.
             */
            dataBinding.armHoldNextControl()
            let blocking = spawnScoped {
                tcpStreamSocketOptions(dataViews).getOrThrow().query(ProviderTcpOption.ReceiveBuffer)
            }
            dataBinding.awaitHeldControl()
            let pendingClose = spawnScoped { dataViews.direct.close() }
            dataBinding.settleHeld()
            @Expect(blocking.await() == 9)
            pendingClose.await()
            spawnScoped { dataViews.direct.close() }.await()
        }.await()
        @Expect(dataBinding.shutdownCount == 1 && controlBinding.shutdownCount == 1)
        @Expect(engine.boundControlSlotsForTest() == 0)
    } finally { engine.shutdown() }
}

/*
 * Stop and scope lifecycle: a pre-cancelled token refuses before dispatch, the
 * terminal latch fences a new control admission, and the request keeps its own
 * scope registration so the binding cannot retire while it is live.
 */
@When[test]
@Test
func tcpOptionControlObeysStopScopeAndTerminalFence(): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 4), SystemClock())
    let binding = TcpOptionProbeBinding()
    let views = engine.bindTcpStream(binding, tcpOptionCapabilities())
    let capability = tcpStreamSocketOptions(views).getOrThrow()
    try {
        spawnScoped {
            let cancelled = CancellationSource()
            cancelled.cancel()
            let refused = try {
                capability.query(ProviderTcpOption.NoDelay, options: IOOptions(token: cancelled.token))
                false
            } catch (error: IOException) { error.kind == IOErrorKind.Cancelled && error.transferred == 0 }
            @Expect(refused)
            @Expect(binding.queryCount == 0)
        }.await()

        spawnScoped {
            /* A held Close has already latched `closing`, so the next control
             * admission is fenced without racing the worker. */
            binding.armHoldNextClose()
            let close = spawnScoped { views.direct.close() }
            binding.awaitHeldClose()
            let fenced = try { capability.query(ProviderTcpOption.NoDelay); false }
                catch (error: IOException) { error.kind == IOErrorKind.Closed && error.transferred == 0 }
            @Expect(fenced)
            binding.settleHeldClose()
            close.await()
        }.await()
        @Expect(binding.closeCount == 1)
    } finally { engine.shutdown() }
}


