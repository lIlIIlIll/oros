package oros.net

/** Settings applied while the new UDP socket is still private and unbound. */
public struct UdpBindOptions {
    public let reuseAddress: Bool
    public let reusePort: Bool
    public let ipv6Only: ?Bool
    public let receiveBufferBytes: ?Int32
    public let sendBufferBytes: ?Int32

    public init(reuseAddress!: Bool = false, reusePort!: Bool = false, ipv6Only!: ?Bool = None,
        receiveBufferBytes!: ?Int64 = None, sendBufferBytes!: ?Int64 = None) {
        this.reuseAddress = reuseAddress
        this.reusePort = reusePort
        this.ipv6Only = ipv6Only
        this.receiveBufferBytes = checkedSocketBufferSize(receiveBufferBytes)
        this.sendBufferBytes = checkedSocketBufferSize(sendBufferBytes)
    }
}

/** Names of kernel settings. Bind-only settings are queryable, not mutable. */
public enum UdpSocketOptionName {
    | ReuseAddress
    | ReusePort
    | Ipv6Only
    | Broadcast
    | ReceiveBuffer
    | SendBuffer
    | MulticastTtl
    | MulticastHopLimit
    | MulticastLoopback
    | MulticastInterface
}

/** Mutable UDP options. Buffer sizes are positive requests, not guarantees;
 * effective values may be rounded or clamped by the kernel. Interface zero
 * requests the default route. */
public enum UdpSocketSetting {
    | Broadcast(Bool)
    | ReceiveBuffer(Int64)
    | SendBuffer(Int64)
    | MulticastTtl(UInt8)
    | MulticastHopLimit(UInt8)
    | MulticastLoopback(Bool)
    | MulticastInterface(UInt32)
}
