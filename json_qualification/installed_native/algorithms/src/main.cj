package oros_installed_algorithms

import oros.json.JsonNode
import oros_json_algorithms.JsonPatch

main(): Unit {
    let patch = JsonPatch.parse("[{\"op\":\"test\",\"path\":\"/n\",\"value\":90071992547409930e-1}]")
    let value = patch.apply(JsonNode.parse("{\"n\":9007199254740993.00}"))
    if (value["n"].asNumberText() != "9007199254740993.00") { throw Exception("Patch changed a number") }
    println("PASS json-standalone-algorithms")
}
