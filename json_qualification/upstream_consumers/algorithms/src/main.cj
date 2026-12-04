// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package oros_release_algorithms
import oros.json.*
import oros_json_algorithms.*
main(): Unit {
    let root = JsonNode.parse("{\"users\":[{\"id\":7}]}")
    let matches = JsonPath.parse("$.users[*].id").collectValues(root)
    if (matches.size != 1 || matches[0].asInt64() != 7) { throw Exception("json path") }
    let patch = JsonPatch.parse("[{\"op\":\"replace\",\"path\":\"/users/0/id\",\"value\":9}]")
    if (patch.apply(root)["users"][0]["id"].asInt64() != 9) { throw Exception("json patch") }
    let schema = JsonSchema.parse("{\"type\":\"object\",\"required\":[\"users\"]}")
    if (!schema.validate(root).isEmpty()) { throw Exception("json schema") }
    println("algorithms consumer passed")
}
