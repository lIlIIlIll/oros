package oros.io

import oros.time.Clock
import std.collection.ArrayList
import std.sync.Monitor

private enum CompositeOutcome {
    | Success
    | Failed(Exception)
    | Raised(Error)

    func get(): Unit {
        match (this) {
            case Success => ()
            case Failed(error) => throw error
            case Raised(error) => throw error
        }
    }

    func publish(op: Operation<Unit>): Unit {
        match (this) {
            case Success => op.finishValue(())
            case Failed(error) => op.finishFailure(error)
            case Raised(error) => op.finishError(error)
        }
    }
}

private class CompositeTerminal {
    let call: CompositeCall
    let initialAbort: Bool
    private let gate = Monitor()
    private var finishing = false
    private var results: Option<(CompositeOutcome, CompositeOutcome)> = None
    private var closeOp: Option<Operation<Unit>> = None
    private var abortOp: Option<Operation<Unit>> = None
    private var parents: Option<ArrayList<(StopContext, RegistrationToken)>> = None

    init(call: CompositeCall, aborting: Bool) {
        this.call = call
        initialAbort = aborting
    }

    private func choose(pair: (CompositeOutcome, CompositeOutcome), aborting: Bool): CompositeOutcome {
        if (aborting || initialAbort) { pair[1] } else { pair[0] }
    }

    /* Only an owning layer can carry this internal link. A public
     * joiner's token and deadline never replace the first close's options. */
    func joinParent(options: IOOptions): Unit {
        if (let Some(parent) <- options.inheritedStop()) {
            let token = parent.register({ => call.inherit(parent) })
            var accepted = false
            try {
                synchronized(gate) {
                    if (!finishing && results.isNone()) {
                        if (parents.isNone()) { parents = Some(ArrayList<(StopContext, RegistrationToken)>()) }
                        parents.getOrThrow().add((parent, token))
                        call.retainJoiningParent(parent)
                        accepted = true
                    }
                }
            } finally {
                if (!accepted) { parent.unregister(token) }
            }
        }
    }

    func operation(aborting: Bool): Operation<Unit> {
        synchronized(gate) {
            let abortView = aborting || initialAbort
            let existing = if (abortView) { abortOp } else { closeOp }
            if (let Some(op) <- existing) { return op }
            let cancel: Option<(Int32) -> Unit> = if (abortView) { None } else { Some({ kind => call.stop(kind) }) }
            let op = Operation<Unit>.reserveCarried(cancel, None, None, None)
            if (let Some(pair) <- results) { choose(pair, aborting).publish(op) }
            if (abortView) { abortOp = Some(op) } else { closeOp = Some(op) }
            op
        }
    }

    func await(aborting: Bool): Unit {
        let pair = synchronized(gate) {
            while (results.isNone()) { gate.wait() }
            results.getOrThrow()
        }
        choose(pair, aborting).get()
    }

    func finish(close: CompositeOutcome, abort: CompositeOutcome): Unit {
        let links = synchronized(gate) {
            finishing = true
            let saved = parents
            parents = None
            saved
        }
        if (let Some(registrations) <- links) {
            for ((context, token) in registrations) { context.unregister(token) }
        }
        synchronized(gate) {
            results = Some((close, abort))
            if (let Some(op) <- closeOp) { close.publish(op) }
            if (let Some(op) <- abortOp) { abort.publish(op) }
            gate.notifyAll()
        }
    }
}

/* Independent of the buffer or text algorithms. No operation queue exists. */
class CompositeResource {
    private let gate = Monitor()
    private let clock: Clock
    private var active: Option<CompositeCall> = None
    private var terminal: Option<CompositeTerminal> = None
    private var closed = false

    init(clock: Clock) { this.clock = clock }

    func isClosed(): Bool { synchronized(gate) { closed } }

