/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_codec_consumer

import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*
import oros_json_macros.*

@Test
class JsonLiteralConsumerTest {
    @TestCase
    func expressionMacroBuildsMutableJsonNode(): Unit {
        let dynamicKey = "user"
        let tree = @Json({
            $(dynamicKey): "Ada",
            "items": [1, true],
        })

        @Expect(YJson.toJson(tree), "{\"user\":\"Ada\",\"items\":[1,true]}")

        tree.asObject().put("active", JsonNode.boolean(true))
        @Expect(tree.asObject().get("active").getOrThrow().asBool(), true)
        @Expect(YJson.toJson(tree), "{\"user\":\"Ada\",\"items\":[1,true],\"active\":true}")
    }
}
