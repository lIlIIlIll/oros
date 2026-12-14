/*
 * The combined Linux entry point (R2).
 *
 * A real file driver and a real stream driver share one `ProviderEngine`, so
 * they draw on the same ordinary credit, byte budget and binding count. Each
 * keeps its own native executor: the file lane's bounded worker pool and the
 * stream lane's poll thread are not merged, and neither is replaced by a
 * stand-in.
 *
 * Shutdown is two-phase on purpose. `ProviderEngine.shutdown` returns when the
 * host has retired its bindings; it says nothing about either native side, so
 * this entry then waits for both to confirm their own join and consumes their
 * final references before reporting the combined engine stopped.
 */
package oros_linux

import oros.io.{CapabilitySet, EngineLimits, FileViews, ProviderEngine, StreamViews}
import oros.time.{Clock, SystemClock}
import std.sync.Monitor

/* Prepared with the owner, never allocated by the dispatcher on a fault. */
class LinuxTeardown {
    private let gate = Monitor()
    private var requested = false
    private var end: Option<Future<Unit>> = None

    func start(retire: () -> Unit): Unit {
        end = Some(spawn {
            synchronized(gate) {
                while (!requested) { gate.wait() }
            }
            retire()
        })
    }

    func request(): Bool {
        synchronized(gate) {
            if (requested) { return false }
            requested = true
            gate.notifyAll()
            true
        }
    }

    func awaitExit(): Unit { end.getOrThrow().get() }
}

public class LinuxCombined {
    private let gate = Monitor()
    private let host: ProviderEngine
    private var fileDriver: Option<LinuxEngine> = None
    private var streamDriver: Option<LinuxStreamEngine> = None
    private let teardown = LinuxTeardown()
    private var stopped = false

    /*
     * Both drivers are assembled before either is published. A failure in the
     * second rolls the first back and waits for its threads, so a caller never
     * sees a half-built engine.
     */
    public init(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64, clock!: Clock = SystemClock()) {
        this(limits, maxPayloadBytes, nativeBytes, clock, Option<Instrumentation>.None)
    }

    /*
     * The instrument is supplied by the qualification source only. It is a
     * package-internal parameter, so an ordinary consumer cannot name it and
     * cannot reach the fault controls even though both drivers stay identical.
     */
    init(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64, clock: Clock,
        probe: Option<Instrumentation>) {
        let host = ProviderEngine(limits, clock)
        this.host = host
        let files = LinuxEngine(limits, maxPayloadBytes, nativeBytes, clock, probe, host, Some(teardown))
        if (ObserveLinuxExit) { noteFileDriverReady(files) }
        this.fileDriver = Some(files)
        try {
            this.streamDriver = Some(LinuxStreamEngine(host, clock, limits, probe, Some(teardown)))
            teardown.start({ => retireDrivers() })
        } catch (e: Exception) {
            try { rollbackDrivers(files) } finally { throw e }
        } catch (e: Error) {
            try { rollbackDrivers(files) } finally { throw e }
        }
    }

    private func rollbackDrivers(files: LinuxEngine): Unit {
        try {
            if (let Some(streams) <- streamDriver) { streams.stopDriver() }
        } finally {
            try { files.stopDriver() }
            finally { host.shutdown() }
        }
    }

    /* The shared host, so a caller can read engine-wide metrics. */
    public prop provider: ProviderEngine { get() { host } }
    public prop clock: Clock { get() { streamDriver.getOrThrow().clock } }

    public func openFile(path: String): FileViews {
        if (let Some(driver) <- synchronized(gate) { fileDriver }) {
            return driver.openExisting(path)
        }
        throw IllegalStateException("The file driver is not available")
    }

    /** Provision a trusted directory on this combined provider's file worker. */
    public func openDirectory(path: String): LinuxDirectory {
        if (let Some(driver) <- synchronized(gate) { fileDriver }) {
            return driver.openDirectory(path)
        }
        throw IllegalStateException("The file driver is not available")
    }

    /** As for LinuxStreamEngine.adopt: exclusive connected TCP (linger off or zero) or pipe end, matching capabilities. Only success transfers the fd. */
    public func adoptStream(fd: Int32, capabilities: CapabilitySet): StreamViews {
        if (let Some(driver) <- synchronized(gate) { streamDriver }) {
            return driver.adopt(fd, capabilities)
        }
        throw IllegalStateException("The stream driver is not available")
    }

    /** On success, adopts an exclusive connected Internet TCP descriptor with
     * the precise TCP option and endpoint guarantees of LinuxStreamEngine. */
    public func adoptTcp(fd: Int32, capabilities: CapabilitySet): StreamViews {
        if (let Some(driver) <- synchronized(gate) { streamDriver }) {
            return driver.adoptTcp(fd, capabilities)
        }
        throw IllegalStateException("The stream driver is not available")
    }

    /*
     * Stops both drivers and the shared host, then waits for each native side.
     * Concurrent calls both return only after the same join confirmations are
     * consumed, so a second caller cannot observe a half-closed engine.
     */
    public func shutdown(): Unit {
        if (let Some(files) <- synchronized(gate) { fileDriver }) { files.requireOutsideFileDispatcher() }
        host.stopAdmission()
        if (!teardown.request() && ObserveLinuxExit && !isStopped) { noteCombinedShutdownFollower() }
        teardown.awaitExit()
    }

    private func retireDrivers(): Unit {
        /* The host retires bindings first; native sides are joined after it. */
        host.shutdown()
        let files = fileDriver.getOrThrow()
        try { files.stopDriver() }
        catch (failure: Exception) {
            try { finishRetiringDrivers(files) } finally { throw failure }
        } catch (failure: Error) {
            try { finishRetiringDrivers(files) } finally { throw failure }
        }
        finishRetiringDrivers(files)
    }

    private func finishRetiringDrivers(files: LinuxEngine): Unit {
        streamDriver.getOrThrow().stopDriver()
        if (!files.nativeFreed()) { return }
        synchronized(gate) {
            stopped = true
            gate.notifyAll()
        }
        if (ObserveLinuxExit) { noteCombinedStopped() }
    }

    /* True only after both native sides confirmed their own exit. */
    public prop isStopped: Bool { get() { synchronized(gate) { stopped } } }
}
