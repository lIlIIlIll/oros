// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package macro_compile_fail

import oros.json.*
import oros_json_macros.*

// expect-diagnostic: @JsonSubtype expects a wire name and concrete type

@JsonCodec
@JsonSubtype["dog"]
open class Animal {
    public let id: Int64
    public init(id: Int64) { this.id = id }
}
