package probe_ext

import oros.collection.MultiMap
import std.ref.{WeakRef, CleanupPolicy}
import std.runtime.{gc, getGCCount, blackBox}

class Child {
    let cid: Int64
    init(c: Int64) { cid = c }
}

class Parent {
    let pid: Int64
    let child: Child
    init(p: Int64, c: Child) { pid = p; child = c }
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

func makeShrinkCase(initial: Int64, drop: Int64): (Array<Parent>, WeakRef<Parent>, WeakRef<Child>) {
    let map = MultiMap<String, Parent>(128)
    let c = Child(42)
    let p = Parent(42, c)
    let wp = WeakRef(p, CleanupPolicy.EAGER)
    let wc = WeakRef(c, CleanupPolicy.EAGER)
    for (_ in 0..initial) { map.add("k", p) }
    for (_ in 0..drop) { let _ = map.removeFirst("k") }
    let removed = map.removeAll("k")
    map.add("k", Parent(999, Child(999)))
    for (i in 0..removed.size) { removed[i] = Parent(i, Child(i)) }
    if (map.get("k")[0].pid != 999) { throw IllegalStateException("re-add alias") }
    (removed, wp, wc)
}

func makeDistinctNested(initial: Int64, drop: Int64): (Array<Parent>, Array<WeakRef<Parent>>, Array<WeakRef<Child>>) {
    let map = MultiMap<String, Parent>(128)
    let wps = Array<WeakRef<Parent>>(initial, { _ => WeakRef(Parent(-1, Child(-1)), CleanupPolicy.EAGER) })
    let wcs = Array<WeakRef<Child>>(initial, { _ => WeakRef(Child(-1), CleanupPolicy.EAGER) })
    for (i in 0..initial) {
        let c = Child(i)
        let p = Parent(i, c)
        wps[i] = WeakRef(p, CleanupPolicy.EAGER)
        wcs[i] = WeakRef(c, CleanupPolicy.EAGER)
        map.add("k", p)
    }
    for (_ in 0..drop) { let _ = map.removeFirst("k") }
    let removed = map.removeAll("k")
    if (removed.size != initial - drop) { throw IllegalStateException("bad size") }
    for (i in 0..removed.size) {
        if (removed[i].pid != drop + i || removed[i].child.cid != drop + i) {
            throw IllegalStateException("bad visible element")
        }
        removed[i] = Parent(1000 + i, Child(2000 + i))
    }
    (removed, wps, wcs)
}

func countLive<T>(refs: Array<WeakRef<T>>): Int64 where T <: Object {
    var live: Int64 = 0
    for (r in refs) {
        if (r.value.isSome()) { live++ }
    }
    live
}

main() {
    for ((initial, drop) in [(1,0),(7,0),(8,0),(9,0),(16,0),(9,1),(17,1),(17,9),(33,25)]) {
        let (arr, wp, wc) = spawn { makeShrinkCase(initial, drop) }.get()
        pressure()
        let n = initial - drop
        if (arr.size != n || arr[n - 1].pid != n - 1) { throw IllegalStateException("bad shrink prefix") }
        println("shrink initial=${initial} drop=${drop} parent_live=${wp.value.isSome()} child_live=${wc.value.isSome()}")
        let _ = blackBox(arr)
    }
    for ((initial, drop) in [(1,0),(7,0),(8,0),(9,0),(16,0),(17,9)]) {
        let (arr, wps, wcs) = spawn { makeDistinctNested(initial, drop) }.get()
        pressure()
        let n = initial - drop
        if (arr.size != n || arr[n - 1].pid != 1000 + n - 1) { throw IllegalStateException("bad distinct prefix") }
        println("distinct_nested initial=${initial} drop=${drop} parents_live=${countLive(wps)}/${initial} children_live=${countLive(wcs)}/${initial}")
        let _ = blackBox(arr)
    }
}
