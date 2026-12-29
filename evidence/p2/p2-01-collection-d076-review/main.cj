package probe

import oros.collection.MultiMap
import std.ref.{WeakRef, CleanupPolicy}
import std.runtime.{gc, getGCCount, blackBox}

class Item {
    let value: Int64
    init(i: Int64) { value = i }
}

func sample(n: Int64, detach: Bool): (Array<Item>, WeakRef<Item>) {
    let map = MultiMap<String, Item>(64)
    let item = Item(42)
    let ref = WeakRef(item, CleanupPolicy.EAGER)
    for (_ in 0..n) { map.add("k", item) }
    let a = if (detach) { map.removeAll("k") } else { map.get("k") }
    map.clear()
    for (i in 0..n) { a[i] = Item(i) }
    (a, ref)
}

func pressure(): Unit {
    let start = getGCCount()
    for (_ in 0..2048) {
        gc(heavy: true)
        for (i in 0..64) { let _ = blackBox(Array<Byte>(4096, repeat: UInt8(i))) }
        if (getGCCount() - start >= 5) { return }
    }
    throw IllegalStateException("GC control failed")
}

main() {
    for (n in [1, 7, 8, 9, 16]) {
        let ((a, wr), (b, control)) = spawn { (sample(n, true), sample(n, false)) }.get()
        pressure()
        println("n=${n} removeAll_live=${wr.value.isSome()} get_live=${control.value.isSome()}")
        if (a.size != n || b.size != n || a[n-1].value != n-1 || b[n-1].value != n-1) {
            throw IllegalStateException("wrong visible prefix")
        }
        let _ = blackBox((a, b))
    }
}
