// Adapted from yjson_macros 78c7e32bc70fcf5975e7b8f704c669e655bb2e4b (Apache-2.0).
package oros_json_macro_docs

import oros.io.{BytesReader, MemoryStream}
import oros.bytes.ByteView
import oros.json.*
import oros_json_macros.*
import oros_json_macros.Json as JsonLiteral

@JsonCodec
class DocRecord {
    public let id: Int64
    public let name: String
    public init(id: Int64, name: String) { this.id = id; this.name = name }
}

@JsonCodec
class DocCustomCodec {
    @JsonUsing[JsonCodecs.array(JsonCodecs.int64)]
    public let values: Array<Int64>
    public init(values: Array<Int64>) { this.values = values }
}

@JsonCodec
@JsonSubtype["dog", DocDog]
@JsonPolymorphic[discriminator: "kind"]
open class DocAnimal {
    public let id: Int64
    public init(id: Int64) { this.id = id }
}

@JsonCodec
class DocDog <: DocAnimal {
    public let bark: String
    public init(id: Int64, bark: String) { super(id); this.bark = bark }
}
