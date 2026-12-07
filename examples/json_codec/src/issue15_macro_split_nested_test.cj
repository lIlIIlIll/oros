/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_codec_consumer

import std.collection.*
import std.convert.Parsable
import std.sync.*
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*
import oros_json_macros.*

// Issue15SplitLeaf and Issue15SplitTagged live in
// issue15_macro_models_test.cj. These models must compose them through the
// public typed protocol, which is the only seam available across source files.

@JsonCodec
class Issue15SplitHolder {
    public var leaf: Issue15SplitLeaf = Issue15SplitLeaf()
    public var tag: Issue15SplitTagged = Issue15SplitTagged(0)

    public init() {}
}

@JsonCodec
class Issue15SplitArrayHolder {
    public var leaves: Array<Issue15SplitLeaf> = []

    public init() {}
}

@JsonCodec
class Issue15ConcurrentHolder {
    public var leaf: Issue15SplitLeaf = Issue15SplitLeaf()
    public var tag: Issue15SplitTagged = Issue15SplitTagged(0)

    public init() {}
}

@JsonCodec
open class Issue15OpenSplitHolder {
    public var leaf: Issue15SplitLeaf = Issue15SplitLeaf()
    public var tag: Issue15SplitTagged = Issue15SplitTagged(0)

    public init() {}
}

@JsonCodec
open class Issue15InheritedBase {
    public var baseId: Int64
    public var baseLabel: String

    public init(baseId: Int64, baseLabel: String) {
        this.baseId = baseId
        this.baseLabel = baseLabel
    }
}

@JsonCodec
class Issue15InheritedChild <: Issue15InheritedBase {
    public var childLabel: String

    public init(baseId: Int64, baseLabel: String, childLabel: String) {
        super(baseId, baseLabel)
        this.childLabel = childLabel
    }
}

@JsonCodec
open class Issue15InheritedMiddle <: Issue15InheritedBase {
    @JsonAlias["legacy_child_label"]
    public var childLabel: String

    public init(baseId: Int64, baseLabel: String, childLabel: String) {
        super(baseId, baseLabel)
        this.childLabel = childLabel
    }
}

@JsonCodec
class Issue15InheritedGrandChild <: Issue15InheritedMiddle {
    public var depth: Int64

    public init(baseId: Int64, baseLabel: String, childLabel: String, depth: Int64) {
        super(baseId, baseLabel, childLabel)
        this.depth = depth
    }
}

@JsonCodec
open class Issue15ImplicitBase {
    public var baseId: Int64 = 5
}

@JsonCodec
class Issue15ImplicitChild <: Issue15ImplicitBase {
    public var extra: String = ""

    public init() {}
}

private func issue15SplitRejects(code: String, action: () -> Unit): Unit {
    try {
        action()
        @Fail("expected JsonException with code ${code}")
    } catch (error: JsonException) {
        @Expect(error.code, code)
    }
}

// A real base class that was never annotated: previously a compile error, so
// silently dropping its fields would be a new defect. The generated protocol
// must reject both directions instead.
open class Issue15PlainBase {
    public var baseValue: Int64 = 0

    public init() {}
}

@JsonCodec
class Issue15PlainChild <: Issue15PlainBase {
    public var childValue: Int64 = 0

    public init() {}
}

// Base class first, then an interface, then a second interface. The source
// macro cannot classify these entries, so all of them must be handled.
interface Issue15MarkerInterface {}

@JsonCodec
open class Issue15MixedBase {
    public var mixedId: Int64

    public init(mixedId: Int64) { this.mixedId = mixedId }
}

@JsonCodec
class Issue15MixedChild <: Issue15MixedBase & ToString & Issue15MarkerInterface {
    public var mixedExtra: String

    public init(mixedId: Int64, mixedExtra: String) {
        super(mixedId)
        this.mixedExtra = mixedExtra
    }

    public func toString(): String { mixedId.toString() + mixedExtra }
}

