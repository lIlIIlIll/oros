package oros_json_codec_consumer

import oros.json.*
import oros_json_macros.JsonCodec
import std.unittest.*
import std.unittest.testmacro.*

@JsonCodec
class NamedDefaultRecord {
    private static let seed: Int64 = 9
    public let first: Int64
    public let second: Int64
    public let label: Option<String>

    public init(first!: Int64 = seed, second!: Int64 = first + 1, label!: Option<String> = Some("default")) {
        this.first = first
        this.second = second
        this.label = label
    }
}

@Test
func namedConstructorDefaultsKeepTheDeclaringScope(): Unit {
    let missing = YJson.fromJson<NamedDefaultRecord>("{}")
    @Expect(missing.first, 9)
    @Expect(missing.second, 10)
    @Expect(missing.label.getOrThrow(), "default")
    let present = YJson.fromJson<NamedDefaultRecord>("{\"first\":20,\"label\":null}",
        options: JsonReadOptions(maxDepth: 32))
    @Expect(present.second, 21)
    @Expect(present.label.isNone())
    let supplied = YJson.fromJson<NamedDefaultRecord>("{\"first\":3,\"second\":5,\"label\":\"x\"}")
    @Expect(supplied.second, 5)
    @Expect(supplied.label.getOrThrow(), "x")
}
