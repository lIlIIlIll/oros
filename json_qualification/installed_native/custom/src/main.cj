package oros_installed_custom

import oros.json.JsonException
import oros.json.JsonValueView
import oros_json_native.NativeBackends

private func expectClosed(read: () -> Unit): Unit {
    try { read() } catch (error: JsonException) {
        if (error.code == "resource_closed") { return }
        throw error
    }
    throw Exception("a negative index masked the closed Custom Native document")
}

main(): Unit {
    let text = "[-0.00,18446744073709551616]"
    let doc = NativeBackends.customNative.parseDocument(text)
    try {
        if (!doc.metadata().native || doc.metadata().name != "custom-native" ||
            doc.root().element(0).getOrThrow().asNumberText() != "-0.00" ||
            doc.root().element(1).getOrThrow().asNumberText() != "18446744073709551616" ||
            doc.materialize().toJson() != text) {
            throw Exception("standalone Custom Native changed the value")
        }
    } finally { doc.close() }
    let indexed = NativeBackends.customNative.parseDocument("[{\"value\":7}]")
    let array = indexed.root()
    let object: JsonValueView = array.element(0).getOrThrow()
    if (array.element(-1).isSome()) { throw Exception("negative array index found a value") }
    indexed.close()
    expectClosed({ => let _ = array.element(-1) })
    expectClosed({ => let _ = object.memberName(-1) })
    expectClosed({ => let _ = object.memberValue(-1) })
    println("PASS json-standalone-custom")
}