// A base class whose wire contract differs from its property names, plus an
// adapter codec and a mutable field that only exists after construction. The
// child must decode every one of them through the base codec's own decisions.
@JsonCodec
open class Issue15RenamedBase {
    @JsonName["base_id"]
    @JsonAlias["legacy_base_id"]
    public let baseId: Int64

    @JsonUsing[JsonCodecs.array(JsonCodecs.int64)]
    @JsonName["base_values"]
    public var baseValues: Array<Int64> = []

    public var trailing: String = ""

    public init(baseId: Int64) { this.baseId = baseId }
}

@JsonCodec
open class Issue15RenamedMiddle <: Issue15RenamedBase {
    @JsonName["middle_tag"]
    public var middleTag: String

    public init(baseId: Int64, middleTag: String) {
        super(baseId)
        this.middleTag = middleTag
    }
}

@JsonCodec
class Issue15RenamedLeaf <: Issue15RenamedMiddle {
    @JsonName["leaf_note"]
    public var leafNote: String

    public init(baseId: Int64, middleTag: String, leafNote: String) {
        super(baseId, middleTag)
        this.leafNote = leafNote
    }
}

// An adapter referenced by a package-level name that the generated `read`
// method also uses for its own parameter: the adapter must be resolved through
// the bound codec member, not re-expanded inside the method body.
class Issue15TextInt64Codec <: JsonCodec<Int64> {
    public func write(value: Int64, writer: JsonWriter): Unit { writer.writeString(value.toString()) }

    public func read(reader: JsonReader): Int64 { Int64.parse(reader.readString()) }
}

private let reader: JsonCodec<Int64> = Issue15TextInt64Codec()

@JsonCodec
open class Issue15AdaptedBase {
    @JsonUsing[reader]
    @JsonAlias["legacy_id"]
    public var adaptedId: Int64 = 0

    public init(adaptedId: Int64) { this.adaptedId = adaptedId }
}

@JsonCodec
class Issue15AdaptedChild <: Issue15AdaptedBase {
    public init(adaptedId: Int64) { super(adaptedId) }
}

@JsonCodec
open class Issue15OpenAdaptedChild <: Issue15AdaptedBase {
    public init(adaptedId: Int64) { super(adaptedId) }
}

@JsonCodec
class Issue15NarrowedChild <: Issue15AdaptedBase {
    public init(adaptedId: Int32) { super(Int64(adaptedId)) }
}

private let issue15GenericCodecConstructions = AtomicInt64(0)

class Issue15CountingCodec <: JsonCodec<Int64> {
    private var reads = 0

    public init() { let _ = issue15GenericCodecConstructions.fetchAdd(1) }
    public func write(value: Int64, writer: JsonWriter): Unit { writer.writeInt64(value) }
    public func read(reader: JsonReader): Int64 {
        let value = reader.readInt64()
        reads++
        value + reads
    }
}

@JsonCodec
open class Issue15GenericAdapterBase<T> {
    @JsonUsing[Issue15CountingCodec()]
    public var measured: Int64 = 0

    public init() {}
}

@JsonCodec
class Issue15GenericAdapterChild <: Issue15GenericAdapterBase<Int64> {
    public init() { super() }
}

@JsonCodec
class Issue15AdaptedHolder {
    @JsonUsing[reader]
    public var value: Int64 = 0

    public init() {}
}

// The base field is renamed, and the child constructor consumes it with its own
// normalization. The decoded raw value must reach that constructor once and the
// normalized result must survive.
@JsonCodec
open class Issue15ClampBase {
    @JsonUsing[generatedCodecV1Of()]
    @JsonName["base_level"]
    public var level: Int64 = 0

    public init() {}
}

@JsonCodec
class Issue15ClampChild <: Issue15ClampBase {
    public init(level!: Int64 = 0) {
        super()
        this.level = if (level < 0) { 0 } else { level }
    }
}

