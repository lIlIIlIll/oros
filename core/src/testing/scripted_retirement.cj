package oros.testing

import oros.io.*
import std.sync.Monitor

/*
 * Stages of the one scripted request. The provider moves forward only, and only
 * through the single owner method belonging to each edge, so a test reads the
 * exact boundary it reached instead of inferring it from timing.
 *
 * `Ready` is a constructed but unattached binding; `Attached` means `attach`
 * returned. `Delegating` is the private window between taking the request and
 * a successful `ProviderHost.delegate`; a stop delivered there is latched but
 * not public. `Accepted` is only set once the stop notification is registered
 * and `delegate` returned, so it already means "installed and genuinely
 * delegated". `Stopped` says the stop notification was delivered; it is not a
 * result. `Published` says the final record was sealed with `publish`; it is
 * not observable and the admission's resources are still held. `Retired` says
 * `authorityRetired` returned them, which is the only step that makes the
 * result observable. `Abandoned` is a terminal state of the script itself: no
 * further edge may be taken, and every waiter must stop.
 */
public enum RetirementStage <: ToString {
    | Ready
    | Attached
    | Delegating
    | Accepted
    | Stopped
    | Published
    | Retired
    | Abandoned

    /* Value equality so a test can branch on the stage without matching twice. */
    public operator func ==(other: RetirementStage): Bool {
        match ((this, other)) {
            case (Ready, Ready) => true
            case (Attached, Attached) => true
            case (Delegating, Delegating) => true
            case (Accepted, Accepted) => true
            case (Stopped, Stopped) => true
            case (Published, Published) => true
            case (Retired, Retired) => true
            case (Abandoned, Abandoned) => true
            case _ => false
        }
    }

    public operator func !=(other: RetirementStage): Bool { !(this == other) }

    public func toString(): String {
        match (this) {
            case Ready => "Ready"
            case Attached => "Attached"
            case Delegating => "Delegating"
            case Accepted => "Accepted"
            case Stopped => "Stopped"
            case Published => "Published"
            case Retired => "Retired"
            case Abandoned => "Abandoned"
        }
    }
}

/* Script-local failures, so a caller can tell them from host state errors. */
public class ScriptedRetirementException <: Exception {
    public init(message: String) { super(message) }
}

/*
 * The provider-owned authority for the scripted request. It latches the first
 * stop class and refuses every later one, which is what the host arbitration
 * expects from a bounded, non-allocating implementation.
 */
class ScriptedRetirementAuthority <: RequestAuthority {
    private let gate = Monitor()
    private var latched: ?IOErrorKind = None

    public func install(initialStop: Option<IOErrorKind>): Unit {
        synchronized(gate) {
            if (latched.isNone()) { latched = initialStop }
        }
    }

    public func offerStop(kind: IOErrorKind): Bool {
        synchronized(gate) {
            if (latched.isSome()) { return false }
            latched = kind
            true
        }
    }
}

/*
 * A one-request script for the two boundaries `scripted.cj` cannot reach: a
 * late result that arrives after the stop notification, and the retirement of
 * the original authority that must happen before an observer is resumed.
 *
 * The script drives a real `ProviderEngine` through the public
 * `ProviderBinding` / `ProviderHost` contracts only. It schedules no work,
 * waits on no timer, and never treats a stop notification as retirement: the
 * stop callback only records state, and the late result is a separate step the
 * test performs explicitly.
 *
 * Ownership is a strict chain: `publishLate` requires `Stopped`, and `retire`
 * requires `Published`. Each edge is claimed atomically before it runs, so two
 * callers cannot both seal or both retire, and no edge is published before it
 * has actually happened. The optional in-claim barrier runs before any
 * irreversible action, so a barrier that throws releases the claim and leaves
 * the registration and the record untouched for a retry.
 *
 * The script is one-shot. A later ordinary request is settled through
 * `decideBeforeDelegation` with an explicit `IOErrorKind.Other` "script
 * exhausted" candidate, so a stop that won first is still the published
 * result; that failure is not source EOF and not a data result.
 */
