package oros_local_mode

import oros.bytes.ByteView

// Only the copied bytes belong to the caller's region. The view keeps its original backing array.
exclave func localCopy(view: ByteView): Array<Byte> @local! {
    Array<Byte>(view.size, { i => view[i] }) @local!
}

func requireBytes(actual: Array<Byte> @local?, expected: Array<Byte>): Unit {
    if (actual.size != expected.size) { throw IllegalStateException("Wrong byte count") }
    for (i in 0..expected.size) {
        if (actual[i] != expected[i]) { throw IllegalStateException("Wrong byte at ${i}") }
    }
}

main() {
    let backing: Array<Byte> @~local = [10, 0, 255, 20]
    let view = ByteView(backing).slice(1, 2)
    let snapshot: Array<Byte> @local! = localCopy(view)
    backing[1] = 7
    requireBytes(snapshot, [0, 255])
    requireBytes(view.toArray(), [7, 255])
    requireBytes(localCopy(ByteView.empty), [])
    println("PASS local-mode")
}
