/*
 * Qualification build only: observation points for the network shutdown fence
 * and for a real completion-channel fault.
 *
 * Nothing here changes what the engine does. Each hook either parks the engine's
 * own caller at a point the engine already reached, or reports that the point
 * was reached. The shipping build replaces this whole file with no-ops
 * (`linux/src/net/network_qualification.cj`), so no hook is reachable from a
 * production artifact and the public API is unchanged either way.
 */
package oros_linux.net

import std.collection.ArrayList
import std.sync.Monitor

const ObserveNetworkFences: Bool = true

private let storageGate = Monitor()
private var storagePhase = ""
private var storageRefusal: ?Error = None

public func refuseNetworkStorageForQualification(phase: String, cause: Error): Unit {
    synchronized(storageGate) {
        if (storageRefusal.isSome()) { throw IllegalStateException("Network storage refusal already armed") }
        storagePhase = phase
        storageRefusal = Some(cause)
    }
}

func checkNetworkStorageForQualification(phase: String): Unit {
    synchronized(storageGate) {
        if (storagePhase == phase) {
            if (let Some(error) <- storageRefusal) {
                storageRefusal = None
                throw error
            }
        }
    }
}

/* ---- endpoint fence (existing) ---- */

private let endpointFenceGate = Monitor()
private var endpointFenceWitness: Option<() -> Unit> = None
private var endpointCloseFollowerWitness: Option<() -> Unit> = None

public func onNextEndpointFenceForQualification(witness: () -> Unit): Unit {
    synchronized(endpointFenceGate) {
        if (endpointFenceWitness.isSome()) { throw IllegalStateException("Endpoint fence witness already armed") }
        endpointFenceWitness = Some(witness)
    }
}

func noteNetworkEndpointFenced(): Unit {
    let witness = synchronized(endpointFenceGate) {
        let next = endpointFenceWitness
        endpointFenceWitness = None
        next
    }
    if (let Some(signal) <- witness) { signal() }
}

public func onNextEndpointCloseFollowerForQualification(witness: () -> Unit): Unit {
    synchronized(endpointFenceGate) {
        if (endpointCloseFollowerWitness.isSome()) {
            throw IllegalStateException("Endpoint close follower witness already armed")
        }
        endpointCloseFollowerWitness = Some(witness)
    }
}

func noteNetworkEndpointCloseFollower(): Unit {
    let witness = synchronized(endpointFenceGate) {
        let next = endpointCloseFollowerWitness
        endpointCloseFollowerWitness = None
        next
    }
    if (let Some(signal) <- witness) { signal() }
}

/* ---- staged acquisition parked inside a public stop callback ---- */

private let stageGate = Monitor()
private var stageArmed = false
private var stageEntered = false
private var stageReleased = false
private var shutdownFenced = false
private var stageFailure: Option<Exception> = None

/*
 * Arms the next acquisition to park inside its own stop registration, after the
 * request is pinned, prepared and charged and after the caller's deadline was
 * handed to the public clock, but before the native submission.
 */
public func armStagedShutdownForQualification(): Unit {
    synchronized(stageGate) {
        if (stageArmed) { throw IllegalStateException("Staged shutdown witness already armed") }
        stageArmed = true
        stageEntered = false
        stageReleased = false
        shutdownFenced = false
        stageFailure = None
    }
}

/*
 * Called by the engine from inside `acquire`, in the public stop-registration
 * window. Parks until the test releases it, so the engine's admission debt is
 * held open by a live acquisition that the reactor has never seen.
 */
func holdStagedShutdown(): Unit {
    synchronized(stageGate) {
        if (!stageArmed) { return }
        stageEntered = true
        stageGate.notifyAll()
        while (!stageReleased && stageFailure.isNone()) { stageGate.wait() }
        if (let Some(error) <- stageFailure) { throw error }
    }
}

/* Blocks until an acquisition is parked in that window. */
public func awaitStagedShutdownForQualification(): Unit {
    let failure = synchronized(stageGate) {
        while (!stageEntered && stageFailure.isNone()) { stageGate.wait() }
        stageFailure
    }
    if (let Some(error) <- failure) { throw error }
    if (!stageEntered) { throw IllegalStateException("No acquisition entered the staging window") }
}

/* Called by the engine once shutdown has fenced admission and notified. */
func noteNetworkShutdownFenced(): Unit {
    synchronized(stageGate) { shutdownFenced = true; stageGate.notifyAll() }
}

