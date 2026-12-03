package oros_linux.net.resolver

import std.sync.Monitor

const ObserveResolverStorage: Bool = true
private let decisionGate = Monitor()
private var decisionRefusal: ?Error = None

public func refuseResolverDecisionForQualification(error: Error): Unit {
    synchronized(decisionGate) {
        if (decisionRefusal.isSome()) { throw IllegalStateException("Resolver decision refusal already armed") }
        decisionRefusal = Some(error)
    }
}

func checkResolverDecisionStorage(): Unit {
    synchronized(decisionGate) {
        if (let Some(error) <- decisionRefusal) {
            decisionRefusal = None
            throw error
        }
    }
}