public class ScriptedRetirementBinding <: ProviderBinding {
    private let gate = Monitor()
    private let prefix: Array<Byte>
    private var authorityValue: Option<ScriptedRetirementAuthority> = None
    @When[test]
    private var nextAttachFailure: Option<Error> = None
    private var stageValue = RetirementStage.Ready
    private var observedStopValue: Option<StopState> = None
    private var stopNotificationsValue: Int64 = 0
    private var stopKindValue: Int32 = 0
    private var ordinaryValue: Int64 = 0
    private var closesValue: Int64 = 0
    private var shutdownsValue: Int64 = 0
    private var publishedPrefixValue: Int64 = 0
    private var hostValue: Option<ProviderHost> = None
    private var admissionValue: Option<Admission> = None
    private var destinationValue: Option<Array<Byte>> = None
    /* The capacity the host admitted this read with; the borrow bound. */
    private var capacityValue: Int64 = 0
    private var stopContextValue: Option<StopContext> = None
    private var stopTokenValue: Option<RegistrationToken> = None
    /* One-shot claims: each edge is taken at most once, before it runs. */
    private var publishing = false
    private var retiring = false
    private var publishClaimRejectionsValue: Int64 = 0
    private var retireClaimRejectionsValue: Int64 = 0
    /*
     * A one-shot test seam run while an edge holds its claim and before that
     * edge does anything irreversible. It lets a test hold one attempt inside
     * the claim so a competing attempt is refused there deterministically, and
     * it lets a test make the edge fail before it commits anything.
     */
    private var claimBarrier: Option<() -> Unit> = None
    private var beforeDelegate: Option<() -> Unit> = None
    /*
     * The exhausted settlement's own seam, run after admission and immediately
     * before the host is asked. It is separate from the edge barrier so no
     * caller can reach a spent request through the publish/retire contract.
     */
    private var beforeDecisionBarrier: Option<() -> Unit> = None

    /* Snapshot the source so the caller can change it after construction. */
    public init(prefix: Array<Byte>) { this.prefix = prefix.clone() }

    public prop stage: RetirementStage { get() { synchronized(gate) { stageValue } } }

    /* The stop state this provider saw in its own callback; None before it runs. */
    public prop observedStop: Option<StopState> { get() { synchronized(gate) { observedStopValue } } }

    /* Stop notifications delivered to this provider, repeats included. */
    public prop stopNotifications: Int64 { get() { synchronized(gate) { stopNotificationsValue } } }

    /* Ordinary requests actually dispatched here, later generations included. */
    public prop ordinaryRequests: Int64 { get() { synchronized(gate) { ordinaryValue } } }

    public prop closeInvocations: Int64 { get() { synchronized(gate) { closesValue } } }

    public prop shutdowns: Int64 { get() { synchronized(gate) { shutdownsValue } } }

    /* Bytes the script committed to the caller's destination at `publishLate`. */
    public prop publishedPrefix: Int64 { get() { synchronized(gate) { publishedPrefixValue } } }

    /* The capacity the host admitted the scripted read with. */
    public prop admittedCapacity: Int64 { get() { synchronized(gate) { capacityValue } } }

    /*
     * Times an edge was refused solely because a concurrent caller already
     * claimed it. This is the directed negative: a losing caller that instead
     * failed for a stale stage never reaches here.
     */
    public prop publishClaimRejections: Int64 {
        get() { synchronized(gate) { publishClaimRejectionsValue } }
    }

    public prop retireClaimRejections: Int64 {
        get() { synchronized(gate) { retireClaimRejectionsValue } }
    }

    /* The host binding after this script stopped; None once retired or abandoned. */
    public prop hostHeld: Bool { get() { synchronized(gate) { hostValue.isSome() } } }

    /* True while the caller's array is still borrowed by this provider. */
    public prop borrowHeld: Bool { get() { synchronized(gate) { destinationValue.isSome() } } }

    /*
     * Arms the next edge's in-claim barrier. The barrier runs while that edge
     * holds its claim but before it removes the registration, touches the
     * borrowed array, or calls the host, so a barrier that throws leaves the
     * script exactly as it was and the edge can be retried.
     */
    public func armClaimBarrier(barrier: () -> Unit): Unit {
        synchronized(gate) {
            if (claimBarrier.isSome()) {
                throw ScriptedRetirementException("A claim barrier is already armed")
            }
            claimBarrier = Some(barrier)
        }
    }

    /* Runs once after stop registration and before delegation, outside host and script locks. */
    public func armBeforeDelegate(action: () -> Unit): Unit {
        synchronized(gate) {
            if ((stageValue != RetirementStage.Ready && stageValue != RetirementStage.Attached) ||
                beforeDelegate.isSome()) {
                throw ScriptedRetirementException("The pre-delegation action must be armed once before the first read")
            }
            beforeDelegate = Some(action)
        }
    }

    /*
     * Arms the exhausted settlement's pre-decision seam. Its failure is not a
     * provider fault: the thrown exception becomes the candidate the host
     * arbitrates, so the admission is still settled and never stranded.
     */
    public func armBeforeDecision(barrier: () -> Unit): Unit {
        synchronized(gate) {
            if (beforeDecisionBarrier.isSome()) {
                throw ScriptedRetirementException("A before-decision barrier is already armed")
            }
            beforeDecisionBarrier = Some(barrier)
        }
    }

