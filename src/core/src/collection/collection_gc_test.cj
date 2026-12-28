package oros.collection

import std.ref.WeakRef
import std.runtime.{blackBox, gc, getGCCount}

// A GC request can return before collection. Observe cycles, then check the weak
// references in the caller; keep only the intended strong roots across pressure.
func forceCollectionGc<T>(root: T): Unit {
    let before = getGCCount()
    for (_ in 0..2048) {
        gc(heavy: true)
        for (i in 0..64) {
            let _ = blackBox(Array<Byte>(4096, repeat: UInt8(i & 0x7f)))
        }
        if (getGCCount() - before >= 5) {
            let _ = blackBox(root)
            return
        }
    }
    throw IllegalStateException("Insufficient GC cycles for weak-reference checks")
}

// A cycle need not collect the allocation region containing a new owner. Compare
// two peers from the same task, retaining only the first iterator. Never retry
// a retained owner once its unreachable control has been collected.
func observeIteratorOwner<T, O>(make: () -> (Iterator<T>, WeakRef<O>),
    check: (Iterator<T>) -> Unit): Bool where O <: Object {
    for (_ in 0..16) {
        let (it, owner, control) = spawn {
            let (tracked, reference) = make()
            (tracked, reference, make()[1])
        }.get()
        forceCollectionGc(it)
        let released = owner.value.isNone()
        check(it)
        if (control.value.isNone()) { return released }
    }
    throw IllegalStateException("Unreachable iterator owner control was not collected")
}
