// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package macro_compile_fail

import oros.json.*
import oros_json_macros.*

// expect-diagnostic: @JsonUsing accepts exactly one codec expression

@JsonCodec
class DoubleUsing {
    @JsonUsing[JsonCodecs.int64]
    @JsonUsingMetadata[JsonCodecs.int64]
    public var value: Int64 = 0

    public init() {}
}
