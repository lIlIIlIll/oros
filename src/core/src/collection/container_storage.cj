package oros.collection

// Select by invariant type arguments, never by a particular key or value. Only one backing
// store is constructed. An explicit priority comparator always uses the general branch.
internal enum ContainerStorage<I, G> {
    | Packed(I)
    | General(G)

    @Frozen
    prop integers: I {
        get() {
            match (this) {
                case Packed(store) => store
                case General(_) => throw IllegalStateException("Expected integer storage")
            }
        }
    }

    @Frozen
    prop general: G {
        get() {
            match (this) {
                case General(store) => store
                case Packed(_) => throw IllegalStateException("Expected generic storage")
            }
        }
    }
}

// The receiver fixes both types. On cjc 1.3.0-alpha.15 a direct `case result: U` can
// return zero for T -> Int64 from an optimized library consumed without optimization.
@Frozen
internal func storageValue<T, U>(value: T): U {
    match (value as U) {
        case Some(result) => result
        case None => throw IllegalStateException("Inconsistent container specialization")
    }
}

// Only iterators strongly retain this token. Keep the public generic owner alive alongside
// its integer store until exhaustion (last iterator drops the token) or mutation.
internal class PackedIteratorToken<C> where C <: Object {
    var owner: ?C
    private var container: ?Object

    init(owner: C, container: ?Object) {
        this.owner = Some(owner)
        this.container = container
    }

    func invalidate(): Unit {
        owner = None
        container = None
    }
}