// This child does not consume the parent's mutable field; the decoded value
// must reach the already-constructed instance instead of the constant super
// argument.
@JsonCodec
open class Issue15ConstantBase {
    public var retries: Int64 = 0

    public init(retries: Int64) { this.retries = retries }
}

@JsonCodec
class Issue15ConstantChild <: Issue15ConstantBase {
    public init() { super(3) }
}

private var issue15BaseConstructions: Int64 = 0

@JsonCodec
open class Issue15CountedBase {
    public let countedId: Int64

    public init(countedId: Int64) {
        issue15BaseConstructions++
        this.countedId = countedId
    }
}

@JsonCodec
open class Issue15CountedMiddle <: Issue15CountedBase {
    public var countedTag: String

    public init(countedId: Int64, countedTag: String) {
        super(countedId)
        this.countedTag = countedTag
    }
}

@JsonCodec
class Issue15CountedLeaf <: Issue15CountedMiddle {
    public var countedNote: String

    public init(countedId: Int64, countedTag: String, countedNote: String) {
        super(countedId, countedTag)
        this.countedNote = countedNote
    }
}

@Test
class Issue15MacroSplitFileNestingTest {
    @TestCase
    func splitFileNestedModelsCompileAndRoundTrip(): Unit {
        let holder = Issue15SplitHolder()
        holder.leaf = Issue15SplitLeaf()
        holder.leaf.x = 4
        holder.tag = Issue15SplitTagged(9)
        let text = YJson.toJson(holder)
        @Expect(text, "{\"leaf\":{\"x\":4},\"tag\":{\"id\":9}}")
        let decoded = YJson.fromJson<Issue15SplitHolder>(text)
        @Expect(decoded.leaf.x, 4)
        @Expect(decoded.tag.id, 9)
        // The concrete and erased entry points must agree.
        @Expect(YJson.toJson(decoded, codec: Issue15SplitHolderJson), text)
        @Expect(YJson.toJson<Issue15SplitHolder>(decoded,
            codec: Issue15SplitHolderJson), text)
        @Expect(String.fromUtf8(YJson.toJsonBytes(decoded,
            codec: Issue15SplitHolderJson)), text)
        let erased: JsonCodec<Issue15SplitHolder> = Issue15SplitHolderJson
        @Expect(YJson.fromJson(text, codec: erased).leaf.x, 4)
        @Expect(YJson.fromJson(unsafe { text.rawData() },
            codec: Issue15SplitHolderJson).tag.id, 9)
    }

    @TestCase
    func openSplitFileModelUsesTheExplicitRuntimeOverload(): Unit {
        // Open models have no implicit provider or concrete YJson overload.
        let text = "{\"leaf\":{\"x\":3},\"tag\":{\"id\":8}}"
        let value = YJson.fromJson(text, codec: Issue15OpenSplitHolderJson)
        @Expect(value.leaf.x, 3)
        @Expect(value.tag.id, 8)
        @Expect(YJson.toJson(value, codec: Issue15OpenSplitHolderJson), text)
    }

    @TestCase
    func concurrentFirstUsePublishesCompleteFieldCodecs(): Unit {
        let start = Mutex()
        let jobs = ArrayList<Future<String>>()
        synchronized(start) {
            for (index in 0..8) {
                jobs.add(spawn { =>
                    synchronized(start) {}
                    let text = "{\"leaf\":{\"x\":${index}},\"tag\":{\"id\":${index + 1}}}"
                    var encoded = ""
                    for (_ in 0..64) {
                        let value = YJson.fromJson<Issue15ConcurrentHolder>(text)
                        if (value.leaf.x != index || value.tag.id != index + 1) {
                            throw Exception("concurrent decode returned another worker's values")
                        }
                        encoded = YJson.toJson(value)
                        if (encoded != text) {
                            throw Exception("concurrent encode did not preserve the nested fields")
                        }
                    }
                    encoded
                })
            }
        }
        for (index in 0..jobs.size) {
            @Expect(jobs[index].get(),
                "{\"leaf\":{\"x\":${index}},\"tag\":{\"id\":${index + 1}}}")
        }
    }

