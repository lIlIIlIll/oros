package pipe_factory_clock

import oros.io.{pipeAsync, pipeDirect}
import oros.time.SystemClock

func cannotInjectAsyncClock(): Unit {
    pipeAsync(1, clock: SystemClock())
}

func cannotInjectDirectClock(): Unit {
    pipeDirect(1, clock: SystemClock())
}
