// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package macro_compile_fail

import oros.json.*
import oros_json_macros.*

// expect-diagnostic: @JsonPolymorphic requires at least one @JsonSubtype[wireName, ConcreteType]

@JsonCodec
@JsonPolymorphic[discriminator: "kind"]
open class EmptyPolymorphic {
    public let id: Int64
    public init(id: Int64) { this.id = id }
}
