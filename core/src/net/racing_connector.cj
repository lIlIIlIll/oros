/* Adapted from Wirestack d496a242, src/internal/connector/happy_eyeballs.cj
 * (Apache-2.0). One caller drives staggered starts on the dialer's clock.
 * The coordinator owns every proposed connection until all attempts retire. */
package oros.net

import oros.concurrent.{CancellationSource, ScopeTask, TaskScope, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, MonotonicInstant}
import std.collection.ArrayList
import std.sync.{AtomicBool, Monitor}

/**
 * A fresh caller-owned witness for one TCP opening. Unconfirmed endpoint
 * disposal is sticky even when a different primary failure is thrown.
 * No mark does not prove an opening is finished.
 */
public class TcpDialRetirement {
    private let unconfirmed = AtomicBool(false)
    private let workersGate = Monitor()
    private let workers = ArrayList<TaskScope>()
    public init() {}
    public prop hasUnconfirmedDisposal: Bool { get() { unconfirmed.load() } }
    func recordUnconfirmed(): Unit { unconfirmed.store(true) }

    /** True when waiting for the opening from this thread would join itself.
     * Use before a blocking retirement wait; unrelated openings are independent. */
    public func isCurrentDialWorker(): Bool {
        if (let Some(scope) <- TaskScope.current()) {
            return synchronized(workersGate) { workers.any({ owner => refEq(owner, scope) }) }
        }
        false
    }

    func enterWorker(): Unit {
        let scope = TaskScope.current().getOrThrow()
        synchronized(workersGate) { workers.add(scope) }
    }

    // Scope-stop callbacks can run after runOne returns, on the very same
    // worker. Drop participation only after all those scopes have joined.
    func workersJoined(): Unit { synchronized(workersGate) { workers.clear() } }
}

public enum ConnectDisposition { | Winner | LateSuccess | Failed | NotStarted }

public struct ConnectAttemptResult {
    public let candidate: ConnectCandidate
    public let disposition: ConnectDisposition
    public let startedAt: ?MonotonicInstant
    public let finishedAt: MonotonicInstant
    public let error: ?Exception

    internal init(candidate: ConnectCandidate, disposition: ConnectDisposition,
        start: ?MonotonicInstant, end: MonotonicInstant, error!: ?Exception = None) {
        this.candidate = candidate
        this.disposition = disposition
        startedAt = start
        finishedAt = end
        this.error = error
    }
}

public struct RacedConnection {
    public let connection: TcpConnection
    private let records: Array<ConnectAttemptResult>
    public prop attempts: Array<ConnectAttemptResult> { get() { records.clone() } }
    internal init(connection: TcpConnection, records: Array<ConnectAttemptResult>) {
        this.connection = connection
        this.records = records
    }
}

public class ConnectRaceFailure <: IOException {
    private let records: Array<ConnectAttemptResult>
    /** True only when the coordinator exhausted every candidate without a winner or cleanup branch. */
    public let allCandidatesFailed: Bool
    public let cleanupError: ?Error
    public prop attempts: Array<ConnectAttemptResult> { get() { records.clone() } }
    internal init(records: Array<ConnectAttemptResult>, errors: Array<Exception>) {
        super(IOErrorKind.Other, "All TCP connection candidates failed", causes: errors)
        this.records = records
        cleanupError = None
        allCandidatesFailed = true
    }
    internal init(primary: IOException, records: Array<ConnectAttemptResult>, errors: Array<Exception>, cleanup: ?Error) {
        super(primary.kind, primary.transferred, nativeStatus: primary.nativeStatus, causes: errors)
        this.records = records
        this.cleanupError = cleanup
        allCandidatesFailed = false
    }
}

/** Race an already resolved, bounded plan inside an active `spawnScoped` owner.
 * After the owner's final successful
 * stop check selects a proposal, late cancellation cannot revoke it. Return
 * waits for every started scope, including late connection disposal. */
public func connectRacing(dialer: TcpDialer, plan: AttemptPlan, options!: IOOptions = IOOptions(),
    timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None): RacedConnection {
    raceResolved(dialer, plan, NetworkBudget(dialer.clock, options: options, policy: timeouts), observer, None)
}

