package linux_probe_surface

import oros.io.EngineLimits
import oros_linux.*

func directProbe(): Unit {
    LinuxProbe()
    ()
}

func directGate(): Unit {
    LinuxGate.BeforeTake
    ()
}

func mutate(engine: LinuxEngine): Unit {
    engine.armEngineGate(1)
}

func injectFile(): Unit {
    LinuxEngine(EngineLimits(8192, 1, 1), 1024, 4096, probe: None)
    ()
}

func injectCombined(): Unit {
    LinuxCombined(EngineLimits(8192, 1, 1), 1024, 4096, probe: None)
    ()
}

func qualifyFile(): Unit {
    linuxEngineWithProbe(EngineLimits(8192, 1, 1), 1024, 4096)
    ()
}

func qualifyCombined(): Unit {
    linuxCombinedWithProbe(EngineLimits(8192, 1, 1), 1024, 4096)
    ()
}
