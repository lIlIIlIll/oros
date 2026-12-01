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

public class LinuxCombined {
    private let gate = Monitor()
    private let host: ProviderEngine
    private var fileDriver: Option<LinuxEngine> = None
    private var streamDriver: Option<LinuxStreamEngine> = None
    private var closing = false
    private var stopped = false
    private var joined = false
    private let clock: Clock

    /*
     * Both drivers are assembled before either is published. A failure in the
     * second rolls the first back and waits for its threads, so a caller never
     * sees a half-built engine.
     */
    public init(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64, clock!: Clock = SystemClock(),
        probe!: Option<LinuxProbe> = None) {
        this.clock = clock
        let host = if (let Some(p) <- probe) {
            ProviderEngine(limits, clock, storage: ProbeStorage(p))
        } else { ProviderEngine(limits, clock) }
        this.host = host
        let files = LinuxEngine(limits, maxPayloadBytes, nativeBytes, clock, probe, host)
        this.fileDriver = Some(files)
        try {
            this.streamDriver = Some(LinuxStreamEngine(host, probe))
        } catch (e: Exception) {
            files.shutdown(owner: false)
            host.shutdown()
            throw e
        } catch (e: Error) {
            files.shutdown(owner: false)
            host.shutdown()
            throw e
        }
    }

    /* The shared host, so a caller can read engine-wide metrics. */
    public prop provider: ProviderEngine { get() { host } }

    public func openFile(path: String): FileViews {
        if (let Some(driver) <- synchronized(gate) { fileDriver }) {
            return driver.openExisting(path)
        }
        throw IllegalStateException("The file driver is not available")
    }

    public func adoptStream(fd: Int32, capabilities: CapabilitySet): StreamViews {
        if (let Some(driver) <- synchronized(gate) { streamDriver }) {
            return driver.adopt(fd, capabilities)
        }
        throw IllegalStateException("The stream driver is not available")
    }

    /*
     * Stops both drivers and the shared host, then waits for each native side.
     * Concurrent calls both return only after the same join confirmations are
     * consumed, so a second caller cannot observe a half-closed engine.
     */
    public func shutdown(): Unit {
        let files: Option<LinuxEngine>
        let streams: Option<LinuxStreamEngine>
        synchronized(gate) {
            if (closing) {
                while (!stopped) { gate.wait() }
                return
            }
            closing = true
            files = fileDriver
            streams = streamDriver
        }
        /* The host retires bindings first; native sides are joined after it. */
        host.shutdown()
        if (let Some(driver) <- files) { driver.shutdown(owner: false) }
        if (let Some(driver) <- streams) { driver.shutdown(owner: false) }
        synchronized(gate) {
            joined = true
            stopped = true
            gate.notifyAll()
        }
    }

    /* True only after both native sides confirmed their own exit. */
    public prop isStopped: Bool { get() { synchronized(gate) { joined } } }
}
