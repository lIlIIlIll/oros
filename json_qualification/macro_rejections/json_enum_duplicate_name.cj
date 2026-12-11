// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package macro_compile_fail

import oros.json.*
import oros_json_macros.*

// expect-diagnostic: expected declaration, found Count

@JsonCodec
enum DuplicateEnumName {
    @JsonName["payload"]
    Text(String)
    @JsonName["payload"]
    Count(Int64)
}
