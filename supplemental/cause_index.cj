package causeindex

import oros.io.Completion

func check(ok: Bool): Unit { if (!ok) { throw IllegalStateException("unexpected recorded cause") } }

main(): Int64 {
    let a = (-1i32, 71i32, 1i64)
    let b = (-2i32, 72i32, 2i64)
    let c = (-3i32, 73i32, 3i64)
    let causes = [a,b,c]
    let records = [Completion.forIOFailure(-8,3), Completion.forIOFailure(-8,3,later1: Some(a)),
        Completion.forIOFailure(-8,3,later1: Some(a),later2: Some(b)),
        Completion.forIOFailure(-8,3,later1: Some(a),later2: Some(b),later3: Some(c))]
    for (n in 0..records.size) {
        let r = records[n]
        check(r.laterCauseCount == n)
        for (i in 0..n) {
            let (status,native,bytes) = r.laterCause(i)
            let (wanted,errno,count) = causes[i]
            check(status == wanted && native == errno && bytes == count)
        }
        for (i in [Int64.Min,-1i64,n,n+1,Int64.Max]) {
            let rejected = try { r.laterCause(i); false } catch (_: IndexOutOfBoundsException) { true }
            check(rejected)
        }
    }
    println("PASS public laterCause counts=0,1,2,3 exact-valid-tuples=6 out-of-range=20 class=IndexOutOfBoundsException")
    0
}
