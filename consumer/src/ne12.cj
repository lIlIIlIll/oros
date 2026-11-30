package oros_consumer

/*
 * NE12: initialization stopped mid-handshake. The window sits inside the native
 * handshake, before any engine is published, so it is driven through the same
 * public native entry points the provider uses; see `consumer/native/ne12_probe.c`.
 */
foreign {
    func oros_ne12_init_stop(): Int32
}

func ne12InitStop(): Unit {
    if (unsafe { oros_ne12_init_stop() } != 0) {
        throw IllegalStateException("NE12: stopping during initialization did not retire in order")
    }
    println("[nm] M6 NE12 stopped-mid-handshake joined=1 candidate-retired listener-retired native-freed")
}