func raceResolved(dialer: TcpDialer, plan: AttemptPlan, parent: NetworkBudget, observer: ?NetworkObserver,
    retirement: ?TcpDialRetirement): RacedConnection {
    let clock = dialer.clock
    let budget = parent.forStage(NetworkStage.TcpConnect)
    budget.options.checkActive(clock)
    if (TaskScope.current().isNone()) { throw IllegalStateException("Racing TCP requires an active Oros task scope") }
    let race = TcpRace(dialer, clock, plan, budget, observer, retirement)
    let selected = try {
        race.execute()
        race.transferWinner()
    } catch (error: IOException) { throw race.stopFailure(error) }
    catch (error: Exception) {
        race.discardAfterFailure()
        throw error
    } catch (error: Error) {
        race.discardAfterFailure()
        throw error
    }
    if (let Some(winner) <- selected) { return winner }
    race.exhausted()
}

private class TcpRace {
    private let dialer: TcpDialer
    private let clock: Clock
    private let budget: NetworkBudget
    private let observer: ?NetworkObserver
    private let retirement: ?TcpDialRetirement
    private let candidates: Array<ConnectCandidate>
    private let delay: Duration
    private let stop = CancellationSource()
    private let gate = Monitor()
    private let tasks: Array<Option<ScopeTask<Unit>>>
    private let reports: Array<Option<ConnectAttemptResult>>
    private var offered: ?(TcpConnection, ?ObservedNetworkAttempt) = None
    private var sealed = false
    private var completed: Int64 = 0
    private var fatal: Option<() -> Unit> = None
    private var unconfirmedDisposal = false

    init(dialer: TcpDialer, clock: Clock, plan: AttemptPlan, budget: NetworkBudget, observer: ?NetworkObserver,
        retirement: ?TcpDialRetirement) {
        this.dialer = dialer
        this.clock = clock
        this.budget = budget
        this.observer = observer
        this.retirement = retirement
        candidates = plan.candidates
        delay = plan.attemptDelay
        tasks = Array<Option<ScopeTask<Unit>>>(candidates.size, repeat: None)
        reports = Array<Option<ConnectAttemptResult>>(candidates.size, repeat: None)
    }

    func execute(): Unit {
        budget.options.withAdditionalCancellation(stop.token, { child =>
            budget.options.withStopNotifications(clock, { => wake() }, { =>
                try { drive(child) } finally {
                    synchronized(gate) { sealed = true }
                    try { stop.cancel() } finally { joinAll() }
                }
            })
        })
    }

    private func drive(child: IOOptions): Unit {
        var next: Int64 = 0
        var due = clock.now()
        while (true) {
            let action = synchronized(gate) {
                // Only the owner decides. This read covers the original scope,
                // inherited stop, caller token and deadline, not a worker scope.
                budget.options.checkActive(clock)
                if (let Some(raise) <- fatal) { raise() }
                if (offered.isSome() || completed == candidates.size) { sealed = true; return }
                next < candidates.size && (completed == next || clock.now() >= due)
            }
            if (action) {
                let candidate = candidates[next]
                if (next + 1 < candidates.size) { due = clock.now() + delay }
                tasks[next] = Some(spawnScoped { runOne(candidate, child) })
                next++
            } else if (next < candidates.size) {
                let alarm = clock.scheduleWake(due, { => wake() })
                try { waitForChange(Some(due), next) } finally { alarm.cancelWake() }
            } else { waitForChange(None, next) }
        }
    }

    private func waitForChange(due: ?MonotonicInstant, started: Int64): Unit {
        synchronized(gate) {
            while (offered.isNone() && fatal.isNone() && completed != candidates.size) {
                budget.options.checkActive(clock)
                if (let Some(at) <- due && (completed == started || clock.now() >= at)) { return }
                gate.wait()
            }
        }
    }

    private func runOne(candidate: ConnectCandidate, child: IOOptions): Unit {
        try {
            if (let Some(witness) <- retirement) { witness.enterWorker() }
            let start = clock.now()
            let (connected, observed) = try {
                child.checkActive(clock)
                if (let Some(sink) <- observer) {
                    let (connection, attempt) = observeNetworkCall(sink, Some(candidate.ordinal + 1), clock, budget,
                        { => dialer.connect(candidate.endpoint, options: child) })
                    (connection, Some(attempt))
                } else { (dialer.connect(candidate.endpoint, options: child), None<ObservedNetworkAttempt>) }
            } catch (error: Exception) {
                reports[candidate.ordinal] = Some(ConnectAttemptResult(candidate, ConnectDisposition.Failed,
                    Some(start), clock.now(), error: Some(error)))
                return
            }
            var retained = false
            try {
                let end = clock.now()
                synchronized(gate) {
                    retained = !sealed && offered.isNone()
                    if (retained) { offered = Some((connected, observed)) }
                    reports[candidate.ordinal] = Some(ConnectAttemptResult(candidate,
                        if (retained) { ConnectDisposition.Winner } else { ConnectDisposition.LateSuccess }, Some(start), end))
                    gate.notifyAll()
                }
            } finally { if (!retained) { abort(connection: connected) } }
        } catch (error: Exception) { recordFatal({ => throw error }) }
        catch (error: Error) { recordFatal({ => throw error }) }
        finally { synchronized(gate) { completed++; gate.notifyAll() } }
    }

