package process_qualification_surface

import oros_linux.*

func armQualificationOnlyProcessFault(): Unit {
    armProcessQualification()
    beforeToolSubmission({ => () })
    parkProcessWakeFailure({ _: Int32 => () }, { => () })
}
