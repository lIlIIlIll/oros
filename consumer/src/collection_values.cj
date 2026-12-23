package oros_consumer

import oros.collection.LinkedHashMap
import std.collection.ConcurrentModificationException

func collectionValues(): Unit {
    let map = LinkedHashMap<String, Option<Int64>>(2)
    require(map.put("b", Some(1)).isNone(), "collection initial insert")
    require(map.put("a", None).isNone(), "collection none insert")
    require(map.contains("a") && map.get("a") == Some(None<Int64>), "collection stored None vs missing")
    require(map.get("missing").isNone(), "collection absent key")
    require(map.put("b", Some(3)) == Some(Some(1)), "collection full overwrite")
    require(map.keyAt(0) == "b" && map.valueAt(0) == Some(3), "collection overwrite position")

    let stale = map.iterator()
    require(stale.next().getOrThrow()[0] == "b", "collection iterator step")
    require(map.remove("b") == Some(Some(3)), "collection remove")
    try {
        let _ = stale.next()
        throw IllegalStateException("collection stale iterator continued")
    } catch (_: ConcurrentModificationException) {}

    require(map.put("b", Some(4)).isNone(), "collection reinsert at tail")
    let pairs = map.toArray()
    require(pairs.size == 2 && pairs[0][0] == "a" && pairs[0][1].isNone() &&
        pairs[1][0] == "b" && pairs[1][1] == Some(4), "collection tail reinsert order")
    map.clear()
    require(map.isEmpty && map.size == 0, "collection clear")
}
