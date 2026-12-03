package oros_testing_example

import oros.concurrent.CancellationSource

/* Each callback has an independent delivery witness. All callbacks, the
 * recovery callback and the spare heap are prepared before filling the token;
 * the catch covers only the public subscribe call, never fixture allocation. */
func subscriptionPressure(capped: Bool): Unit {
    let count: Int64 = 65536
    let hits = Array<Int64>(count, repeat: 0)
    let callbacks = Array<() -> Unit>(count, { i => { => hits[i]++ } })
    let recovered = Array<Int64>(1, repeat: 0)
    let after = { => recovered[0]++ }
    let source = CancellationSource()
    let token = source.token
    var reserve = Array<Byte>(2 * 1024 * 1024, repeat: 0x37)
    let empty = Array<Byte>(0, repeat: 0)
    var accepted: Int64 = 0
    var refused = false
    while (accepted < count) {
        let callback = callbacks[accepted]
        try { token.subscribe(callback) } catch (_: OutOfMemoryError) { refused = true; break }
        accepted++
    }
    require(reserve[reserve.size - 1] == 0x37, "recovery reserve unavailable")
    reserve = empty
    require(accepted > 0 && refused == capped && !token.isCancellationRequested,
        "unexpected subscription allocation outcome")
    let next = token.subscribe(after)
    source.cancel()
    source.cancel()
    next.unsubscribe()
    for (i in 0..count) {
        require(hits[i] == (if (i < accepted) { 1 } else { 0 }), "delivery crossed the successful subscription boundary")
    }
    require(recovered[0] == 1, "fresh subscription on original token was not delivered exactly once")
    if (refused) {
        println("[subscribe] refusal=OutOfMemoryError accepted=${accepted} refused-calls=${hits[accepted]} recovery-calls=${recovered[0]}")
    } else {
        println("[subscribe] control=all-accepted accepted=${accepted} recovery-calls=${recovered[0]}")
    }
}