    @TestCase
    func splitFileNestedModelsInsideCollections(): Unit {
        let holder = Issue15SplitArrayHolder()
        let first = Issue15SplitLeaf()
        first.x = 1
        let second = Issue15SplitLeaf()
        second.x = 2
        holder.leaves = [first, second]
        let text = YJson.toJson(holder)
        @Expect(text, "{\"leaves\":[{\"x\":1},{\"x\":2}]}")
        let decoded = YJson.fromJson<Issue15SplitArrayHolder>(text)
        @Expect(decoded.leaves.size, 2)
        @Expect(decoded.leaves[1].x, 2)
    }

    @TestCase
    func splitFileNestingKeepsErrorPaths(): Unit {
        let error = @AssertThrows[JsonException](
            YJson.fromJson<Issue15SplitHolder>("{\"leaf\":{\"x\":1,\"\\u0078\":2}}"))
        @Expect(error.code, "duplicate_key")
        @Expect(error.path, "/leaf/x")
    }
}

@Test
class Issue15MacroInheritedFieldsTest {
    @TestCase
    func generatedChildComposesInheritedBaseFields(): Unit {
        let child = Issue15InheritedChild(3, "base", "child")
        let text = YJson.toJson(child)
        @Expect(text, "{\"baseId\":3,\"baseLabel\":\"base\",\"childLabel\":\"child\"}")
        let decoded = YJson.fromJson<Issue15InheritedChild>(text)
        @Expect(decoded.baseId, 3)
        @Expect(decoded.baseLabel, "base")
        @Expect(decoded.childLabel, "child")
        // Every entry point must produce the same document.
        @Expect(YJson.toJson(decoded, codec: Issue15InheritedChildJson), text)
        let erased: JsonCodec<Issue15InheritedChild> = Issue15InheritedChildJson
        @Expect(YJson.toJson(decoded, codec: erased), text)
        @Expect(YJson.fromJson(text, codec: erased).baseLabel, "base")
        @Expect(YJson.fromJson(unsafe { text.rawData() },
            codec: Issue15InheritedChildJson).childLabel, "child")
    }

    @TestCase
    func threeLevelInheritanceComposesEachLevelOnce(): Unit {
        let value = Issue15InheritedGrandChild(1, "b", "c", 2)
        let text = YJson.toJson(value)
        @Expect(text,
            "{\"baseId\":1,\"baseLabel\":\"b\",\"childLabel\":\"c\",\"depth\":2}")
        let decoded = YJson.fromJson<Issue15InheritedGrandChild>(text)
        @Expect(decoded.baseId, 1)
        @Expect(decoded.childLabel, "c")
        @Expect(decoded.depth, 2)
    }

    @TestCase
    func inheritedFieldsSurviveImplicitBaseConstructor(): Unit {
        let child = Issue15ImplicitChild()
        child.extra = "e"
        @Expect(YJson.toJson(child), "{\"baseId\":5,\"extra\":\"e\"}")
        let decoded = YJson.fromJson<Issue15ImplicitChild>("{\"extra\":\"e\"}")
        @Expect(decoded.baseId, 5)
        @Expect(decoded.extra, "e")
    }

    @TestCase
    func genericInterfaceModelInAnotherFileRoundTrips(): Unit {
        let text = YJson.toJson(Issue15GenericTagged<Int64>(4))
        @Expect(text, "{\"value\":4}")
        @Expect(YJson.fromJson<Issue15GenericTagged<Int64>>(text).value, 4)
    }

