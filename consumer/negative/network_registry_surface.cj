package network_registry_surface

import oros_linux.net.*

func inspectTransfer(): Unit {
    handOffBeforeAdoptForQualification()
    handOffAdoptedBeforeCommitForQualification()
    handOffCommittedForQualification()
    handOffDetachedBeforeDecisionForQualification()
    disarmHandOffStagesForQualification()
}

func inspectRegistry(): Unit {
    armSubmittedReturnParkForQualification()
    awaitSubmittedReturnParkForQualification()
    releaseSubmittedReturnParkForQualification()
    registryCountsForQualification()
    awaitNetworkRecordsObservedForQualification(1)
    refusalRegistryForQualification()
    ()
}

func inspectDispatcher(): Unit {
    awaitNetworkIdleParkForQualification()
    awaitManagedWaitForQualification()
    networkHintReadsForQualification()
    ()
}

func inspectHintFailure(): Unit {
    wrapNextNetworkHintReadForQualification({ read => read() }, { => () })
}

func refuseStorage(failure: Error): Unit {
    refuseNetworkStorageForQualification("report", failure)
}
