package local_mode_view

import oros.bytes.ByteView

func cannotRetainLocalArray(): ByteView {
    let bytes = Array<Byte>(1, repeat: 42) @local!
    ByteView(bytes)
}