    /* Runs and clears the armed barrier. Called under no lock, claim held. */
    private func runClaimBarrier(): Unit {
        let barrier = synchronized(gate) {
            let armed = claimBarrier
            claimBarrier = None
            armed
        }
        if (let Some(action) <- barrier) { action() }
    }

    @When[test]
    func failNextAdapterAllocationForTest(failure: Error): Unit {
        synchronized(gate) { nextAttachFailure = Some(failure) }
    }

    @When[test]
    private func createAdapter(host: ProviderHost): ScriptedRetirementAdapter {
        if (let Some(error) <- nextAttachFailure) { nextAttachFailure = None; throw error }
        ScriptedRetirementAdapter(host, this)
    }

    @When[!test]
    private func createAdapter(host: ProviderHost): ScriptedRetirementAdapter {
        ScriptedRetirementAdapter(host, this)
    }

    public func attach(host: ProviderHost): AttachedProvider {
        synchronized(gate) {
            if (stageValue != RetirementStage.Ready || hostValue.isSome()) {
                throw ScriptedRetirementException("A scripted binding attaches once")
            }
            let adapter = createAdapter(host)
            hostValue = Some(host)
            stageValue = RetirementStage.Attached
            gate.notifyAll()
            adapter
        }
    }

    /*
     * A notification says the stop reached this provider. It is recorded, not
     * acted on: no publish, no unregister and no throw from a callback. A
     * repeated delivery never rewrites the class the first one latched.
     */
    private func noteStop(context: StopContext): Unit {
        let state = context.state()
        synchronized(gate) {
            stopNotificationsValue++
            if (observedStopValue.isNone()) {
                observedStopValue = Some(state)
                stopKindValue = match (state.kind) {
                    case Some(kind) => kind.statusCode
                    case None => IOErrorKind.Cancelled.statusCode
                }
            }
            /*
             * `Stopped` is only public once the registration is installed and
             * the host really owns the request. A stop delivered inside
             * `register` is latched here and promoted by `beginRead`, so waiting
             * for `Stopped` can never race a missing delegation.
             */
            if (stageValue == RetirementStage.Accepted) {
                stageValue = RetirementStage.Stopped
            }
            gate.notifyAll()
        }
    }

    /*
     * Takes the request and delegates it. The stage becomes `Accepted` only
     * after the notification is registered and `delegate` returned.
     *
     * Before delegation, a failure unregisters any acquired token and settles
     * the original error through the host's pre-delegation decision.
     */
    func beginRead(host: ProviderHost, admitted: AdmittedRequest, destination: Array<Byte>,
        capacity: Int64): Unit {
        var claimed = false
        synchronized(gate) {
            ordinaryValue++
            if (stageValue == RetirementStage.Attached) {
                claimed = true
                admissionValue = Some(admitted.admission)
                destinationValue = Some(destination)
                capacityValue = capacity
                stageValue = RetirementStage.Delegating
                gate.notifyAll()
            }
        }
        if (!claimed) {
            /* The script is spent; the host decides between this and a stop. */
            settleExhausted(host, admitted.admission)
            return
        }
        let context = admitted.context.stop
        synchronized(gate) { stopContextValue = Some(context) }
        var token: Option<RegistrationToken> = None
        let authority = try {
            let prepared = ScriptedRetirementAuthority()
            token = Some(context.register({ => noteStop(context) }))
            let action = synchronized(gate) {
                let armed = beforeDelegate
                beforeDelegate = None
                armed
            }
            if (let Some(run) <- action) { run() }
            host.delegate(admitted.admission, prepared)
            prepared
        } catch (e: Exception) {
            abandonRead(host, admitted.admission, context, token, Completion(0, raised: Some(e)))
            return
        } catch (e: Error) {
            abandonRead(host, admitted.admission, context, token, Completion(0, raisedError: Some(e)))
            return
        }
        synchronized(gate) {
            authorityValue = Some(authority)
            stopTokenValue = token
            /* A stop latched during register or before delegation is promoted here. */
            stageValue = if (observedStopValue.isSome()) { RetirementStage.Stopped } else { RetirementStage.Accepted }
            gate.notifyAll()
        }
    }

