package oros_pure_io_example

import oros.bytes.ByteView
import oros.io.BufferedWriter

private class Sink {
    let output = Array<Byte>(3, repeat: 0)
    var cursor: Int64 = 0
    var closes: Int64 = 0

    func write(view: ByteView): Int64 {
        for (i in 0..view.size) { output[cursor + i] = view[i] }
        cursor += view.size
        view.size
    }
}

main() {
    let sink = Sink()
    let writer = BufferedWriter({ view => sink.write(view) }, { => () }, { => sink.closes++ }, capacity: 2)
    let input: Array<Byte> = [0x58, 0x61, 0x62, 0x63, 0x59]
    try {
        if (writer.write(ByteView(input).slice(1, 3)) != 3) {
            throw IllegalStateException("Buffered write did not accept the whole view")
        }
    } finally {
        writer.close()
    }
    writer.close()
    if (sink.cursor != 3 || sink.output[0] != 0x61 || sink.output[1] != 0x62 ||
        sink.output[2] != 0x63 || sink.closes != 1) {
        throw IllegalStateException("Incorrect output or repeated sink close")
    }
    println("PASS pure-io")
}