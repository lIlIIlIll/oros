/*
 * Regression tests for the stable connection-candidate plan, adapted from
 * Wirestack `src/internal/connector/attempt_plan_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-network.md).
 *
 * Changed for Oros: fixtures are `IPSocketAddress` values, so every assertion
 * covers the whole endpoint (family, address octets, IPv6 zone and port). The
 * upstream alternation, family preference, duplicate removal and IPv6-zone
 * cases are kept; the candidate bound, its prefix property, single-family
 * exhaustion and the argument errors are added for this port.
 */
package oros.net

@When[test]
import std.collection.ArrayList
@When[test]
import std.net.{IPAddress, IPSocketAddress, IPv6Address}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func v4(last: Byte, port!: UInt16 = 443): IPSocketAddress {
    IPSocketAddress("192.0.2.${last}", port)
}

@When[test]
private func v6(last: Byte, zone!: UInt32 = 0, port!: UInt16 = 443): IPSocketAddress {
    let octets = Array<Byte>(16, repeat: 0)
    octets[0] = 0x20
    octets[1] = 0x01
    octets[15] = last
    let base = IPv6Address.readBigEndian(octets)
    let address: IPAddress = if (zone == 0) { base } else { base.scope(zone) }
    IPSocketAddress(address, port)
}

@When[test]
private func expectPlanCount(what: String, actual: Int64, expected: Int64): Unit {
    if (actual != expected) {
        throw IllegalStateException("${what}: ${actual} != ${expected}")
    }
}

@When[test]
private func expectPlanEndpoint(what: String, actual: IPSocketAddress,
    expected: IPSocketAddress): Unit {
    if (actual != expected) {
        throw IllegalStateException("${what}: ${actual} != ${expected}")
    }
    if (actual.isIPv6() != expected.isIPv6()) {
        throw IllegalStateException("${what}: address family differs")
    }
    if (actual.port != expected.port) {
        throw IllegalStateException("${what}: port ${actual.port} != ${expected.port}")
    }
}

@When[test]
private func expectPlanRejected(what: String, action: () -> Unit): Unit {
    try {
        action()
    } catch (_: IllegalArgumentException) {
        return
    }
    throw IllegalStateException("${what}: expected an argument error")
}

@When[test]
@Test
class AttemptPlanTest {
    /*
     * Upstream `alternatesFamiliesAndPreservesFamilyOrder`: the first unique
     * endpoint decides the first family, and each family keeps its own order.
     */
    @TestCase
    func alternatesFamiliesAndPreservesFamilyOrder(): Unit {
        let plan = buildAttemptPlan([v6(1), v6(2), v4(1), v4(2), v6(3)])
        let candidates = plan.candidates
        expectPlanCount("candidate count", candidates.size, 5)
        expectPlanEndpoint("candidate 0", candidates[0].endpoint, v6(1))
        expectPlanEndpoint("candidate 1", candidates[1].endpoint, v4(1))
        expectPlanEndpoint("candidate 2", candidates[2].endpoint, v6(2))
        expectPlanEndpoint("candidate 3", candidates[3].endpoint, v4(2))
        expectPlanEndpoint("candidate 4", candidates[4].endpoint, v6(3))
        for (index in 0..candidates.size) {
            expectPlanCount("candidate ordinal", candidates[index].ordinal, index)
            expectPlanCount("candidate port", Int64(candidates[index].endpoint.port), 443)
        }
        /* Family ordinals are per family, not global positions. */
        expectPlanCount("ipv6 family ordinal 0", candidates[0].familyOrdinal, 0)
        expectPlanCount("ipv4 family ordinal 0", candidates[1].familyOrdinal, 0)
        expectPlanCount("ipv6 family ordinal 1", candidates[2].familyOrdinal, 1)
        expectPlanCount("ipv4 family ordinal 1", candidates[3].familyOrdinal, 1)
        expectPlanCount("ipv6 family ordinal 2", candidates[4].familyOrdinal, 2)
    }