    @TestCase
    func unannotatedRealBaseIsRejectedInsteadOfLosingFields(): Unit {
        let child = Issue15PlainChild()
        child.baseValue = 1
        child.childValue = 2
        // Write and read must both refuse: dropping the base fields would be
        // silent data loss, and accepting them would emit fields the base
        // codec does not own.
        issue15SplitRejects("codec_contract", { =>
            let _ = YJson.toJson(child)
        })
        issue15SplitRejects("codec_contract", { =>
            let _ = YJson.toJson(child, codec: Issue15PlainChildJson)
        })
        issue15SplitRejects("codec_contract", { =>
            let _ = YJson.fromJson<Issue15PlainChild>(
                "{\"baseValue\":1,\"childValue\":2}")
        })
        issue15SplitRejects("codec_contract", { =>
            let _ = YJson.fromJson("{\"baseValue\":1,\"childValue\":2}",
                codec: Issue15PlainChildJson)
        })
    }

    @TestCase
    func classFollowedByInterfacesComposesOnlyTheBaseFields(): Unit {
        let child = Issue15MixedChild(11, "e")
        let text = YJson.toJson(child)
        @Expect(text, "{\"mixedId\":11,\"mixedExtra\":\"e\"}")
        let decoded = YJson.fromJson<Issue15MixedChild>(text)
        @Expect(decoded.mixedId, 11)
        @Expect(decoded.mixedExtra, "e")
        let base = Issue15MixedBase(12)
        @Expect(YJson.toJson(base, codec: Issue15MixedBaseJson), "{\"mixedId\":12}")
        @Expect(YJson.fromJson("{\"mixedId\":12}", codec: Issue15MixedBaseJson).mixedId, 12)
    }

    // Regression: a subclass used to write inherited fields with the base's
    // external names but read them back by constructor-parameter name.
    @TestCase
    func inheritedRenamedFieldsRoundTripThroughBaseCodec(): Unit {
        let value = Issue15RenamedLeaf(7, "m", "leaf")
        value.trailing = "t"
        value.baseValues = [1, 2, 3]
        let text = YJson.toJson(value)
        @Expect(text,
            "{\"base_id\":7,\"base_values\":[1,2,3],\"trailing\":\"t\",\"middle_tag\":\"m\",\"leaf_note\":\"leaf\"}")
        let decoded = YJson.fromJson<Issue15RenamedLeaf>(text)
        @Expect(decoded.baseId, 7)
        @Expect(decoded.baseValues, [1, 2, 3])
        @Expect(decoded.trailing, "t")
        @Expect(decoded.middleTag, "m")
        @Expect(decoded.leafNote, "leaf")
        @Expect(YJson.toJson(decoded), text)
    }

    @TestCase
    func inheritedAliasAndAdapterDecodeThroughBaseCodec(): Unit {
        let text = "{\"legacy_base_id\":9,\"base_values\":[4],\"trailing\":\"x\"," +
            "\"middle_tag\":\"m\",\"leaf_note\":\"n\"}"
        let decoded = YJson.fromJson<Issue15RenamedLeaf>(text)
        @Expect(decoded.baseId, 9)
        @Expect(decoded.baseValues, [4])
        @Expect(decoded.trailing, "x")
        @Expect(decoded.middleTag, "m")
        @Expect(decoded.leafNote, "n")
        // The adapter must still enforce the base field's own codec.
        let bad = @AssertThrows[JsonException](YJson.fromJson<Issue15RenamedLeaf>(
            "{\"base_id\":9,\"base_values\":\"nope\",\"middle_tag\":\"m\",\"leaf_note\":\"n\"}"))
        @Expect(bad.code, "parse_error")
    }

