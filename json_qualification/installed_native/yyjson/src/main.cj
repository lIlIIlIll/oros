package oros_installed_yyjson

import oros_json_yyjson.YyjsonBackends

main(): Unit {
    let token = "18446744073709551616.00e1000000000"
    let doc = YyjsonBackends.yyjson.parseDocument(token)
    try {
        if (!doc.metadata().native || doc.metadata().name != "yyjson" || doc.root().asNumberText() != token) {
            throw Exception("standalone yyjson did not preserve the exact number")
        }
    } finally { doc.close() }
    println("PASS json-standalone-yyjson")
}
