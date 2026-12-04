// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package macro_compile_fail

import oros.json.*
import oros_json_macros.*

// expect-diagnostic: duplicate polymorphic discriminator "kind"

@JsonCodec
@JsonPolymorphic[discriminator: "kind"]
@JsonSubtype["kind", FirstSubtype]
@JsonSubtype["kind", SecondSubtype]
open class DuplicateDiscriminator {
    public let id: Int64
    public init(id: Int64) { this.id = id }
}

@JsonCodec
class FirstSubtype <: DuplicateDiscriminator {
    public var extra: Int64 = 0
    public init(id: Int64) { super(id) }
}

@JsonCodec
class SecondSubtype <: DuplicateDiscriminator {
    public var extra: String = ""
    public init(id: Int64) { super(id) }
}
