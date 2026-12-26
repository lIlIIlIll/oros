package collection_surface_negative

import oros.collection.LinkedHashMap
import std.collection.Map

func asStdMap(map: LinkedHashMap<String, Int64>): Map<String, Int64> {
    map
}

func compareMaps(left: LinkedHashMap<String, Int64>, right: LinkedHashMap<String, Int64>): Bool {
    left == right && left != right
}

func hashMapContainer(map: LinkedHashMap<String, Int64>): Int64 {
    map.hashCode()
}

func testInternals(map: LinkedHashMap<String, Int64>): Int64 {
    let _ = map.accessStateForTest
    let _ = map.stepIterator(0)
    map.orderCapacityForTest
}
