// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package macro_compile_fail

import oros.json.*
import oros_json_macros.*

// expect-diagnostic: immutable field `id` requires a constructor parameter

@JsonCodec
class ImmutableNoCtor {
    public let id: Int64 = 1
}
