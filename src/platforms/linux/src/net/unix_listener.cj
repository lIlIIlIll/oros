package oros_linux.net

import oros.io.IOOptions
import oros.net.{UnixConnection, UnixEndpoint}
import oros.time.Clock

/** Owns one listening Unix socket. Accepted connections belong to their
 * callers and are unaffected by closing this listener. */
public class LinuxUnixListener {
    private let engine: LinuxNetworkEngine
    private let id: Int64
    private let local: UnixEndpoint

    init(engine: LinuxNetworkEngine, id: Int64, local: UnixEndpoint) {
        this.engine = engine
        this.id = id
        this.local = local
    }

    public prop clock: Clock { get() { engine.clock } }
    public prop localAddress: UnixEndpoint { get() { local } }

    /** Waits in the calling scope for one connection or for stop. */
    public func accept(options!: IOOptions): UnixConnection { engine.acceptUnixFrom(id, options) }

    /** Fences and retires this listener, without unlinking a pathname node. */
    public func close(): Unit { engine.closeEndpoint(id) }
}