    /*
     * Upstream `firstFamilyControlsPreferenceAndDuplicatesAreRemoved`: the
     * first address wins the family preference and repeated endpoints collapse.
     */
    @TestCase
    func firstFamilyControlsPreferenceAndDuplicatesAreRemoved(): Unit {
        let plan = buildAttemptPlan([v4(1, port: 80), v6(1, port: 80), v4(1, port: 80),
            v6(1, port: 80), v4(2, port: 80)])
        let candidates = plan.candidates
        expectPlanCount("deduplicated count", candidates.size, 3)
        expectPlanEndpoint("ipv4 first", candidates[0].endpoint, v4(1, port: 80))
        expectPlanEndpoint("ipv6 second", candidates[1].endpoint, v6(1, port: 80))
        expectPlanEndpoint("ipv4 second", candidates[2].endpoint, v4(2, port: 80))
        if (candidates[0].endpoint.isIPv6()) {
            throw IllegalStateException("The first unique address did not control family preference")
        }
    }

    /* Upstream: distinct IPv6 zones are distinct endpoints, not duplicates. */
    @TestCase
    func distinctIpv6ZonesAreNotDeduplicated(): Unit {
        let plan = buildAttemptPlan([v6(1, zone: 2u32), v6(1, zone: 3u32)])
        let candidates = plan.candidates
        expectPlanCount("zoned candidate count", candidates.size, 2)
        expectPlanEndpoint("zone 2 candidate", candidates[0].endpoint, v6(1, zone: 2u32))
        expectPlanEndpoint("zone 3 candidate", candidates[1].endpoint, v6(1, zone: 3u32))
        expectPlanCount("zone 2 family ordinal", candidates[0].familyOrdinal, 0)
        expectPlanCount("zone 3 family ordinal", candidates[1].familyOrdinal, 1)
    }

    /* The same address in an unscoped form stays a third, distinct endpoint. */
    @TestCase
    func scopedAndUnscopedAddressesStayDistinct(): Unit {
        let plan = buildAttemptPlan([v6(1), v6(1, zone: 2u32), v6(1)])
        expectPlanCount("scoped and unscoped count", plan.candidates.size, 2)
        if (!plan.candidates[1].endpoint.isIPv6()) {
            throw IllegalStateException("A scoped candidate lost its family")
        }
        expectPlanEndpoint("unscoped candidate", plan.candidates[0].endpoint, v6(1))
        expectPlanEndpoint("scoped candidate", plan.candidates[1].endpoint, v6(1, zone: 2u32))
    }

    /* A single family is emitted in its own order, never alternating with none. */
    @TestCase
    func singleFamilyExhaustionKeepsOriginalOrder(): Unit {
        let onlyV4 = buildAttemptPlan([v4(1), v6(1), v4(2), v4(3), v6(2)])
        let candidates = onlyV4.candidates
        expectPlanCount("mixed count", candidates.size, 5)
        expectPlanEndpoint("mixed 0", candidates[0].endpoint, v4(1))
        expectPlanEndpoint("mixed 1", candidates[1].endpoint, v6(1))
        expectPlanEndpoint("mixed 2", candidates[2].endpoint, v4(2))
        expectPlanEndpoint("mixed 3", candidates[3].endpoint, v6(2))
        expectPlanEndpoint("mixed 4", candidates[4].endpoint, v4(3))

        let v4Only = buildAttemptPlan([v4(3), v4(1), v4(2)])
        expectPlanCount("v4-only count", v4Only.candidates.size, 3)
        expectPlanEndpoint("v4-only 0", v4Only.candidates[0].endpoint, v4(3))
        expectPlanEndpoint("v4-only 1", v4Only.candidates[1].endpoint, v4(1))
        expectPlanEndpoint("v4-only 2", v4Only.candidates[2].endpoint, v4(2))
    }

    /*
     * The bound is the prefix of the complete interleaving. A leading run of
     * one family must not truncate the input before the other family is seen.
     */
    @TestCase
    func limitKeepsTheCompleteInterleavedPrefix(): Unit {
        let plan = buildAttemptPlan([v6(1), v6(2), v6(3), v6(4), v4(1), v4(2)], limit: 3)
        let candidates = plan.candidates
        expectPlanCount("bounded count", candidates.size, 3)
        expectPlanEndpoint("bounded 0", candidates[0].endpoint, v6(1))
        expectPlanEndpoint("bounded 1", candidates[1].endpoint, v4(1))
        expectPlanEndpoint("bounded 2", candidates[2].endpoint, v6(2))
        expectPlanCount("bounded ipv6 family ordinal 1", candidates[2].familyOrdinal, 1)

        let full = buildAttemptPlan([v6(1), v6(2), v6(3), v6(4), v4(1), v4(2)])
        let whole = full.candidates
        expectPlanCount("unbounded count", whole.size, 6)
        for (index in 0..candidates.size) {
            expectPlanEndpoint("prefix ${index}", candidates[index].endpoint, whole[index].endpoint)
        }
    }

