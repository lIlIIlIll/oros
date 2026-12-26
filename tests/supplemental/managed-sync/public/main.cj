package oros_sync_example

import oros.io.*

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}
func requireBytes(actual: Array<Byte>, expected: Array<Byte>, message: String): Unit {
    require(actual.size == expected.size, message)
    for (i in 0..actual.size) { require(actual[i] == expected[i], message) }
}
func expectIO(kind: IOErrorKind, count: Int64, body: () -> Unit): Unit {
    try { body() } catch (e: IOException) {
        require(e.kind == kind && e.transferred == count, "incorrect error kind/progress")
        return
    }
    throw IllegalStateException("missing I/O failure")
}

main(args: Array<String>): Int64 {
    if (args.size != 1) { return 2 }
    match (args[0]) {
        case "sync-contracts" => syncContracts()
        case "byte-allocation" => byteAllocationWitness()
        case "read-byte-heap" => byteReadHeapWitness()
        case _ => return 2
    }
    0
}