    private func abandonRead(host: ProviderHost, admission: Admission, context: StopContext,
        token: Option<RegistrationToken>, candidate: Completion): Unit {
        if (let Some(registration) <- token) { context.unregister(registration) }
        synchronized(gate) {
            beforeDelegate = None
            hostValue = None
            admissionValue = None
            destinationValue = None
            stopContextValue = None
        }
        host.publish(admission, host.decideBeforeDelegation(admission, candidate), true)
        synchronized(gate) {
            stageValue = RetirementStage.Abandoned
            gate.notifyAll()
        }
    }

    /*
     * The late result. It requires the stop notification first, claims the edge
     * atomically, runs the barrier while nothing is irreversible yet, retires
     * the notification, writes the exact borrowed prefix, and only then commits
     * the record with `publish`. `publish` seals; the observer is not resumed
     * and the admission's resources stay held.
     */
    public func publishLate(): Int64 {
        var context: Option<StopContext> = None
        var token: Option<RegistrationToken> = None
        var host: Option<ProviderHost> = None
        var admission: Option<Admission> = None
        var destination: Option<Array<Byte>> = None
        var capacity: Int64 = 0
        var kind: Int32 = 0
        synchronized(gate) {
            /*
             * The claim is tested before the stage, so a concurrent attempt is
             * refused because the edge is already claimed — not because it
             * observed a stage the winner has not committed yet.
             */
            if (publishing) {
                publishClaimRejectionsValue++
                throw ScriptedRetirementException("publishLate is already running")
            }
            if (stageValue != RetirementStage.Stopped) {
                throw ScriptedRetirementException("publishLate requires a delivered stop notification")
            }
            publishing = true
            context = stopContextValue
            token = stopTokenValue
            host = hostValue
            admission = admissionValue
            destination = destinationValue
            capacity = capacityValue
            kind = stopKindValue
        }
        /*
         * Barrier first: nothing above this line has changed the registration,
         * the borrow or the record, so a throwing barrier is fully recoverable.
         */
        try {
            runClaimBarrier()
        } catch (e: Exception) {
            releasePublishClaim()
            throw e
        } catch (e: Error) {
            releasePublishClaim()
            throw e
        }
        /* The notification is retired before the record is sealed. */
        synchronized(gate) { stopTokenValue = None }
        if (let Some(stop) <- context) {
            if (let Some(registration) <- token) { stop.unregister(registration) }
        }
        /*
         * Only the admitted capacity and the array the host handed over bound
         * this write: a script longer than the admission never exceeds either.
         */
        let committed = copyPrefix(destination.getOrThrow(), capacity)
        host.getOrThrow().publish(admission.getOrThrow(),
            Completion(kind, transferred: committed), true)
        synchronized(gate) {
            publishing = false
            stageValue = RetirementStage.Published
            publishedPrefixValue = committed
            gate.notifyAll()
        }
        committed
    }

    /*
     * Returns the admission's resources, which is what makes the result
     * observable. It also drops this provider's whole host chain and the
     * borrowed array, so a retired script holds nothing the host reclaimed.
     */
    public func retire(): Unit {
        var host: Option<ProviderHost> = None
        var admission: Option<Admission> = None
        synchronized(gate) {
            /* Same ordering as `publishLate`, or a claim race is misattributed. */
            if (retiring) {
                retireClaimRejectionsValue++
                throw ScriptedRetirementException("retire is already running")
            }
            if (stageValue != RetirementStage.Published) {
                throw ScriptedRetirementException("retire requires a sealed result")
            }
            retiring = true
            host = hostValue
            admission = admissionValue
        }
        try {
            runClaimBarrier()
        } catch (e: Exception) {
            releaseRetireClaim()
            throw e
        } catch (e: Error) {
            releaseRetireClaim()
            throw e
        }
        synchronized(gate) {
            authorityValue = None
            hostValue = None
            admissionValue = None
            destinationValue = None
            stopContextValue = None
        }
        host.getOrThrow().authorityRetired(admission.getOrThrow())
        synchronized(gate) {
            retiring = false
            stageValue = RetirementStage.Retired
            gate.notifyAll()
        }
    }

    private func releasePublishClaim(): Unit {
        synchronized(gate) {
            publishing = false
            gate.notifyAll()
        }
    }

    private func releaseRetireClaim(): Unit {
        synchronized(gate) {
            retiring = false
            gate.notifyAll()
        }
    }

    private func copyPrefix(destination: Array<Byte>, capacity: Int64): Int64 {
        var limit = destination.size
        if (capacity < limit) { limit = capacity }
        if (prefix.size < limit) { limit = prefix.size }
        var delivered: Int64 = 0
        while (delivered < limit) {
            destination[delivered] = prefix[delivered]
            delivered++
        }
        delivered
    }

