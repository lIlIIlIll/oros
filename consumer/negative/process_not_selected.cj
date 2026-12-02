package process_not_selected

import oros_linux.*

func attemptUnselectedProcess(): Unit {
    LinuxProcessEngine().shutdown()
}
