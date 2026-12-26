package process_module_surface

import oros_linux.*

func forgeStreamRelease(): Unit {
    StreamRelease()
    ()
}

func borrowProcessWake(): Unit {
    connectLinuxWake(1, { _: Int32 => 0u8 }, None)
    ()
}
