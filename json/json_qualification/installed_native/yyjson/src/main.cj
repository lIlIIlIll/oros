package oros_installed_yyjson

import oros.json.JsonException
import oros.json.JsonValueView
import oros_json_yyjson.YyjsonBackends

private func expectClosed(read: () -> Unit): Unit {
    try { read() } catch (error: JsonException) {
        if (error.code == "resource_closed") { return }
        throw error
    }
    throw Exception("a negative index masked the closed yyjson document")
}

main(): Unit {
    let token = "18446744073709551616.00e1000000000"
    let doc = YyjsonBackends.yyjson.parseDocument(token)
    try {
        if (!doc.metadata().native || doc.metadata().name != "yyjson" ||
            doc.root().asNumberText() != token || doc.materialize().asNumberText() != token) {
            throw Exception("standalone yyjson did not preserve the exact number")
        }
    } finally { doc.close() }
    let indexed = YyjsonBackends.yyjson.parseDocument("[{\"value\":7}]")
    let array = indexed.root()
    let object: JsonValueView = array.element(0).getOrThrow()
    if (array.element(-1).isSome()) { throw Exception("negative array index found a value") }
    indexed.close()
    expectClosed({ => let _ = array.element(-1) })
    expectClosed({ => let _ = object.memberName(-1) })
    expectClosed({ => let _ = object.memberValue(-1) })
    println("PASS json-standalone-yyjson")
}