/* Blocks until `shutdown` has latched its fence. */
public func awaitShutdownFencedForQualification(): Unit {
    synchronized(stageGate) {
        while (!shutdownFenced) { stageGate.wait() }
    }
}

/*
 * Ends the park. The parked acquisition then observes the engine as stopping
 * and withdraws, exactly as it would if the fence had won the race on its own.
 */
public func releaseStagedShutdownForQualification(): Unit {
    synchronized(stageGate) {
        if (!stageEntered) { throw IllegalStateException("No acquisition is parked in the staging window") }
        if (stageArmed) { stageArmed = false }
        stageReleased = true
        stageGate.notifyAll()
    }
}

/* ---- completion-channel fault witness ---- */

/*
 * The fault is produced by retiring the internal command lane, so the next
 * control wake fails for real and the production latch runs. Its completion-lane
 * EOF then reaches the dispatcher's own parked read; this file only reports that
 * the read came back, never that it was broken from here.
 */
private let hintEofGate = Monitor()
private var hintEofSeen = false
private var submitted = false

public func breakNextCommandChannelForQualification(): Unit {
    unsafe { ol_test_net_break_next_command() }
}

foreign {
    func ol_test_net_arm_final_hint_fault(): Unit
    func ol_test_net_final_hint_peer_read(): Int32
}

public func armNetworkFinalHintFaultForQualification(): Unit {
    unsafe { ol_test_net_arm_final_hint_fault() }
}

public func networkFinalHintPeerReadForQualification(): Int32 {
    unsafe { ol_test_net_final_hint_peer_read() }
}

private var hintParked = false

/* Called by the dispatcher immediately before it reads the adopted lane. */
func noteNetworkHintPark(): Unit {
    synchronized(hintEofGate) { hintParked = true; hintEofGate.notifyAll() }
}

/* Before staging, an idle dispatcher can only be waiting on the completion lane. */
public func awaitNetworkIdleParkForQualification(): Unit {
    synchronized(hintEofGate) {
        while (!hintParked) { hintEofGate.wait() }
    }
}

/* Called by the engine once a submission has really reached the reactor. */
func noteNetworkRequestSubmitted(): Unit {
    synchronized(hintEofGate) { submitted = true; hintEofGate.notifyAll() }
}

/*
 * Blocks until a request is really submitted and the dispatcher is about to
 * park on the borrowed completion lane. Either fact alone is not the window
 * under test: before the submission the lane cannot carry a decision, and
 * before the park the fault would be released by the drain loop instead.
 */
public func awaitNetworkLiveParkForQualification(): Unit {
    synchronized(hintEofGate) {
        while (!(hintParked && submitted)) { hintEofGate.wait() }
    }
}

/*
 * The managed-only wait, observed with the state the dispatcher entered it
 * under. `stopping` is the fence, `submitted` is the number of undecided native
 * records, and `staging` is the number of charged but unsubmitted requests.
 *
 * When this latches with `stopping && submitted == 0 && staging > 0`, the
 * dispatcher is parked on the engine's own monitor while the only outstanding
 * debt is managed. That is the claim a fence-only observation cannot make.
 */
private var managedWaitEntered = false
private var managedWaitFenced = false
private var managedWaitSubmitted: Int64 = -1
private var managedWaitStaging: Int64 = -1
private var managedWaitOnly = false

func noteNetworkManagedWait(stopping: Bool, submitted: Int64, staging: Int64): Unit {
    synchronized(hintEofGate) {
        managedWaitEntered = true
        managedWaitFenced = stopping
        managedWaitSubmitted = submitted
        managedWaitStaging = staging
        managedWaitOnly = stopping && submitted == 0 && staging > 0
        hintEofGate.notifyAll()
    }
}

/* Number of real completion-lane bytes the dispatcher has consumed so far. */
private var hintReads: Int64 = 0

func noteNetworkHintRead(): Unit {
    synchronized(hintEofGate) {
        hintReads++
        hintEofGate.notifyAll()
    }
}

public func networkHintReadsForQualification(): Int64 {
    synchronized(hintEofGate) { hintReads }
}

/*
 * Blocks until the dispatcher really parked on the managed monitor, and returns
 * the state it parked under. A fence notification alone is not enough: this only
 * latches inside the wait itself.
 */
public func awaitManagedWaitForQualification(): (Bool, Int64, Int64, Bool) {
    synchronized(hintEofGate) {
        while (!managedWaitEntered) { hintEofGate.wait() }
        (managedWaitFenced, managedWaitSubmitted, managedWaitStaging, managedWaitOnly)
    }
}

