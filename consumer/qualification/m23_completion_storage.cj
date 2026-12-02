package oros.io

import std.sync.Monitor

/* Linked only in the instrumented consumer; the shipping core has no FFI here. */
foreign {
    func ol_m23_reservations_blocked(): Int32
    func ol_qualification_log(data: CPointer<UInt8>, length: Int64): Unit
}

/*
 * Emits one whole line on stderr under the trace's own `flockfile` lock. The
 * managed `eprintln` locks only its individual short writes, so a native trace
 * line can land between a managed line's body and its newline; that split makes
 * the line unusable as an ordering event.
 */
public func qualificationLogLine(text: String): Unit {
    let bytes = text.toArray()
    unsafe {
        let raw = acquireArrayRawData(bytes)
        ol_qualification_log(CPointer<UInt8>(raw.pointer), bytes.size)
        releaseArrayRawData(raw)
    }
}

private let m23ReservationRefusal = IllegalStateException("M23 result reservation refused")

class OnDemandStorage <: CompletionStorage {
    public func prepare(): Unit {
        if (unsafe { ol_m23_reservations_blocked() } != 0) { throw m23ReservationRefusal }
    }
}

const ObserveQualificationLedger: Bool = true
private let qualificationGate = Monitor()
private var qualificationLedger: Option<() -> (Int64, Int64, Bool)> = None
private var qualificationAttaches: Int64 = 0
private var qualificationInvokes: Int64 = 0

func installQualificationLedger(snapshot: () -> (Int64, Int64, Bool)): Unit {
    synchronized(qualificationGate) { qualificationLedger = Some(snapshot) }
}

/* Only the validation consumer can call this; read the live host ledger. */
public func hostLedgerForQualification(): (Int64, Int64) {
    let (credits, bytes, _) = readQualificationLedger()
    (credits, bytes)
}

public func hostStoppedForQualification(): Bool {
    let (_, _, stopped) = readQualificationLedger()
    stopped
}

private func readQualificationLedger(): (Int64, Int64, Bool) {
    let snapshot = synchronized(qualificationGate) { qualificationLedger.getOrThrow() }
    snapshot()
}

func recordQualificationSlotRefusal(sequence: Int64, freeCredits: Int64, freeBytes: Int64): Unit {
    qualificationLogLine(
        "[qualification] host refusal=slot key=${sequence} free-credits=${freeCredits} free-bytes=${freeBytes}")
}

func recordQualificationBudgetRefusal(reason: String, freeCredits: Int64, freeBytes: Int64, needed: Int64): Unit {
    qualificationLogLine(
        "[qualification] host refusal=${reason} free-credits=${freeCredits} free-bytes=${freeBytes} needed=${needed}")
}

func recordQualificationAttach(): Unit { synchronized(qualificationGate) { qualificationAttaches++ } }
func recordQualificationInvoke(): Unit { synchronized(qualificationGate) { qualificationInvokes++ } }

public func hostCallsForQualification(): (Int64, Int64) {
    synchronized(qualificationGate) { (qualificationAttaches, qualificationInvokes) }
}