    private func ensureOpen(): Unit {
        if (closed || terminal.isSome()) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func acquire(options: IOOptions, admit: () -> Unit): CompositeCall {
        admit()
        if (active.isSome()) { throw IOException(IOErrorKind.Busy, 0) }
        let call = CompositeCall(clock, options)
        active = Some(call)
        call
    }

    private func retireSlot(): Unit {
        synchronized(gate) { active = None; gate.notifyAll() }
    }

    func immediate<T>(empty: Option<T>, body: () -> T): T {
        synchronized(gate) {
            ensureOpen()
            if (let Some(value) <- empty) { return value }
            if (active.isSome()) { throw IOException(IOErrorKind.Busy, 0) }
            body()
        }
    }

    func start<T>(options: IOOptions, empty: Option<T>, body: (CompositeCall) -> T,
        admit!: () -> Unit = { => () }): Operation<T> {
        options.checkClock(clock)
        let scope = requireIOScope()
        let call = try {
            synchronized(gate) {
                ensureOpen()
                if (let Some(value) <- empty) { admit(); return Operation<T>.completed(value) }
                acquire(options, admit)
            }
        } catch (error: Exception) {
            let refused = Operation<T>.reserveCarried(None, None, None, None)
            refused.finishFailure(error)
            return refused
        }
        try {
            call.attach(scope)
            dispatchComposite(scope, call, body, { => retireSlot() })
        } catch (error: Exception) {
            call.detachSignals(); retireSlot(); call.retire()
            throw error
        } catch (error: Error) {
            call.detachSignals(); retireSlot(); call.retire()
            throw error
        }
    }

    func run<T>(options: IOOptions, empty: Option<T>, body: (CompositeCall) -> T,
        admit!: () -> Unit = { => () }): T {
        options.checkClock(clock)
        let scope = requireIOScope()
        let call = synchronized(gate) {
            ensureOpen()
            if (let Some(value) <- empty) { admit(); return value }
            acquire(options, admit)
        }
        try {
            call.attach(scope)
            runComposite(call, body)
        } finally { call.detachSignals(); retireSlot(); call.retire() }
    }

    func closeAsync(options: IOOptions, drain: (CompositeCall) -> Unit,
        release: (CompositeCall, Bool) -> Unit): Operation<Unit> {
        asyncTerminal(options, false, drain, release)
    }

    func abortAsync(release: (CompositeCall, Bool) -> Unit): Operation<Unit> {
        asyncTerminal(IOOptions(), true, { _ => () }, release)
    }

    func closeDirect(options: IOOptions, drain: (CompositeCall) -> Unit,
        release: (CompositeCall, Bool) -> Unit): Unit {
        directTerminal(options, false, drain, release)
    }

    func abortDirect(release: (CompositeCall, Bool) -> Unit): Unit {
        directTerminal(IOOptions(), true, { _ => () }, release)
    }

    private func beginTerminal(options: IOOptions, aborting: Bool): (Option<CompositeTerminal>, Bool) {
        synchronized(gate) {
            if (closed) { return (None, false) }
            if (let Some(existing) <- terminal) { return (Some(existing), false) }
            let initialAbort = aborting || options.inheritedAbort()
            let next = CompositeTerminal(CompositeCall(clock, options, closing: true, aborting: initialAbort), initialAbort)
            terminal = Some(next)
            (Some(next), true)
        }
    }

    private func asyncTerminal(options: IOOptions, aborting: Bool, drain: (CompositeCall) -> Unit,
        release: (CompositeCall, Bool) -> Unit): Operation<Unit> {
        options.checkClock(clock)
        let scope = requireIOScope()
        let (current, first) = beginTerminal(options, aborting)
        if (let Some(term) <- current) {
            if (first) {
                /* The async result is reserved before dispatch. If registration or
                 * dispatch fails, finish necessary cleanup in the caller. */
                var reserved: Option<Operation<Unit>> = None
                try {
                    stopActive()
                    let op = term.operation(aborting)
                    reserved = Some(op)
                    term.call.attach(scope, unstoppable: term.initialAbort)
                    scope.continueIO({ => finishTerminal(term, drain, release, CompositeOutcome.Success) })
                    return op
                } catch (error: Exception) {
                    finishTerminal(term, drain, release, CompositeOutcome.Failed(error))
                } catch (error: Error) {
                    finishTerminal(term, drain, release, CompositeOutcome.Raised(error))
                }
                if (let Some(op) <- reserved) { return op }
                term.await(aborting)
            } else {
                return term.operation(joinTerminal(term, options, aborting))
            }
            return term.operation(aborting)
        }
        Operation<Unit>.completed(())
    }

    private func directTerminal(options: IOOptions, aborting: Bool, drain: (CompositeCall) -> Unit,
        release: (CompositeCall, Bool) -> Unit): Unit {
        options.checkClock(clock)
        let scope = requireIOScope()
        let (current, first) = beginTerminal(options, aborting)
        if (let Some(term) <- current) {
            if (first) {
                let entry = try {
                    stopActive()
                    term.call.attach(scope, unstoppable: term.initialAbort)
                    CompositeOutcome.Success
                } catch (error: Exception) { CompositeOutcome.Failed(error) }
                  catch (error: Error) { CompositeOutcome.Raised(error) }
                finishTerminal(term, drain, release, entry)
            } else {
                term.await(joinTerminal(term, options, aborting))
                return
            }
            term.await(aborting)
        }
    }

    private func joinTerminal(term: CompositeTerminal, options: IOOptions, aborting: Bool): Bool {
        if (aborting || options.inheritedAbort()) {
            if (!aborting) { term.joinParent(options) }
            if (!term.initialAbort) { term.call.escalate() }
            return true
        }
        if (term.initialAbort || term.call.isAborting()) { return true }
        term.joinParent(options)
        false
    }

    private func stopActive(): Unit {
        let prior = synchronized(gate) { active }
        if (let Some(call) <- prior) { call.stop(IOErrorKind.Closed) }
    }

    private func finishTerminal(term: CompositeTerminal, drain: (CompositeCall) -> Unit,
        release: (CompositeCall, Bool) -> Unit, entry: CompositeOutcome): Unit {
        synchronized(gate) { while (active.isSome()) { gate.wait() } }
        let call = term.call
        let drained = try {
            entry.get()
            if (!term.initialAbort && call.stopKind() == 0 && call.canDrain()) { drain(call) }
            CompositeOutcome.Success
        } catch (error: IOException) { call.failedDrain(); CompositeOutcome.Failed(error) }
          catch (error: Exception) { call.forbidDrain(); CompositeOutcome.Failed(error) }
          catch (error: Error) { call.forbidDrain(); CompositeOutcome.Raised(error) }
        let released = try {
            release(call, term.initialAbort || call.isAborting())
            CompositeOutcome.Success
        } catch (error: IOException) { call.failedDrain(); CompositeOutcome.Failed(error) }
          catch (error: Exception) { CompositeOutcome.Failed(error) }
          catch (error: Error) { CompositeOutcome.Raised(error) }
        let stop = call.closeStop()
        let abortRelease = try {
            call.abortResult({ => released.get() })
            CompositeOutcome.Success
        } catch (error: Exception) { CompositeOutcome.Failed(error) }
          catch (error: Error) { CompositeOutcome.Raised(error) }
        try {
            call.detachSignals()
            let abort = checkedCloseOutcome(0,
                if (term.initialAbort) { drained } else { CompositeOutcome.Success }, abortRelease)
            let close = if (term.initialAbort) {
                abort
            } else {
                let extra = if (call.upgradedOwnedChild()) { abortRelease } else { CompositeOutcome.Success }
                let ordered = if (call.abortFailureWasFirst()) { (extra, released) } else { (released, extra) }
                checkedCloseOutcome(stop, drained, ordered[0], later: ordered[1])
            }
            synchronized(gate) { closed = true; terminal = None }
            term.finish(close, abort)
        } finally { call.retire() }
    }
}

/* Cleanup already ran. Even allocation failure must publish and retire. */
private func checkedCloseOutcome(stop: Int32, drain: CompositeOutcome, release: CompositeOutcome,
    later!: CompositeOutcome = CompositeOutcome.Success): CompositeOutcome {
    try { compositeCloseOutcome(stop, drain, release, later: later) }
    catch (failure: Exception) { CompositeOutcome.Failed(failure) }
    catch (failure: Error) { CompositeOutcome.Raised(failure) }
}

private func compositeCloseOutcome(stop: Int32, drain: CompositeOutcome, release: CompositeOutcome,
    later!: CompositeOutcome = CompositeOutcome.Success): CompositeOutcome {
    if (let CompositeOutcome.Raised(_) <- drain) { return drain }
    if (let CompositeOutcome.Failed(error) <- drain) {
        if (!(error is IOException)) { return drain }
    }
    if (let CompositeOutcome.Raised(_) <- release) { return release }
    if (let CompositeOutcome.Failed(error) <- release) {
        if (!(error is IOException)) { return release }
    }
    if (let CompositeOutcome.Raised(_) <- later) { return later }
    if (let CompositeOutcome.Failed(error) <- later) {
        if (!(error is IOException)) { return later }
    }
    if (stop == 0) {
        if (let CompositeOutcome.Success <- drain) {
            if (let CompositeOutcome.Success <- release) {
                if (let CompositeOutcome.Success <- later) { return CompositeOutcome.Success }
            }
        }
    }
    let causes = ArrayList<Exception>()
    if (stop != 0) { causes.add(IOException(stop, 0)) }
    if (let CompositeOutcome.Failed(error) <- drain) { causes.add(error) }
    if (let CompositeOutcome.Failed(error) <- release) { causes.add(error) }
    if (let CompositeOutcome.Failed(error) <- later) {
        let duplicate = if (let CompositeOutcome.Failed(previous) <- release) { refEq(previous, error) } else { false }
        if (!duplicate) { causes.add(error) }
    }
    let first = (causes[0] as IOException).getOrThrow()
    CompositeOutcome.Failed(IOException(first.kind, 0, nativeStatus: first.nativeStatus, causes: causes.toArray()))
}