/* Called by the dispatcher when the adopted lane really reported EOF. */
func noteNetworkHintEof(): Unit {
    synchronized(hintEofGate) { hintEofSeen = true; hintEofGate.notifyAll() }
}

/* Blocks until the caller's own reader observed EOF on the lane. */
public func awaitNetworkHintEofForQualification(): Unit {
    synchronized(hintEofGate) {
        while (!hintEofSeen) { hintEofGate.wait() }
    }
}

/* ---- connect/accept hand-off windows ---- */

/*
 * The decided native record and its managed publication are separate facts. A
 * qualification run parks the engine's own caller at one of three stages the
 * hand-off already reaches, so a cancellation or deadline can be pinned to
 * exactly one side of an ordering that is otherwise a race:
 *
 *   1. `BeforeAdopt` — the descriptor left the native record but nothing adopted
 *      it; this caller is its only owner, so a winning stop closes it directly.
 *   2. `AdoptedBeforeCommit` — the stream lane adopted the descriptor and the
 *      publication intent is not sealed; a winning stop aborts the binding.
 *   3. `Committed` — publication is sealed; a stop from here on cannot cancel the
 *      connection, so it must still be delivered and stay duplex.
 *
 * Each arm is tagged with the side it parks (connect or accept), so one side can
 * be held while the other completes normally; neither consumes the other's
 * barrier. Nothing here decides a race: the engine's own latch does.
 */
const ObserveHandOffStages: Bool = true

private let handOffGate = Monitor()
private var handOffArmed = false
private var handOffOps: Option<ArrayList<Int32>> = None
private var handOffStages: Option<ArrayList<Int32>> = None
private var handOffEntered: Option<ArrayList<Bool>> = None
private var handOffReleased: Option<ArrayList<Bool>> = None
private var abandonRaw: Int64 = 0
private var abandonBinding: Int64 = 0

public func handOffBeforeAdoptForQualification(): Int32 { NetHandOffStage.BeforeAdopt }

public func handOffAdoptedBeforeCommitForQualification(): Int32 { NetHandOffStage.AdoptedBeforeCommit }

public func handOffCommittedForQualification(): Int32 { NetHandOffStage.Committed }

public func handOffSealedBeforeDetachForQualification(): Int32 { NetHandOffStage.SealedBeforeDetach }

public func handOffDetachedBeforeDecisionForQualification(): Int32 { NetHandOffStage.DetachedBeforeDecision }

/* Arms one stage for one side. Repeated arms queue in submission order. */
private func armHandOffLocked(opcode: Int32, stage: Int32): Unit {
    synchronized(handOffGate) {
        if (handOffOps.isNone()) {
            handOffArmed = true
            handOffOps = Some(ArrayList<Int32>())
            handOffStages = Some(ArrayList<Int32>())
            handOffEntered = Some(ArrayList<Bool>())
            handOffReleased = Some(ArrayList<Bool>())
        }
        handOffOps.getOrThrow().add(opcode)
        handOffStages.getOrThrow().add(stage)
        handOffEntered.getOrThrow().add(false)
        handOffReleased.getOrThrow().add(false)
        handOffGate.notifyAll()
    }
}

public func armConnectHandOffForQualification(stage: Int32): Unit {
    armHandOffLocked(NetOp.Connect, stage)
}

public func armAcceptHandOffForQualification(stage: Int32): Unit {
    armHandOffLocked(NetOp.Accept, stage)
}

/* The slot this (opcode, stage) pair is waiting on, or -1 when unarmed. */
private func handOffSlotLocked(opcode: Int32, stage: Int32): Int64 {
    match (handOffOps) {
        case Some(ops) =>
            let stages = handOffStages.getOrThrow()
            let released = handOffReleased.getOrThrow()
            var index: Int64 = 0
            while (index < ops.size) {
                if (ops[index] == opcode && stages[index] == stage && !released[index]) { return index }
                index++
            }
            -1
        case None => -1
    }
}

/* Parks only the armed side and stage, on the caller or dispatcher as appropriate. */
func handOffPark(opcode: Int32, stage: Int32): Unit {
    synchronized(handOffGate) {
        if (!handOffArmed) { return }
        let slot = handOffSlotLocked(opcode, stage)
        if (slot < 0) { return }
        let entered = handOffEntered.getOrThrow()
        let released = handOffReleased.getOrThrow()
        entered[slot] = true
        handOffGate.notifyAll()
        while (!released[slot]) { handOffGate.wait() }
    }
}

