package resolver_qualification_surface

import oros_linux.net.resolver.*

func refuseDecisionStorage(failure: Error): Unit {
    refuseResolverDecisionForQualification(failure)
}
