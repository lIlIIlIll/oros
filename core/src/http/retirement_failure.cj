package oros.http

import oros.io.{DirectResource, DirectStream}

/*
 * A terminal that fronts another physical owner proves its retirement through
 * this: a protocol wrapper's own close is not an endpoint receipt, and a TLS
 * engine release alone is not one either.
 */
public interface HttpPhysicalRetirementEvidence {
    func physicalRetirementConfirmed(): Bool
}

func requireHttpTransportRetired(resource: DirectResource): Unit {
    if (let Some(unconfirmed) <- missingHttpTransportReceipt(resource)) { throw unconfirmed }
}

func confirmedHttpStreamRetirement(resource: DirectResource): Bool {
    /* A secure duplex cannot present `DirectStream`; its wrapper carries the
     * same physical receipt through this explicit capability. */
    if (let Some(evidence) <- (resource as HttpPhysicalRetirementEvidence)) {
        return evidence.physicalRetirementConfirmed()
    }
    if (let Some(stream) <- (resource as DirectStream)) { return stream.endpointRetirementConfirmed() }
    false
}

func missingHttpTransportReceipt(resource: DirectResource): ?HttpAssemblyException {
    /* A wrapper that states its own physical verdict is authoritative, in both
     * directions: an explicit `false` is a missing receipt, not an absence of
     * evidence. */
    if (let Some(evidence) <- (resource as HttpPhysicalRetirementEvidence)) {
        if (!evidence.physicalRetirementConfirmed()) {
            return Some(HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                "HTTP stream endpoint retirement is unconfirmed"))
        }
        return None
    }
    if (let Some(stream) <- (resource as DirectStream)) {
        if (!stream.endpointRetirementConfirmed()) {
            // A closed-state no-op does not establish who disposed the endpoint.
            return Some(HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                "HTTP stream endpoint retirement is unconfirmed"))
        }
        return None
    }
    None
}

// Delay propagation until the remaining retirement steps have run, preserving identity.
func captureHttpRetirementFailure(retire: () -> Unit): ?() -> Nothing {
    try { retire(); None<() -> Nothing> }
    catch (failure: Exception) { Some({ => throw failure }) }
    catch (failure: Error) { Some({ => throw failure }) }
}
