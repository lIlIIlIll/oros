package oros_installed_custom

import oros_json_native.NativeBackends

main(): Unit {
    let doc = NativeBackends.customNative.parseDocument("[-0.00,18446744073709551616]")
    try {
        if (!doc.metadata().native || doc.metadata().name != "custom-native" ||
            doc.root().element(0).getOrThrow().asNumberText() != "-0.00" ||
            doc.root().element(1).getOrThrow().asNumberText() != "18446744073709551616") {
            throw Exception("standalone Custom Native changed the value")
        }
    } finally { doc.close() }
    println("PASS json-standalone-custom")
}
