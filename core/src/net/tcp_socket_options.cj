package oros.net

import oros.io.{ClockedIO, IOOptions, ProviderTcpOption, ProviderTcpSetting, StreamViews,
    TcpStreamSocketOptions, tcpStreamSocketOptions}
import oros.time.Clock

/** Options for a newly created TCP connection. They are independent of
 * deadlines and cancellation. The Linux opt-in enables no-delay and disables
 * keepalive by default; keepalive enables probes with idle 45s, interval 5s,
 * count 5. Buffer sizes are positive requests, not promised kernel values. */
public struct TcpSocketOptions {
    public let noDelay: Bool
    public let keepAlive: Bool
    public let receiveBufferBytes: ?Int32
    public let sendBufferBytes: ?Int32

    public init(noDelay!: Bool = true, keepAlive!: Bool = false, receiveBufferBytes!: ?Int64 = None,
        sendBufferBytes!: ?Int64 = None) {
        this.noDelay = noDelay
        this.keepAlive = keepAlive
        this.receiveBufferBytes = checkedSocketBufferSize(receiveBufferBytes)
        this.sendBufferBytes = checkedSocketBufferSize(sendBufferBytes)
    }
}

func checkedSocketBufferSize(bytes: ?Int64): ?Int32 {
    if (let Some(value) <- bytes) {
        if (value <= 0 || value > Int64(Int32.Max)) {
            throw IllegalArgumentException("Socket buffer sizes must fit a positive Int32")
        }
        return Some(Int32(value))
    }
    None<Int32>
}

/** Options set before a TCP listener binds. The optional accepted options
 * apply only to newly accepted sockets, before their streams are published. */
public struct TcpListenOptions {
    public let reuseAddress: Bool
    public let reusePort: Bool
    public let ipv6Only: ?Bool
    public let receiveBufferBytes: ?Int32
    public let sendBufferBytes: ?Int32
    public let accepted: ?TcpSocketOptions

    public init(reuseAddress!: Bool = true, reusePort!: Bool = false, ipv6Only!: ?Bool = None,
        receiveBufferBytes!: ?Int64 = None, sendBufferBytes!: ?Int64 = None, accepted!: ?TcpSocketOptions = None) {
        this.reuseAddress = reuseAddress
        this.reusePort = reusePort
        this.ipv6Only = ipv6Only
        this.receiveBufferBytes = checkedSocketBufferSize(receiveBufferBytes)
        this.sendBufferBytes = checkedSocketBufferSize(sendBufferBytes)
        this.accepted = accepted
    }
}

/*
 * Runtime socket options of one already connected TCP stream.
 *
 * These are the same four controls `TcpSocketOptions` applies before connect,
 * re-expressed for a live connection. Units, defaults and validation belong to
 * this package; the provider receives only the closed `oros.io` packet. There
 * is no descriptor, option number or generic command channel.
 */
public enum TcpStreamOptionName {
    | NoDelay
    | KeepAlive
    | ReceiveBuffer
    | SendBuffer
}

/** Typed settings for one already connected TCP stream. Buffer values are
 * positive byte requests; a query reports the kernel's effective value. */
public enum TcpStreamSetting {
    | NoDelay(Bool)
    | KeepAlive(Bool)
    | ReceiveBuffer(Int32)
    | SendBuffer(Int32)
}

/**
 * The option capability of one connected TCP stream.
 *
 * It is computed from the connection's own binding: a connection whose views
 * were not assembled through the TCP option entry has no capability and this
 * property is `None`. There is no stored field, so the delivered connection
 * layout is unchanged.
 *
 * Every call is one short-lived control admission on that binding. It is
 * exclusive with non-empty data in either direction and with an in-flight
 * first half-close, but a completed half-close leaves the connection readable
 * and configurable. It shares the binding's stop, deadline and retirement; a
 * close or abort still owns the only termination path.
 */
public class TcpStreamOptions <: ClockedIO {
    private let capability: TcpStreamSocketOptions

    init(capability: TcpStreamSocketOptions) { this.capability = capability }

    public prop clock: Clock { get() { capability.clock } }

    /** Returns the kernel's effective value: 0/1 for booleans, bytes for buffers. */
    public func get(name: TcpStreamOptionName, options!: IOOptions = IOOptions()): Int64 {
        capability.query(ioOption(name), options: options)
    }

    /**
     * Applies the settings in order. The whole list is validated and snapshotted
     * before the first syscall: duplicates and buffer requests outside
     * `1..Int32.Max` are refused without touching the socket. A stop or kernel
     * refusal keeps the already applied prefix and propagates the failure; the
     * connection is not torn down.
     */
    public func configure(settings: Array<TcpStreamSetting>, options!: IOOptions = IOOptions()): Unit {
        if (settings.size > 4) { throw IllegalArgumentException("Too many distinct TCP stream settings") }
        /*
         * The application values are translated straight into the provider's
         * closed packet, which materializes and validates them before any
         * admission can register a deadline. There is no second array here, so
         * a custom clock cannot widen the gap between validation and dispatch.
         */
        capability.configureFrom(settings.size, { index => translateSetting(settings[index]) },
            options: options)
    }

    static func ioOption(name: TcpStreamOptionName): ProviderTcpOption {
        match (name) {
            case NoDelay => ProviderTcpOption.NoDelay
            case KeepAlive => ProviderTcpOption.KeepAlive
            case ReceiveBuffer => ProviderTcpOption.ReceiveBuffer
            case SendBuffer => ProviderTcpOption.SendBuffer
        }
    }

    static func translateSetting(setting: TcpStreamSetting): ProviderTcpSetting {
        match (setting) {
            case TcpStreamSetting.NoDelay(on) => ProviderTcpSetting.NoDelay(on)
            case TcpStreamSetting.KeepAlive(on) => ProviderTcpSetting.KeepAlive(on)
            case TcpStreamSetting.ReceiveBuffer(bytes) =>
                if (bytes <= 0) { throw IllegalArgumentException("TCP receive buffer must fit a positive Int32") }
                ProviderTcpSetting.ReceiveBuffer(bytes)
            case TcpStreamSetting.SendBuffer(bytes) =>
                if (bytes <= 0) { throw IllegalArgumentException("TCP send buffer must fit a positive Int32") }
                ProviderTcpSetting.SendBuffer(bytes)
        }
    }

    static func settingTag(setting: TcpStreamSetting): Int64 {
        match (setting) {
            case TcpStreamSetting.NoDelay(_) => 0
            case TcpStreamSetting.KeepAlive(_) => 1
            case TcpStreamSetting.ReceiveBuffer(_) => 2
            case TcpStreamSetting.SendBuffer(_) => 3
        }
    }
}

/** The TCP option capability of this connection, if it was assembled through
 * the TCP option entry point. Computed from the delivered views. */
public func tcpStreamOptions(views: StreamViews): Option<TcpStreamOptions> {
    tcpStreamSocketOptions(views).map { capability => TcpStreamOptions(capability) }
}

/** Read-only options of a listening Internet TCP socket, not its accepted streams. */
public enum TcpListenerOptionName {
    | ReuseAddress
    | ReusePort
    | ReceiveBuffer
    | SendBuffer
    | Ipv6Only
}
