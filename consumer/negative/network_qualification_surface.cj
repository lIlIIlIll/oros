package network_qualification_surface

import oros_linux.net.*

func injectEndpointFence(): Unit {
    onNextEndpointFenceForQualification({ => () })
    onNextEndpointCloseFollowerForQualification({ => () })
}

func stageShutdown(): Unit {
    armStagedShutdownForQualification()
    awaitStagedShutdownForQualification()
    awaitShutdownFencedForQualification()
    releaseStagedShutdownForQualification()
}

func interruptChannel(): Unit {
    awaitNetworkLiveParkForQualification()
    breakNextCommandChannelForQualification()
    awaitNetworkHintEofForQualification()
}

func interruptFinalHint(): Unit {
    armNetworkFinalHintFaultForQualification()
    networkFinalHintPeerReadForQualification()
    ()
}

func transferOwnership(): Unit {
    armConnectHandOffForQualification(1)
    armAcceptHandOffForQualification(1)
    awaitConnectHandOffForQualification(1)
    awaitAcceptHandOffForQualification(1)
    releaseConnectHandOffForQualification(1)
    releaseAcceptHandOffForQualification(1)
    handOffSealedBeforeDetachForQualification()
    handOffAbandonsForQualification()
    ()
}
