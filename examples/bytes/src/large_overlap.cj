package oros_bytes_example

import oros.bytes.ByteView

/*
 * The pinned compiler lowers a long dynamic Array.copyTo as ascending chunks of
 * 0x7FFFFFF8 bytes. A destination just ahead of the source would then read
 * bytes an earlier chunk overwrote. This probe copies 0x7FFFFFFC bytes, four
 * past that boundary, so the public path must chunk and walk backwards itself.
 */
func verifyLargeForwardOverlap(): Unit {
    let boundary = Int64(Int32.Max) - 7
    let size = boundary + 4
    let data = Array<Byte>(size + 2, repeat: 0)
    data[boundary - 1] = 0x11
    data[boundary] = 0x22
    data[boundary + 1] = 0x33
    data[boundary + 2] = 0x44
    data[boundary + 3] = 0x55
    ByteView(data.slice(0, size)).copyTo(data, destinationOffset: 1)
    if (data[boundary] != 0x11 || data[boundary + 1] != 0x22 || data[boundary + 2] != 0x33 ||
        data[boundary + 3] != 0x44 || data[boundary + 4] != 0x55) {
        throw IllegalStateException("ByteView.copyTo lost forward-overlap bytes beyond one chunk")
    }
}
