// Same loopback request shape as http1_keep_alive.cj. This is the installed
// SDK's stdx, not Wirestack's historical STS comparator.
import std.sync.{AtomicInt64, SyncCounter}
import std.time.MonoTime
import stdx.net.http.{ClientBuilder, ServerBuilder}

main() {
    let ready = SyncCounter(1)
    let served = AtomicInt64(0)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.distributor.register("/small", { ctx =>
        served.fetchAdd(1)
        ctx.responseBuilder.status(200).header("content-length", "0")
    })
    server.afterBind({ => ready.dec() })
    let task = spawn { server.serve() }
    try {
        ready.waitUntilZero()
        let client = ClientBuilder().noProxy().poolSize(1).build()
        try {
            let url = "http://127.0.0.1:${server.port}/small"
            for (_ in 0..200) { client.get(url).close() }
            var sum = 0i64
            let start = MonoTime.now()
            for (_ in 0..2000) {
                let response = client.get(url)
                sum += Int64(response.status)
                response.close()
            }
            let elapsed = (MonoTime.now() - start).toNanoseconds()
            if (sum != 400000 || served.load() != 2200) { throw IllegalStateException("Wrong HTTP totals") }
            println("h1-keep-alive\t2000\t${elapsed}\t${sum}")
        } finally { client.close() }
    } finally {
        try { server.close() } finally { task.get(3 * Duration.second) }
    }
}
