package oros.net

import oros.bytes.ByteView

/** One received Unix datagram. An unnamed source is a real kernel observation. */
public struct UnixDatagram {
    public let source: UnixEndpoint
    public let transferred: Int64
    public let datagramBytes: Int64

    public init(source: UnixEndpoint, transferred: Int64, datagramBytes: Int64) {
        if (transferred < 0 || datagramBytes < transferred) {
            throw IllegalArgumentException("Datagram prefix must fit the datagram")
        }
        this.source = source
        this.transferred = transferred
        this.datagramBytes = datagramBytes
    }

    public prop truncated: Bool { get() { transferred < datagramBytes } }
}

/** An owned retained prefix, including empty and deliberately truncated datagrams. */
public struct UnixDatagramReceiveResult {
    public let datagram: UnixDatagram
    public let payload: ByteView

    public init(datagram: UnixDatagram, payload: ByteView) {
        if (payload.size != datagram.transferred) {
            throw IllegalArgumentException("Unix datagram payload must match the reported prefix")
        }
        this.datagram = datagram
        this.payload = payload
    }
}
