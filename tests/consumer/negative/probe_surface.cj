package probe_surface

import oros.io.*
import oros.time.Clock

/*
 * The external consumer cannot name the core reservation policy or inject it
 * through ProviderEngine. Refusal behavior is covered by @When[test] core tests.
 */

/* 1. No grouped probe type. */
func probes(holders: EngineProbes): Unit {}

/* 2. No dispatch observer parameter. */
func byObserver(limits: EngineLimits, clock: Clock): ProviderEngine {
    ProviderEngine(limits, clock, beforeDispatch: None)
}

/* 3. No per-hook completion-allocation parameter. */
func byLegacyAllocationHook(limits: EngineLimits, clock: Clock): ProviderEngine {
    ProviderEngine(limits, clock, beforeCompletionAllocation: None)
}

/* 4. No dispatch gate parameter. */
func byGate(limits: EngineLimits, clock: Clock): ProviderEngine {
    ProviderEngine(limits, clock, beforeInvoke: None)
}
/* 5. Completion storage is not part of the public package. */
func storageType(storage: CompletionStorage): Unit {}

/* 6. The public engine constructor has no storage injection parameter. */
func byStorageConstructor(limits: EngineLimits, clock: Clock): ProviderEngine {
    ProviderEngine(limits, clock, storage: None)
}