    @TestCase
    func inheritedDuplicateKeyPolicyComesFromTheBaseField(): Unit {
        let text = "{\"base_id\":1,\"base_id\":2,\"middle_tag\":\"m\",\"leaf_note\":\"n\"}"
        let rejected = @AssertThrows[JsonException](YJson.fromJson<Issue15RenamedLeaf>(text))
        @Expect(rejected.code, "duplicate_key")
        let accepted = YJson.fromJson<Issue15RenamedLeaf>(text,
            options: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.LastWins))
        @Expect(accepted.baseId, 2)
    }

    @TestCase
    func unknownFieldStillRejectedAlongsideInheritedFields(): Unit {
        let input = "{\"base_id\":1,\"middle_tag\":\"m\",\"leaf_note\":\"n\",\"ghost\":1}"
        // Default policy ignores unknown names, so an inherited model must not
        // turn a top-level unknown into a base-field rejection.
        @Expect(YJson.fromJson<Issue15RenamedLeaf>(input).baseId, 1)
        let error = @AssertThrows[JsonException](YJson.fromJson<Issue15RenamedLeaf>(
            input, options: JsonReadOptions(unknownFieldPolicy: JsonUnknownFieldPolicy.Reject)))
        @Expect(error.code, "unknown_field")
    }

    @TestCase
    func threeLevelDecodeConstructsEachAncestorOnce(): Unit {
        issue15BaseConstructions = 0
        let decoded = YJson.fromJson<Issue15CountedLeaf>(
            "{\"countedId\":5,\"countedTag\":\"t\",\"countedNote\":\"n\"}")
        @Expect(decoded.countedId, 5)
        @Expect(decoded.countedTag, "t")
        @Expect(decoded.countedNote, "n")
        // One construction is the child constructor's own `super` chain.
        @Expect(issue15BaseConstructions, 1)
        issue15BaseConstructions = 0
        let encoded = YJson.toJson(Issue15CountedLeaf(6, "a", "b"))
        @Expect(encoded, "{\"countedId\":6,\"countedTag\":\"a\",\"countedNote\":\"b\"}")
        @Expect(issue15BaseConstructions, 1)
    }

    // Regression: the inherited read helper re-emitted the `@JsonUsing`
    // expression inside a method whose own `reader: JsonReader` parameter
    // shadowed the package-level codec of the same name, and lost the inferred
    // field type. Both a plain model and an inherited one must use the bound
    // typed codec.
    @TestCase
    func inheritedAdapterCodecUsesTheBoundBinding(): Unit {
        let holder = YJson.fromJson<Issue15AdaptedHolder>("{\"value\":\"9\"}")
        @Expect(holder.value, 9)
        @Expect(YJson.toJson(holder), "{\"value\":\"9\"}")
        let encoded = YJson.toJson(Issue15AdaptedChild(7))
        @Expect(encoded, "{\"adaptedId\":\"7\"}")
        @Expect(YJson.fromJson<Issue15AdaptedChild>(encoded).adaptedId, 7)
    }

    @TestCase
    func inheritedAliasAndCanonicalShareOneDuplicateState(): Unit {
        // Both spellings reach the base's single field, so the second one is a
        // duplicate even though the child descriptor lists only the canonical
        // name; the error keeps the offending field's path.
        let canonicalThenAlias = "{\"adaptedId\":\"1\",\"legacy_id\":\"2\"}"
        let aliasThenCanonical = "{\"legacy_id\":\"1\",\"adaptedId\":\"2\"}"
        let first = @AssertThrows[JsonException](YJson.fromJson<Issue15AdaptedChild>(canonicalThenAlias))
        @Expect(first.code, "duplicate_key")
        @Expect(first.path, "/legacy_id")
        let second = @AssertThrows[JsonException](YJson.fromJson<Issue15AdaptedChild>(aliasThenCanonical))
        @Expect(second.code, "duplicate_key")
        @Expect(second.path, "/adaptedId")
        let lastWinsA = YJson.fromJson<Issue15AdaptedChild>(canonicalThenAlias,
            options: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.LastWins))
        @Expect(lastWinsA.adaptedId, 2)
        let lastWinsB = YJson.fromJson<Issue15AdaptedChild>(aliasThenCanonical,
            options: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.LastWins))
        @Expect(lastWinsB.adaptedId, 2)
    }

    @TestCase
    func inheritedFastEntryKeepsTheOwnFieldAliasPath(): Unit {
        let text = "{\"baseId\":1,\"baseLabel\":\"base\",\"childLabel\":\"first\",\"legacy_child_label\":\"last\"}"
        let error = @AssertThrows[JsonException](
            YJson.fromJson(text, codec: Issue15InheritedMiddleJson))
        @Expect(error.code, "duplicate_key")
        @Expect(error.path, "/legacy_child_label")
    }

    @TestCase
    func inheritedFastEntryKeepsTheRepeatedFieldPath(): Unit {
        let text = "{\"baseId\":1,\"baseLabel\":\"base\",\"childLabel\":\"first\",\"childLabel\":\"last\"}"
        let error = @AssertThrows[JsonException](
            YJson.fromJson(text, codec: Issue15InheritedMiddleJson))
        @Expect(error.code, "duplicate_key")
        @Expect(error.path, "/childLabel")
    }

    @TestCase
    func inheritedFastAdapterParseErrorKeepsAliasAndOffset(): Unit {
        let error = @AssertThrows[JsonException](
            YJson.fromJson("{\"legacy_id\":7}", codec: Issue15OpenAdaptedChildJson))
        @Expect(error.code, "parse_error")
        @Expect(error.path, "/legacy_id")
        @Expect(error.location.getOrThrow().byteOffset, 13)
    }

    @TestCase
    func inheritedFieldUsesChildTypeWhenConstructorNarrowsIt(): Unit {
        @Expect(YJson.fromJson<Issue15NarrowedChild>("{\"adaptedId\":7}").adaptedId, 7)
        @Expect(YJson.fromJson<Issue15NarrowedChild>("{\"legacy_id\":8}").adaptedId, 8)
        let outside = @AssertThrows[JsonException](
            YJson.fromJson<Issue15NarrowedChild>("{\"legacy_id\":2147483648}"))
        @Expect(outside.code, "number_out_of_range")
    }

    @TestCase
    func inheritedGenericAdapterIsBoundOnlyOnMatchAndOncePerObject(): Unit {
        let before = issue15GenericCodecConstructions.load()
        let value = YJson.fromJson<Issue15GenericAdapterChild>(
            "{\"unknown\":0,\"measured\":7,\"another\":false,\"measured\":8}",
            options: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.LastWins))
        @Expect(value.measured, 10)
        @Expect(issue15GenericCodecConstructions.load() - before, 1)
        let second = YJson.fromJson<Issue15GenericAdapterChild>("{\"measured\":8}")
        @Expect(second.measured, 9)
        @Expect(issue15GenericCodecConstructions.load() - before, 2)
        let unrelated = YJson.fromJson<Issue15GenericAdapterChild>("{\"unknown\":0}")
        @Expect(unrelated.measured, 0)
        @Expect(issue15GenericCodecConstructions.load() - before, 2)
    }

    // Regression: the post-construction assignment used to overwrite a value
    // the child constructor had already normalized.
    @TestCase
    func inheritedMutableFieldConsumedByChildConstructorKeepsClamp(): Unit {
        @Expect(YJson.fromJson<Issue15ClampChild>("{\"base_level\":-1}").level, 0)
        @Expect(YJson.toJson(Issue15ClampChild(level: 5)), "{\"base_level\":5}")
        @Expect(YJson.fromJson<Issue15ClampChild>("{\"base_level\":5}").level, 5)
        @Expect(YJson.fromJson<Issue15ClampChild>("{}").level, 0)
        @Expect(YJson.fromJson<Issue15ClampChild>("{\"level\":5}").level, 5)
    }

    // Regression: apply used to skip every field named in the *declaring*
    // class's constructor, so a decoded value never reached a parent whose
    // constructor the subclass calls with a constant.
    @TestCase
    func inheritedMutableFieldNotConsumedReachesInstance(): Unit {
        @Expect(YJson.fromJson<Issue15ConstantChild>("{\"retries\":9}").retries, 9)
        @Expect(YJson.fromJson<Issue15ConstantChild>("{}").retries, 3)
    }
}
