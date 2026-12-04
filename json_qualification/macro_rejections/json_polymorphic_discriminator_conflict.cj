// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package macro_compile_fail

import oros.json.*
import oros_json_macros.*

// expect-diagnostic: polymorphic discriminator conflicts with JSON field "kind"

@JsonCodec
@JsonPolymorphic[discriminator: "kind"]
@JsonSubtype["dog", DogSubtype]
open class DiscriminatorConflict {
    @JsonName["kind"]
    public let kind: String

    public init(kind: String) {
        this.kind = kind
    }
}

@JsonCodec
class DogSubtype <: DiscriminatorConflict {
    public var barks: Bool = false
    public init(kind: String) { super(kind) }
}