    /*
     * Waits for a stage the script can still reach. A stage that is already
     * past, or one that can no longer happen, returns or fails at once instead
     * of sleeping on an edge nobody will take.
     */
    public func awaitStage(expected: RetirementStage): Unit {
        synchronized(gate) {
            while (true) {
                if (stageValue == expected) { return }
                if (stageValue == RetirementStage.Abandoned) {
                    throw ScriptedRetirementException("The script was abandoned before ${expected}")
                }
                if (!canStillReach(expected)) {
                    /* Cannot happen; reaching it would be a contract bug. */
                    if (expected == RetirementStage.Abandoned) {
                        throw ScriptedRetirementException(
                            "Abandoned is unreachable from ${stageValue}")
                    }
                    /* A stage already passed is a valid observation. */
                    return
                }
                gate.wait()
            }
        }
    }

    /*
     * `Abandoned` is only reachable before a request is owned, so a script that
     * already stopped, sealed or retired can never reach it.
     */
    private func canStillReach(expected: RetirementStage): Bool {
        let current = rank(stageValue)
        let target = rank(expected)
        if (target == rank(RetirementStage.Abandoned)) {
            return current <= rank(RetirementStage.Delegating)
        }
        current < target
    }

    private func rank(stage: RetirementStage): Int64 {
        match (stage) {
            case Ready => 0
            case Attached => 1
            case Delegating => 2
            case Accepted => 3
            case Stopped => 4
            case Published => 5
            case Retired => 6
            case Abandoned => 7
        }
    }

    /*
     * The script is spent. The candidate failure is settled by the host so a
     * stop that already won remains the published result.
     */
    private func settleExhausted(host: ProviderHost, admission: Admission): Unit {
        var candidate = Completion(IOErrorKind.Other.statusCode, transferred: 0)
        /* A seam failure becomes the candidate; it never escapes `invoke`. */
        var seamFailure: Option<Exception> = None
        var seamProgramFailure: Option<Error> = None
        let armed = synchronized(gate) {
            let pending = beforeDecisionBarrier
            beforeDecisionBarrier = None
            pending
        }
        if (let Some(action) <- armed) {
            try {
                action()
            } catch (e: Exception) {
                seamFailure = Some(e)
            } catch (e: Error) {
                seamProgramFailure = Some(e)
            }
            if (let Some(e) <- seamFailure) { candidate = Completion(0, raised: Some(e)) }
            if (let Some(e) <- seamProgramFailure) { candidate = Completion(0, raisedError: Some(e)) }
        }
        let chosen = host.decideBeforeDelegation(admission, candidate)
        host.publish(admission, chosen, true)
    }

    func close(host: ProviderHost, admission: Admission): Unit {
        synchronized(gate) { closesValue++ }
        host.publish(admission, Completion(0), true)
    }

    /*
     * A request this script does not model is refused as a provider fault
     * rather than reported as a successful operation.
     */
    func refuseUnscripted(host: ProviderHost, admission: Admission): Unit {
        let chosen = host.decideBeforeDelegation(admission,
            Completion(IOErrorKind.Other.statusCode, transferred: 0))
        host.publish(admission, chosen, true)
    }

    /*
     * The adapter is detached. A binding that never owned a request has no
     * other edge to reach, so it becomes terminal here: the host reference and
     * the borrow go, and any waiter is woken with a definite state.
     */
    func noteShutdown(): Unit {
        synchronized(gate) {
            shutdownsValue++
            beforeDelegate = None
            beforeDecisionBarrier = None
            claimBarrier = None
            if (stageValue == RetirementStage.Ready || stageValue == RetirementStage.Attached) {
                stageValue = RetirementStage.Abandoned
                hostValue = None
                admissionValue = None
                destinationValue = None
                stopContextValue = None
            }
            gate.notifyAll()
        }
    }
}

class ScriptedRetirementAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: ScriptedRetirementBinding

    init(host: ProviderHost, owner: ScriptedRetirementBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            /*
             * The admitted capacity, not the array length, is the borrow bound:
             * a caller may hand a larger array than it let the host admit.
             */
            case ReadSeq(destination, capacity) =>
                owner.beginRead(host, admitted, destination, capacity)
            case Close => owner.close(host, admitted.admission)
            case _ => owner.refuseUnscripted(host, admitted.admission)
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

/*
 * One stream profile for the script: read plus close, no other direction. The
 * payload bound is the largest prefix a test may script.
 */
public func scriptedRetirementCapabilities(payloadBytes: Int64): CapabilitySet {
    CapabilitySet(CapabilitySet.StreamReadOperations, payloadBytes, 4096)
}
