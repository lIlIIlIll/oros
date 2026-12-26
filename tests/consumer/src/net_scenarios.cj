package oros_consumer

func runNetworkScenario(scenario: String, args: Array<String>): Unit {
    match (scenario) {
        case "net-loopback" => linuxNetworkLoopback()
        case "net-stream-parity" => linuxStreamParity()
        case "net-read-shutdown" => linuxReadShutdown()
        case "net-sse-deadline" => linuxSseDeadline()
        case "net-udp-groups" => linuxUdpMulticast(args[1])
        case "net-public-clock" => linuxNetworkClockBudget()
        case "net-public-close" => linuxNetworkCloseContended()
        case "net-public-delivery" => linuxNetworkShutdownDelivery()
        case "net-delivery-witness" => netDeliveryWitness()
        case "net-close-staged" => linuxNetworkStagedClose()
        case "net-settlement" => netSettlement()
        case "net-retiring-credit" => netRetiringCredit()
        case "net-cleanup" => netCleanup()
        case "net-scope-admission" => linuxNetworkScopeAdmission()
        case "net-shutdown-fence" => linuxNetworkStagedShutdown()
        case "net-completion-fault" => linuxNetworkCompletionFault()
        case "net-decided-errno" => netDecidedErrno()
        case "net-hint-read-error" => linuxNetworkHintReadError()
        case "net-final-hint" => linuxNetworkFinalHintFault()
        case "net-registry-witness" => netRegistryVisibility()
        case "net-registry-staging-refusal" => netRegistryStagingRefusal()
        case _ => throw IllegalArgumentException("Unknown network scenario: ${scenario}")
    }
}
