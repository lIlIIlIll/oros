package oros.http

import oros.io.IOOptions
import std.deriving.Derive

/** Graceful retirement lets authorized exchanges finish. A security replacement
 * additionally stops work and revokes views still owned by the old generation. */
@Derive[Equatable]
public enum HttpPoolRetirementMode {
    | Graceful
    | SecurityReplacement
}

/** Proof of actual retirement of one sealed client pool. A stopped waiter never
 * takes ownership of ongoing cleanup. A terminal refusal keeps its slot held. */
public class HttpPoolRetirement {
    private let checkRetired: () -> Bool
    private let waitRetired: (IOOptions) -> Unit

    init(isRetired: () -> Bool, awaitRetired: (IOOptions) -> Unit) {
        checkRetired = isRetired
        waitRetired = awaitRetired
    }

    public prop isRetired: Bool { get() { checkRetired() } }

    /** Waits on the original pool clock. This operation neither closes resources
     * nor reports success before their existing owners actually retire them. */
    public func awaitRetired(options!: IOOptions = IOOptions()): Unit { waitRetired(options) }
}
