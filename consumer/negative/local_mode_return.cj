package local_mode_return

func cannotReturnInternalArray(): Array<Byte> @local! {
    let bytes = Array<Byte>(1, repeat: 42) @local!
    bytes
}
