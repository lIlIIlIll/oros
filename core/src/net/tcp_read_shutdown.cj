package oros.net

import oros.io.{ClockedIO, IOOptions, StreamViews, TcpReadShutdownControl, tcpReadShutdownControl}
import oros.time.Clock

/** Borrowed receive shutdown for a raw, exclusively held Internet TCP connection. */
public struct TcpReadShutdown <: ClockedIO {
    private let control: TcpReadShutdownControl

    init(control: TcpReadShutdownControl) { this.control = control }

    public prop clock: Clock { get() { control.clock } }

    /**
     * Discard future input without closing the write direction. An active read or
     * socket option call conflicts with the first shutdown (Busy). Once shut,
     * even empty reads fail with Closed; repeating shutdown succeeds while open.
     * A late stop may be reported after the kernel has shut down reception.
     * The owner must still close or abort the connection.
     */
    public func shutdownRead(options!: IOOptions = IOOptions()): Unit {
        control.shutdownRead(options: options)
    }
}

/** Query the shared binding without I/O. Ordinary stream adoption provides no such capability. */
public func tcpReadShutdown(views: StreamViews): Option<TcpReadShutdown> {
    tcpReadShutdownControl(views).map { control => TcpReadShutdown(control) }
}