/* Blocks until the armed side is parked in that window; a stall is a failure. */
private func awaitHandOffLocked(opcode: Int32, stage: Int32): Unit {
    synchronized(handOffGate) {
        var slot = handOffSlotLocked(opcode, stage)
        while (slot < 0) {
            if (!handOffGate.wait(timeout: Duration.second * 10)) {
                throw IllegalStateException("Hand-off stage was never armed")
            }
            slot = handOffSlotLocked(opcode, stage)
        }
        while (!handOffEntered.getOrThrow()[slot]) {
            if (!handOffGate.wait(timeout: Duration.second * 10)) {
                throw IllegalStateException("Hand-off stage was never entered")
            }
        }
    }
}

public func awaitConnectHandOffForQualification(stage: Int32): Unit {
    awaitHandOffLocked(NetOp.Connect, stage)
}

public func awaitAcceptHandOffForQualification(stage: Int32): Unit {
    awaitHandOffLocked(NetOp.Accept, stage)
}

/* Ends one park. The engine's caller then continues from that stage. */
private func releaseHandOffLocked(opcode: Int32, stage: Int32): Unit {
    synchronized(handOffGate) {
        let slot = handOffSlotLocked(opcode, stage)
        if (slot < 0) { throw IllegalStateException("Hand-off stage was not armed") }
        if (!handOffEntered.getOrThrow()[slot]) {
            throw IllegalStateException("Hand-off stage was never entered")
        }
        handOffReleased.getOrThrow()[slot] = true
        handOffGate.notifyAll()
    }
}

public func releaseConnectHandOffForQualification(stage: Int32): Unit {
    releaseHandOffLocked(NetOp.Connect, stage)
}

public func releaseAcceptHandOffForQualification(stage: Int32): Unit {
    releaseHandOffLocked(NetOp.Accept, stage)
}

/* Releases every barrier, so a failed run cannot strand a parked caller. */
public func disarmHandOffStagesForQualification(): Unit {
    synchronized(handOffGate) {
        handOffArmed = false
        if (let Some(released) <- handOffReleased) {
            var index: Int64 = 0
            while (index < released.size) { released[index] = true; index++ }
        }
        /* A later arm must start a fresh generation, not inherit the old lists. */
        handOffOps = None
        handOffStages = None
        handOffEntered = None
        handOffReleased = None
        handOffGate.notifyAll()
    }
}

/* Counts the hand-off owners that really released their resource. */
func noteHandOffAbandon(binding: Bool): Unit {
    synchronized(handOffGate) {
        if (binding) { abandonBinding++ } else { abandonRaw++ }
    }
}

/* Raw descriptor closes and adopted-binding aborts, counted separately. */
public func handOffAbandonsForQualification(): (Int64, Int64) {
    synchronized(handOffGate) { (abandonRaw, abandonBinding) }
}

/* ---- registry witness: what `jobs` held when a record was observed ---- */

private let registryGate = Monitor()
private var submittedParkArmed = false
private var submittedParkCount = 0i64
private var submittedParkReleased = false
private var recordsObserved: Int64 = 0
private var recordsRegistered: Int64 = 0
private var recordsUnregistered: Int64 = 0

/*
 * Parks the submitting caller after the native submission and before it returns,
 * outside the engine gate and outside the observation monitor. In the fixed
 * order the grant is already registered here; in a submit-then-register order
 * this same site is before registration.
 */
func holdSubmittedBeforeReturn(): Unit {
    synchronized(registryGate) {
        if (!submittedParkArmed) { return }
        submittedParkCount++
        registryGate.notifyAll()
        while (!submittedParkReleased) { registryGate.wait() }
    }
}

public func armSubmittedReturnParkForQualification(): Unit {
    synchronized(registryGate) {
        if (submittedParkArmed) { throw IllegalStateException("Submission park already armed") }
        submittedParkArmed = true
        submittedParkCount = 0
        submittedParkReleased = false
    }
}

public func awaitSubmittedReturnParkForQualification(count!: Int64 = 1): Unit {
    if (count <= 0) { throw IllegalArgumentException("Expected a positive number of submissions") }
    synchronized(registryGate) {
        while (submittedParkCount < count) { registryGate.wait() }
    }
}

