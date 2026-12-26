// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package macro_compile_fail

import oros.json.*
import oros_json_macros.*

// expect-diagnostic: duplicate JSON name "legacy"

@JsonCodec
class DuplicateAlias {
    @JsonName["current"]
    @JsonAlias["legacy"]
    public let x: Int64
    @JsonName["legacy"]
    public let y: Int64

    public init(x: Int64, y: Int64) {
        this.x = x
        this.y = y
    }
}
