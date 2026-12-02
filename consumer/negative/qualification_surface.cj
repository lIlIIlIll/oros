package qualification_surface

import oros.io.*

func readQualificationOnlyLedger(): (Int64, Int64) {
    hostLedgerForQualification()
}

func readQualificationOnlyCalls(): (Int64, Int64) {
    hostCallsForQualification()
}