public func releaseSubmittedReturnParkForQualification(): Unit {
    synchronized(registryGate) {
        submittedParkReleased = true
        submittedParkArmed = false
        registryGate.notifyAll()
    }
}

/* Called with the result of the record's own registry lookup. */
func noteNetworkRecordObserved(registered: Bool): Unit {
    synchronized(registryGate) {
        recordsObserved++
        if (registered) { recordsRegistered++ } else { recordsUnregistered++ }
        registryGate.notifyAll()
    }
}

/*
 * Report for the unregistered branch. The lookup above already counted the
 * miss, so this only replays the notice the dispatcher gave it.
 */
func noteNetworkRecordUnregistered(): Unit {
    synchronized(registryGate) { registryGate.notifyAll() }
}

/* ---- refused submission: what the registry held after its own rollback ---- */

private let refusalGate = Monitor()
private var refusalsSeen: Int64 = 0
private var refusalsRegistered: Int64 = 0
private var refusalLive: Int64 = -1

/*
 * Called under the engine gate from the refusal branch, after that request
 * removed its own association and before anything else can. `registered` is the
 * snapshot for this exact request, so it separates a missing rollback (`true`)
 * from the later `withdraw` removal (`false`).
 */
func noteNetworkRefusalRollback(registered: Bool, live: Int64): Unit {
    synchronized(refusalGate) {
        refusalsSeen++
        if (registered) { refusalsRegistered++ }
        refusalLive = live
    }
}

/* (refusals, still-registered, live jobs at the last refusal). */
public func refusalRegistryForQualification(): (Int64, Int64, Int64) {
    synchronized(refusalGate) { (refusalsSeen, refusalsRegistered, refusalLive) }
}

/*
 * (observed, registered) — every decided record is one of the two, and both are
 * incremented under one lock only after `jobs` was really looked up. The pair is
 * therefore an atomic statement about that lookup, never a report taken before
 * it: a record observed while the association was still unpublished shows up as
 * `observed` without `registered`.
 */
public func registryCountsForQualification(): (Int64, Int64) {
    synchronized(registryGate) { (recordsObserved, recordsRegistered) }
}

/*
 * Blocks until the dispatcher has observed `target` decided records in total and
 * then reports the same pair. `target` is a caller-supplied baseline plus the
 * delta it expects, so an unrelated record (the send of the very datagram under
 * test, for instance) can never satisfy the wait on its own. A pass without an
 * observation would say nothing about ordering, so the wait is bounded.
 */
public func awaitNetworkRecordsObservedForQualification(target: Int64): (Int64, Int64) {
    synchronized(registryGate) {
        while (recordsObserved < target) {
            if (!registryGate.wait(timeout: Duration.second * 5)) {
                /*
                 * The counts are reported with the timeout: a dispatcher that
                 * looked this record up while `jobs` was still empty reports
                 * the miss through `unregistered`, not by timing out either.
                 */
                throw IllegalStateException("No decided record reached the dispatcher " +
                    "(target=${target} observed=${recordsObserved} " +
                    "registered=${recordsRegistered} unregistered=${recordsUnregistered})")
            }
        }
        (recordsObserved, recordsRegistered)
    }
}

/* ---- real hint read wrapper and shutdown follower ---- */

private let hintFailureGate = Monitor()
private var nextHintWrapper: Option<(() -> Int64) -> Int64> = None
private var nextShutdownFollower: Option<() -> Unit> = None

/* Armed before the engine is created, so no read can race the arm. */
public func wrapNextNetworkHintReadForQualification(wrap: (() -> Int64) -> Int64,
    follower: () -> Unit): Unit {
    synchronized(hintFailureGate) {
        if (nextHintWrapper.isSome() || nextShutdownFollower.isSome()) {
            throw IllegalStateException("Network hint wrapper is already armed")
        }
        nextHintWrapper = Some(wrap)
        nextShutdownFollower = Some(follower)
    }
}

func readNetworkHintForQualification(read: () -> Int64): Int64 {
    let wrap = synchronized(hintFailureGate) {
        let armed = nextHintWrapper
        nextHintWrapper = None
        armed
    }
    if (let Some(action) <- wrap) { return action(read) }
    read()
}

func noteNetworkShutdownFollower(): Unit {
    let follower = synchronized(hintFailureGate) {
        let armed = nextShutdownFollower
        nextShutdownFollower = None
        armed
    }
    if (let Some(signal) <- follower) { signal() }
}
