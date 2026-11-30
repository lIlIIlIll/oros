package probe_surface

import oros.io.*
import oros.time.Clock

/*
 * The engine must expose no probe type and no per-hook constructor parameter.
 * This file is expected to FAIL to compile; the scenario asserts each
 * rejection exactly.
 *
 * What this does NOT prove: `CompletionStorage.prepare()` is called at the
 * allocation site, so an external implementation that throws still suppresses
 * the operation's completion storage. `beforeCompletionAllocation` is gone, but
 * the equivalent capability remains reachable through a production-shaped
 * seam. P0-02 stays open for that reason; this fixture only pins the removal
 * of the named hooks.
 */

/* 1. No grouped probe type. */
func probes(holders: EngineProbes): Unit {}

/* 2. No dispatch observer parameter. */
func byObserver(limits: EngineLimits, clock: Clock): ProviderEngine {
    ProviderEngine(limits, clock, beforeDispatch: None)
}

/* 3. No per-hook completion-allocation parameter. */
func byStorage(limits: EngineLimits, clock: Clock): ProviderEngine {
    ProviderEngine(limits, clock, beforeCompletionAllocation: None)
}

/* 4. No dispatch gate parameter. */
func byGate(limits: EngineLimits, clock: Clock): ProviderEngine {
    ProviderEngine(limits, clock, beforeInvoke: None)
}