    /*
     * A long same-family run must not evict the other family from the prefix,
     * and storage stays bounded per family: only `limit` entries per family are
     * needed to compute the first `limit` interleaved candidates.
     */
    @TestCase
    func longSameFamilyRunKeepsTheOtherFamilyInThePrefix(): Unit {
        let addresses = ArrayList<IPSocketAddress>()
        for (index in 0..40) { addresses.add(v4(Byte(index + 1))) }
        addresses.add(v6(9))
        addresses.add(v4(200))
        let plan = buildAttemptPlan(addresses.toArray(), limit: 5)
        let candidates = plan.candidates
        expectPlanCount("bounded prefix count", candidates.size, 5)
        expectPlanEndpoint("prefix 0", candidates[0].endpoint, v4(1))
        expectPlanEndpoint("prefix 1", candidates[1].endpoint, v6(9))
        expectPlanEndpoint("prefix 2", candidates[2].endpoint, v4(2))
        expectPlanEndpoint("prefix 3", candidates[3].endpoint, v4(3))
        expectPlanEndpoint("prefix 4", candidates[4].endpoint, v4(4))
        expectPlanCount("ipv4 family ordinals stay consecutive", candidates[3].familyOrdinal, 2)

        /* The same input without a bound still starts with these candidates. */
        let whole = buildAttemptPlan(addresses.toArray(), limit: 8).candidates
        for (index in 0..candidates.size) {
            expectPlanEndpoint("prefix ${index} is unchanged", whole[index].endpoint, candidates[index].endpoint)
        }
    }

    /* The default bound applies when the caller does not choose one. */
    @TestCase
    func defaultLimitBoundsTheEmittedPlan(): Unit {
        let addresses = Array<IPSocketAddress>(AttemptPlan.MaximumLimit + 8, { index =>
            if (index % 2 == 0) { v4(Byte(index % 255)) } else { v6(Byte(index % 255)) }
        })
        let plan = buildAttemptPlan(addresses)
        expectPlanCount("default count", plan.candidates.size, AttemptPlan.DefaultLimit)
        let widest = buildAttemptPlan(addresses, limit: AttemptPlan.MaximumLimit)
        expectPlanCount("maximum count", widest.candidates.size, AttemptPlan.MaximumLimit)
    }

    /* Upstream `rejectsEmptyCandidatesAndNegativeDelay`, plus the new bound. */
    @TestCase
    func rejectsEmptyCandidatesInvalidLimitAndNegativeDelay(): Unit {
        expectPlanRejected("empty candidates", { =>
            let _ = buildAttemptPlan(Array<IPSocketAddress>())
        })
        expectPlanRejected("negative delay", { =>
            let _ = buildAttemptPlan([v4(1)], attemptDelay: Duration.Zero - Duration.nanosecond)
        })
        expectPlanRejected("zero limit", { =>
            let _ = buildAttemptPlan([v4(1)], limit: 0)
        })
        expectPlanRejected("negative limit", { =>
            let _ = buildAttemptPlan([v4(1)], limit: -1)
        })
        expectPlanRejected("limit above the hard bound", { =>
            let _ = buildAttemptPlan([v4(1)], limit: AttemptPlan.MaximumLimit + 1)
        })
    }

    /* The stored plan is not reachable through the caller's input array. */
    @TestCase
    func planOwnsItsInput(): Unit {
        let input = [v4(1), v6(1)]
        let plan = buildAttemptPlan(input, attemptDelay: 5 * Duration.millisecond)
        input[0] = v4(9)
        expectPlanEndpoint("stored candidate 0", plan.candidates[0].endpoint, v4(1))
        expectPlanEndpoint("stored candidate 1", plan.candidates[1].endpoint, v6(1))
        if (plan.attemptDelay != 5 * Duration.millisecond) {
            throw IllegalStateException("The plan lost its scheduled delay")
        }
    }
}
