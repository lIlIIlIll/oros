package oros_tools_example

import oros.config.{ConfigError, Source, resolve, source}
import oros.serialization.{Map, Value, arrayOf}

func configGraphs(): Unit {
    sharedConfigRecords()
    cyclicConfigRecords()
    deepConfigRecords()
}

private func sharedConfigRecords(): Unit {
    let child = Map()
    child.put("pool.name", Value.Integer(8))
    child.put("", Value.Text("empty leaf"))
    let root = Map()
    root.put("right", Value.Record(child))
    root.put("é", Value.Integer(2))
    root.put("left", Value.Record(child))
    root.put("a", Value.Integer(1))
    root.put("", Value.Text("root leaf"))
    let graph = Source("same name", Value.Record(root))
    let preferred = source("same name", [("left.pool.name", Value.Integer(3))])
    let resolved = resolve([preferred, graph])
    require(resolved.integer("left.pool.name") == Some(3) && resolved.integer("right.pool.name") == Some(8),
        "shared branches keep separate flattened keys and independent precedence")
    require(resolved.text("") == Some("root leaf") && resolved.text("left.") == Some("empty leaf") &&
        resolved.text("right.") == Some("empty leaf"), "empty segments are preserved in both shared paths")
    let origins = resolved.origins("left.pool.name")
    require(origins.size == 2 && origins[0].index == 0 && origins[1].index == 1,
        "equal source names do not make different source indexes ambiguous")
    let expected = ["", "a", "left.", "left.pool.name", "right.", "right.pool.name", "é"]
    let keys = resolved.keys()
    require(keys == expected, "resolved key snapshots are sorted lexically")
    keys[0] = "changed"
    require(resolved.keys() == expected, "a returned key array cannot mutate the resolved keys")

    root.put("left.pool.name", Value.Integer(9))
    var ambiguous = false
    try { resolve([preferred, graph]) } catch (error: ConfigError) { ambiguous = error.key == "left.pool.name" }
    require(ambiguous, "distinct paths colliding in a shadowed source are still ambiguous")
}

private func cyclicConfigRecords(): Unit {
    let root = Map()
    root.put("self", Value.Record(root))
    expectConfigCycle(root, "self")

    let shared = Map()
    let next = Map()
    let nested = Map()
    nested.put("", Value.Record(shared))
    shared.put("quoted.next", Value.Record(next))
    next.put("back", Value.Record(shared))
    expectConfigCycle(nested, ".quoted.next.back")

    let arrayParent = Map()
    arrayParent.put("array", arrayOf([Value.Record(arrayParent)]))
    let resolved = resolve([Source("array leaf", Value.Record(arrayParent))])
    let returned = resolved.require("array").asArray()
    require(returned.size == 1 && refEq(returned[0].asObject(), arrayParent) && resolved.keys() == ["array"],
        "arrays are leaves: record links within arrays are not traversed")
}

private func expectConfigCycle(root: Map, key: String): Unit {
    var rejected = false
    try { resolve([Source("cycle", Value.Record(root))]) }
    catch (error: ConfigError) { rejected = error.key == key }
    require(rejected, "cycle must report its dotted back-edge ${key}")
}

private func deepConfigRecords(): Unit {
    let depth: Int64 = 2049
    let root = Map()
    var current = root
    let key = StringBuilder()
    for (_ in 1..depth) {
        let child = Map()
        current.put("a", Value.Record(child))
        current = child
        key.append("a.")
    }
    current.put("value", Value.Integer(42))
    key.append("value")
    let name = key.toString()
    let resolved = resolve([Source("deep", Value.Record(root))])
    require(resolved.integer(name) == Some(42) && resolved.keys() == [name] &&
        resolved.origin(name).getOrThrow().name == "deep", "a 2,049-record path resolves exactly")
}