    private func recordFatal(raise: () -> Unit): Unit {
        synchronized(gate) { if (fatal.isNone()) { fatal = Some(raise) }; gate.notifyAll() }
    }
    private func wake(): Unit { synchronized(gate) { gate.notifyAll() } }

    private func joinAll(): Unit {
        for (item in tasks) {
            if (let Some(task) <- item) {
                try { task.await() } catch (error: Exception) { recordFatal({ => throw error }) }
                catch (error: Error) { recordFatal({ => throw error }) }
            }
        }
        if (let Some(witness) <- retirement) { witness.workersJoined() }
    }

    func transferWinner(): ?RacedConnection {
        if (let Some(raise) <- fatal) { raise() }
        if (unconfirmedDisposal) { throw IOException(IOErrorKind.Faulted, "TCP race disposal is unconfirmed", transferred: 0) }
        if (let Some((connection, observed)) <- offered) {
            let ordered = snapshot(false)
            let winner = RacedConnection(connection, ordered)
            if (let Some(sink) <- observer && let Some(attempt) <- observed) {
                reportUnscheduled(sink, ordered)
                sink.report(NetworkEventKind.TcpConnected, NetworkEventOutcome.Succeeded, attempt, clock)
            }
            return Some(winner)
        }
        None
    }

    func exhausted(): Nothing {
        let ordered = snapshot(false)
        let causes = Array<Exception>(ordered.size, { i => ordered[i].error.getOrThrow() })
        throw ConnectRaceFailure(ordered, causes)
    }

    // All started scopes have retired. Only a plan entry that never obtained a
    // task receives NotExecuted, including neither a failed nor a losing dial.
    private func reportUnscheduled(sink: NetworkObserver, ordered: Array<ConnectAttemptResult>): Unit {
        for (i in 0..ordered.size) {
            if (let ConnectDisposition.NotStarted <- ordered[i].disposition && tasks[i].isNone()) {
                let attempt = sink.begin(Some(ordered[i].candidate.ordinal + 1))
                sink.report(attempt.completed, NetworkEventOutcome.NotExecuted, attempt, clock)
            }
        }
    }

    private func snapshot(rejected: Bool): Array<ConnectAttemptResult> {
        let end = clock.now()
        Array<ConnectAttemptResult>(reports.size, { i =>
            if (let Some(item) <- reports[i]) {
                if (let ConnectDisposition.Winner <- item.disposition && rejected) {
                    ConnectAttemptResult(item.candidate, ConnectDisposition.LateSuccess, item.startedAt, item.finishedAt)
                } else { item }
            } else { ConnectAttemptResult(candidates[i], ConnectDisposition.NotStarted, None, end) }
        })
    }

    func stopFailure(primary: IOException): ConnectRaceFailure {
        let errors = ArrayList<Exception>()
        errors.add(primary)
        var fatalCleanup: ?Error = None
        if (let Some(raise) <- fatal) {
            try { raise() } catch (error: Exception) {
                if (!refEq(primary, error)) { errors.add(error) }
            } catch (error: Error) { fatalCleanup = Some(error) }
        }
        try { discardProposal() } catch (error: Exception) { errors.add(error) }
        catch (error: Error) { if (fatalCleanup.isNone()) { fatalCleanup = Some(error) } }
        ConnectRaceFailure(primary, snapshot(true), errors.toArray(), fatalCleanup)
    }

    private func discardProposal(): Unit {
        if (let Some((connection, _)) <- offered) { abort(connection: connection) }
    }

    func discardAfterFailure(): Unit {
        try { discardProposal() } catch (_: Exception) { () } catch (_: Error) { () }
    }

    private func abort(connection!: TcpConnection): Unit {
        let stream = connection.views.direct
        try { stream.abort() } finally {
            if (!stream.endpointRetirementConfirmed()) {
                if (let Some(witness) <- retirement) { witness.recordUnconfirmed() }
                synchronized(gate) { unconfirmedDisposal = true }
            }
        }
    }
}
