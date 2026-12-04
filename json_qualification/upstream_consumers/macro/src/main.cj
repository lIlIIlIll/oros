// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package oros_release_macro
import oros.bytes.ByteView
import oros.io.{BytesReader, MemoryStream}
import std.collection.*
import oros.json.*
import oros_json_macros.*
@JsonCodec
class Person {
    public let id: Int64
    public let name: String
    public init(id: Int64, name: String) { this.id = id; this.name = name }
}
main(): Unit {
    let arrays = HashMap<String, Array<Int64>>()
    arrays.add("team", [1, 2])
    let arraysText = YJson.toJson(arrays)
    if (arraysText != "{\"team\":[1,2]}") { throw Exception("macro nested compact") }
    let arraysRoundTrip = YJson.fromJson<HashMap<String, Array<Int64>>>(arraysText)
    if (arraysRoundTrip["team"][1] != 2) { throw Exception("macro nested roundtrip") }
    let text = YJson.toJson(Person(7, "Alice"))
    let value = YJson.fromJson<Person>(text)
    if (value.id != 7 || value.name != "Alice") { throw Exception("macro") }
    let output = MemoryStream()
    YJson.writeJson(Person(9, "Stream"), output)
    let streamed = YJson.fromJson<Person>(BytesReader(ByteView(output.takeBytes())))
    if (streamed.id != 9 || streamed.name != "Stream") { throw Exception("macro stream") }
    println("macro consumer passed")
}
