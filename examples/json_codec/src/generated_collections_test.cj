/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_codec_consumer

import oros.io.{BytesReader, MemoryStream}
import oros.bytes.ByteView
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*
import oros_json_macros.*

@JsonCodec
class ExternalCollectionEnvelope {
    public let arrayLists: Array<ArrayList<Int64>>
    public let listMaps: ArrayList<HashMap<String, Int64>>
    public let mapArrays: HashMap<String, Array<Int64>>

    public init(
        arrayLists: Array<ArrayList<Int64>>,
        listMaps: ArrayList<HashMap<String, Int64>>,
        mapArrays: HashMap<String, Array<Int64>>
    ) {
        this.arrayLists = arrayLists
        this.listMaps = listMaps
        this.mapArrays = mapArrays
    }
}

@JsonCodec
class ExternalStringArrayEnvelope {
    public let labels: Array<String>

    public init(labels: Array<String>) {
        this.labels = labels
    }
}

@JsonCodec
class ExternalPrimitiveContainerEnvelope {
    public let flags: ArrayList<Bool>
    public let scores: HashMap<String, Float64>
    public let maybeFlags: Option<ArrayList<Bool>>
    public let maybeScores: Option<HashMap<String, Float64>>

    public init(
        flags: ArrayList<Bool>,
        scores: HashMap<String, Float64>,
        maybeFlags: Option<ArrayList<Bool>>,
        maybeScores: Option<HashMap<String, Float64>>
    ) {
        this.flags = flags
        this.scores = scores
        this.maybeFlags = maybeFlags
        this.maybeScores = maybeScores
    }
}

@JsonCodec
class ExternalFastReadEnvelope {
    public let tags: ArrayList<String>
    public let metrics: HashMap<String, Int64>
    public let nickname: Option<String>

    public init(
        tags: ArrayList<String>,
        metrics: HashMap<String, Int64>,
        nickname: Option<String>
    ) {
        this.tags = tags
        this.metrics = metrics
        this.nickname = nickname
    }
}

@JsonCodec
class ExternalScalarRecord {
    public var i1: Int64 = 0
    public var label: String = ""
    public var ratio: Float64 = 0.0
    public var enabled: Bool = false
    public var i2: Int64 = 0
    public var tail: String = ""
    public var ratio2: Float64 = 0.0
    public var enabled2: Bool = false
    public init() {}
}

@JsonCodec
class ExternalNonCompactInner {
    @JsonUsing[JsonCodecs.array(JsonCodecs.int64)]
    public let numbers: Array<Int64>

    public init(numbers: Array<Int64>) {
        this.numbers = numbers
    }
}

@JsonCodec
class ExternalNestedFallbackEnvelope {
    public let items: Array<ExternalNonCompactInner>

    public init(items: Array<ExternalNonCompactInner>) {
        this.items = items
    }
}

@JsonCodec
class ExternalRemainingNestingEnvelope {
    public let arrayArrays: Array<Array<Int64>>
    public let arrayMaps: Array<HashMap<String, Int64>>
    public let listArrays: ArrayList<Array<Int64>>
    public let listLists: ArrayList<ArrayList<Int64>>
    public let mapLists: HashMap<String, ArrayList<Int64>>
    public let mapMaps: HashMap<String, HashMap<String, Int64>>

    public init(
        arrayArrays: Array<Array<Int64>>,
        arrayMaps: Array<HashMap<String, Int64>>,
        listArrays: ArrayList<Array<Int64>>,
        listLists: ArrayList<ArrayList<Int64>>,
        mapLists: HashMap<String, ArrayList<Int64>>,
        mapMaps: HashMap<String, HashMap<String, Int64>>
    ) {
        this.arrayArrays = arrayArrays
        this.arrayMaps = arrayMaps
        this.listArrays = listArrays
        this.listLists = listLists
        this.mapLists = mapLists
        this.mapMaps = mapMaps
    }
}

@JsonCodec
class ExternalOptionalUserEnvelope {
    public let member: Option<ExternalUser>

    public init(member: Option<ExternalUser>) {
        this.member = member
    }
}

@JsonCodec
class ExternalFieldBranchEnvelope {
    public let tags: ArrayList<String>
    public let metrics: HashMap<String, Int64>
    @JsonIncludeNull
    public let nickname: Option<String>
    public let members: Array<ExternalUser>
    public let maybeMember: Option<ExternalUser>
    @JsonUsing[JsonCodecs.array(JsonCodecs.int64)]
    public let customNumbers: Array<Int64>

    public init(
        tags: ArrayList<String>,
        metrics: HashMap<String, Int64>,
        nickname: Option<String>,
        members: Array<ExternalUser>,
        maybeMember: Option<ExternalUser>,
        customNumbers: Array<Int64>
    ) {
        this.tags = tags
        this.metrics = metrics
        this.nickname = nickname
        this.members = members
        this.maybeMember = maybeMember
        this.customNumbers = customNumbers
    }
}

private func externalNonEmptyEnvelope(): ExternalCollectionEnvelope {
    let numbers = ArrayList<Int64>([1, 2])
    let metrics = HashMap<String, Int64>()
    metrics.add("count", 3)
    let arrays = HashMap<String, Array<Int64>>()
    arrays.add("team", [4, 5])
    ExternalCollectionEnvelope(
        [numbers],
        ArrayList<HashMap<String, Int64>>([metrics]),
        arrays
    )
}

private func externalEmptyEnvelope(): ExternalCollectionEnvelope {
    ExternalCollectionEnvelope(
        Array<ArrayList<Int64>>(0, repeat: ArrayList<Int64>()),
        ArrayList<HashMap<String, Int64>>(),
        HashMap<String, Array<Int64>>()
    )
}

private func externalFastReadError(text: String): JsonException {
    try {
        let _ = Json.fromJson<ExternalFastReadEnvelope>(text)
        throw Exception("expected generated fast-read failure")
    } catch (error: JsonException) {
        error
    }
}

@Test
class GeneratedCollectionConsumerTest {
    @TestCase
    func optionalMapOfInt64ArraysRoundTrips(): Unit {
        let codec = JsonCodecs.option(JsonCodecs.stringMap(JsonCodecs.array(JsonCodecs.int64)))
        let absent = Json.fromJson("null", codec: codec)
        @Assert(absent.isNone())
        @Expect(Json.toJson(absent, codec: codec), "null")

        let decoded = Json.fromJson("{\"empty\":[],\"numbers\":[7,-2]}", codec: codec).getOrThrow()
        @Assert(decoded.size, 2)
        @Assert(decoded["empty"].size, 0)
        @Assert(decoded["numbers"].size, 2)
        @Expect(decoded["numbers"][0], 7)
        @Expect(decoded["numbers"][1], -2)

        let text = Json.toJson(Some(decoded), codec: codec)
        let roundTrip = Json.fromJson(text, codec: codec).getOrThrow()
        @Assert(roundTrip.size, 2)
        @Expect(roundTrip["empty"].size, 0)
        @Assert(roundTrip["numbers"].size, 2)
        @Expect(roundTrip["numbers"][0], 7)
        @Expect(roundTrip["numbers"][1], -2)
    }

    @TestCase
    func generatedScalarRecordRoundTripsThroughCompactCodec(): Unit {
        let value = ExternalScalarRecord()
        value.i1 = 1
        value.label = "scalar"
        value.ratio = 1.5
        value.enabled = true
        value.i2 = -2
        value.tail = "tail"
        value.ratio2 = -2.25
        value.enabled2 = false

        let expected = "{\"i1\":1,\"label\":\"scalar\",\"ratio\":1.500000," +
            "\"enabled\":true,\"i2\":-2,\"tail\":\"tail\"," +
            "\"ratio2\":-2.250000,\"enabled2\":false}"
        let text = Json.toJson(value)
        @Assert(text, expected)

        let decoded = Json.fromJson<ExternalScalarRecord>(text)
        @Expect(decoded.i1, 1)
        @Expect(decoded.label, "scalar")
        @Expect(decoded.ratio, 1.5)
        @Expect(decoded.enabled, true)
        @Expect(decoded.i2, -2)
        @Expect(decoded.tail, "tail")
        @Expect(decoded.ratio2, -2.25)
        @Expect(decoded.enabled2, false)

        let reordered = "{\"enabled\":true,\"i1\":1,\"label\":\"scalar\"," +
            "\"ratio\":1.500000,\"i2\":-2,\"tail\":\"tail\"," +
            "\"ratio2\":-2.250000,\"enabled2\":false,\"unknown\":true}"
        let reorderedDecoded = Json.fromJson<ExternalScalarRecord>(reordered)
        @Expect(reorderedDecoded.i1, 1)
        @Expect(reorderedDecoded.enabled2, false)
        @Expect(reorderedDecoded.tail, "tail")
    }

    @TestCase
    func nonEmptyHashMapOfArraysUsesTypedTopLevelCodec(): Unit {
        let value = HashMap<String, Array<Int64>>()
        value.add("team", [1, 2])

        let compact = Json.toJson(value)
        @Assert(compact, "{\"team\":[1,2]}")

        let decoded = Json.fromJson<HashMap<String, Array<Int64>>>(compact)
        @Assert(decoded.size, 1)
        @Assert(decoded["team"].size, 2)
        @Expect(decoded["team"][0], 1)
        @Expect(decoded["team"][1], 2)
    }

    @TestCase
    func directAndOptionalMapSequencesPreserveOrderAndErrorIndex(): Unit {
        let maps = JsonCodecs.stringMap(JsonCodecs.string)
        let optionalMaps = JsonCodecs.option(maps)
        let array = JsonCodecs.array(maps)
        let list = JsonCodecs.arrayList(maps)
        let optionalArray = JsonCodecs.array(optionalMaps)
        let optionalList = JsonCodecs.arrayList(optionalMaps)
        @Expect(Json.fromJson("[]", codec: array).size, 0)
        @Expect(Json.fromJson("[]", codec: list).size, 0)
        @Expect(Json.fromJson("[]", codec: optionalArray).size, 0)
        @Expect(Json.fromJson("[]", codec: optionalList).size, 0)

        let text = "[{\"x\":\"first\"},{\"x\":\"second\"}]"
        let a = Json.fromJson(text, codec: array)
        let b = Json.fromJson(text, codec: list)
        let c = Json.fromJson(text, codec: optionalArray)
        let d = Json.fromJson(text, codec: optionalList)
        @Assert(a.size, 2)
        @Assert(b.size, 2)
        @Assert(c.size, 2)
        @Assert(d.size, 2)
        @Expect(a[0]["x"], "first")
        @Expect(a[1]["x"], "second")
        @Expect(b[0]["x"], "first")
        @Expect(b[1]["x"], "second")
        @Expect(c[0].getOrThrow()["x"], "first")
        @Expect(c[1].getOrThrow()["x"], "second")
        @Expect(d[0].getOrThrow()["x"], "first")
        @Expect(d[1].getOrThrow()["x"], "second")

        let duplicate = "[{\"x\":\"first\"},{\"x\":\"second\",\"\\u0078\":\"duplicate\"}]"
        let arrayError = @AssertThrows[JsonException](Json.fromJson(duplicate, codec: array))
        let listError = @AssertThrows[JsonException](Json.fromJson(duplicate, codec: list))
        let optionalArrayError = @AssertThrows[JsonException](Json.fromJson(duplicate, codec: optionalArray))
        let optionalListError = @AssertThrows[JsonException](Json.fromJson(duplicate, codec: optionalList))
        for (error in [arrayError, listError, optionalArrayError, optionalListError]) {
            @Expect(error.code, "duplicate_key")
            @Expect(error.path, "/1/x")
        }
    }

    @TestCase
    func primitiveContainerFieldsRoundTripAcrossStringBytesAndStreamTargets(): Unit {
        let flags = ArrayList<Bool>([true, false, true])
        let scores = HashMap<String, Float64>()
        scores.add("score", 1.5)
        let value = ExternalPrimitiveContainerEnvelope(
            flags, scores, Some(flags), Some(scores))

        let expected = "{\"flags\":[true,false,true],\"scores\":{\"score\":1.500000}," +
            "\"maybeFlags\":[true,false,true],\"maybeScores\":{\"score\":1.500000}}"
        let text = Json.toJson(value)
        @Assert(text, expected)

        let bytes = Json.toJsonBytes(value)
        @Assert(String.fromUtf8(bytes), expected)

        let output = MemoryStream()
        Json.writeJson(value, output)
        @Assert(String.fromUtf8(output.toArray()), expected)

        let decoded = Json.fromJson<ExternalPrimitiveContainerEnvelope>(text)
        @Assert(decoded.flags.size, 3)
        @Expect(decoded.flags[1], false)
        @Assert(decoded.scores.size, 1)
        @Expect(decoded.scores["score"], 1.5)
        @Expect(decoded.maybeFlags.getOrThrow()[2], true)
        @Expect(decoded.maybeScores.getOrThrow()["score"], 1.5)

        let byteDecoded = Json.fromJson<ExternalPrimitiveContainerEnvelope>(bytes)
        @Assert(byteDecoded.flags.size, 3)
        @Expect(byteDecoded.scores["score"], 1.5)

        let streamDecoded = Json.fromJson<ExternalPrimitiveContainerEnvelope>(
            BytesReader(ByteView(bytes)))
        @Assert(streamDecoded.flags.size, 3)
        @Expect(streamDecoded.scores["score"], 1.5)
    }

    @TestCase
    func multiEntryFloatMapRoundTripsWithoutExactOrderDependence(): Unit {
        let scores = HashMap<String, Float64>()
        scores.add("a", 1.5)
        scores.add("b", -2.25)
        let value = ExternalPrimitiveContainerEnvelope(
            ArrayList<Bool>(), scores, None<ArrayList<Bool>>, Some(scores))

        let text = Json.toJson(value)
        let decoded = Json.fromJson<ExternalPrimitiveContainerEnvelope>(text)
        @Assert(decoded.scores.size, 2)
        @Expect(decoded.scores["a"], 1.5)
        @Expect(decoded.scores["b"], -2.25)
        @Expect(decoded.maybeFlags.isNone())
        @Assert(decoded.maybeScores.getOrThrow().size, 2)
        @Expect(decoded.maybeScores.getOrThrow()["b"], -2.25)
    }

    @TestCase
    func optionalMapValuesDecodeBeforeEscapedDuplicateKeysAreRejected(): Unit {
        let codec = JsonCodecs.stringMap(JsonCodecs.option(JsonCodecs.int64))
        let duplicate = "{\"a/~\":1,\"a\\u002f~\":2}"
        let error = @AssertThrows[JsonException](Json.fromJson(duplicate, codec: codec))
        @Expect(error.code, "duplicate_key")
        @Expect(error.path, "/a~1~0")

        let options = JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.LastWins)
        let decoded = Json.fromJson(duplicate, codec: codec, options: options)
        @Assert(decoded.size, 1)
        @Expect(decoded["a/~"].getOrThrow(), 2)

        let badValue = "{\"a/~\":1,\"a\\u002f~\":\"bad\"}"
        let parseError = @AssertThrows[JsonException](Json.fromJson(badValue, codec: codec))
        @Expect(parseError.code, "parse_error")
    }

    @TestCase
    func stringArrayFieldUsesDefaultCompactWriterAndRoundTrips(): Unit {
        let value = ExternalStringArrayEnvelope(["alpha", "仓颉", "quote\""])
        let compact = Json.toJson(value)
        @Assert(compact, "{\"labels\":[\"alpha\",\"仓颉\",\"quote\\\"\"]}")
        let decoded = Json.fromJson<ExternalStringArrayEnvelope>(compact)
        @Assert(decoded.labels.size, 3)
        @Expect(decoded.labels[0], "alpha")
        @Expect(decoded.labels[1], "仓颉")
        @Expect(decoded.labels[2], "quote\"")

        let empty = Json.toJson(ExternalStringArrayEnvelope([]))
        @Expect(empty, "{\"labels\":[]}")
        @Expect(Json.fromJson<ExternalStringArrayEnvelope>(empty).labels.size, 0)
        let emptyPretty = Json.toJson(
            ExternalStringArrayEnvelope([]), options: JsonWriteOptions.pretty())
        @Expect(emptyPretty.contains("\n  \"labels\""))
        @Expect(Json.fromJson<ExternalStringArrayEnvelope>(emptyPretty).labels.size, 0)

        let pretty = Json.toJson(value, options: JsonWriteOptions.pretty())
        @Expect(pretty.contains("\n  \"labels\""))
        let prettyDecoded = Json.fromJson<ExternalStringArrayEnvelope>(pretty)
        @Expect(prettyDecoded.labels.size, 3)
        @Expect(prettyDecoded.labels[1], "仓颉")
        @Expect(prettyDecoded.labels[2], "quote\"")
    }

    @TestCase
    func nestedCompactCapabilityFalseFallsBackWithoutInvalidRawWrite(): Unit {
        let value = ExternalNestedFallbackEnvelope([
            ExternalNonCompactInner([1, 2]),
            ExternalNonCompactInner([])
        ])

        let compact = Json.toJson(value)
        @Assert(compact, "{\"items\":[{\"numbers\":[1,2]},{\"numbers\":[]}]}")
        let compactDecoded = Json.fromJson<ExternalNestedFallbackEnvelope>(compact)
        @Expect(compactDecoded.items.size, 2)
        @Expect(compactDecoded.items[0].numbers[1], 2)
        @Expect(compactDecoded.items[1].numbers.size, 0)

        let pretty = Json.toJson(value, options: JsonWriteOptions.pretty())
        @Expect(pretty.contains("\n  \"items\""))
        let prettyDecoded = Json.fromJson<ExternalNestedFallbackEnvelope>(pretty)
        @Expect(prettyDecoded.items[0].numbers[0], 1)
        @Expect(prettyDecoded.items[1].numbers.size, 0)
    }

    @TestCase
    func directCollectionFieldsUseFastReadForEmptyAndNonEmptyValues(): Unit {
        let metrics = HashMap<String, Int64>()
        metrics.add("count", 3)
        let nonEmptyText = "{\"tags\":[\"alpha\",\"仓颉\"],\"metrics\":{\"count\":3},\"nickname\":\"neo\"}"
        let nonEmpty = Json.fromJson<ExternalFastReadEnvelope>(nonEmptyText)
        @Expect(nonEmpty.tags[1], "仓颉")
        @Expect(nonEmpty.metrics["count"], 3)
        @Expect(nonEmpty.nickname.getOrThrow(), "neo")
        @Expect(Json.toJson(nonEmpty), nonEmptyText)

        let empty = Json.fromJson<ExternalFastReadEnvelope>(
            "{\"tags\":[],\"metrics\":{}}")
        @Expect(empty.tags.size, 0)
        @Expect(empty.metrics.size, 0)
        @Expect(empty.nickname.isNone())
        @Expect(Json.toJson(empty), "{\"tags\":[],\"metrics\":{}}")
    }

    @TestCase
    func recursiveGeneratedFastReadUsesPublicJsonEntryPoint(): Unit {
        let nested = Json.fromJson<ArrayList<HashMap<String, ArrayList<ExternalUser>>>>(
            "[{\"team\":[{\"id\":8,\"name\":\"Bob\"},{\"id\":9,\"name\":\"Lin\"}]}]")
        @Assert(nested.size, 1)
        @Assert(nested[0]["team"].size, 2)
        @Expect(nested[0]["team"][1].name, "Lin")
    }

    @TestCase
    func remainingTopLevelNestingPairsCoverCompactPrettyAndRoundTrip(): Unit {
        let oneMap = HashMap<String, Int64>()
        oneMap.add("count", 3)
        let oneList = ArrayList<Int64>([1, 2])
        let nestedMap = HashMap<String, Int64>()
        nestedMap.add("count", 3)

        let arrayArrays: Array<Array<Int64>> = [[1, 2]]
        let arrayMaps: Array<HashMap<String, Int64>> = [oneMap]
        let listArrays = ArrayList<Array<Int64>>([[1, 2]])
        let listLists = ArrayList<ArrayList<Int64>>([oneList])
        let mapLists = HashMap<String, ArrayList<Int64>>()
        mapLists.add("team", oneList)
        let mapMaps = HashMap<String, HashMap<String, Int64>>()
        mapMaps.add("team", nestedMap)

        @Expect(Json.toJson(arrayArrays), "[[1,2]]")
        @Expect(Json.toJson(arrayMaps), "[{\"count\":3}]")
        @Expect(Json.toJson(listArrays), "[[1,2]]")
        @Expect(Json.toJson(listLists), "[[1,2]]")
        @Expect(Json.toJson(mapLists), "{\"team\":[1,2]}")
        @Expect(Json.toJson(mapMaps), "{\"team\":{\"count\":3}}")

        @Expect(Json.fromJson<Array<Array<Int64>>>(Json.toJson(
            arrayArrays, options: JsonWriteOptions.pretty()))[0][1], 2)
        @Expect(Json.fromJson<Array<HashMap<String, Int64>>>(Json.toJson(
            arrayMaps, options: JsonWriteOptions.pretty()))[0]["count"], 3)
        @Expect(Json.fromJson<ArrayList<Array<Int64>>>(Json.toJson(
            listArrays, options: JsonWriteOptions.pretty()))[0][1], 2)
        @Expect(Json.fromJson<ArrayList<ArrayList<Int64>>>(Json.toJson(
            listLists, options: JsonWriteOptions.pretty()))[0][1], 2)
        @Expect(Json.fromJson<HashMap<String, ArrayList<Int64>>>(Json.toJson(
            mapLists, options: JsonWriteOptions.pretty()))["team"][1], 2)
        @Expect(Json.fromJson<HashMap<String, HashMap<String, Int64>>>(Json.toJson(
            mapMaps, options: JsonWriteOptions.pretty()))["team"]["count"], 3)

        let emptyArrayArrays = Array<Array<Int64>>(0, repeat: Array<Int64>())
        let emptyArrayMaps = Array<HashMap<String, Int64>>(
            0, repeat: HashMap<String, Int64>())
        let emptyListArrays = ArrayList<Array<Int64>>()
        let emptyListLists = ArrayList<ArrayList<Int64>>()
        let emptyMapLists = HashMap<String, ArrayList<Int64>>()
        let emptyMapMaps = HashMap<String, HashMap<String, Int64>>()
        @Expect(Json.toJson(emptyArrayArrays), "[]")
        @Expect(Json.toJson(emptyArrayMaps), "[]")
        @Expect(Json.toJson(emptyListArrays), "[]")
        @Expect(Json.toJson(emptyListLists), "[]")
        @Expect(Json.toJson(emptyMapLists), "{}")
        @Expect(Json.toJson(emptyMapMaps), "{}")
        @Expect(Json.fromJson<Array<Array<Int64>>>(Json.toJson(
            emptyArrayArrays, options: JsonWriteOptions.pretty())).size, 0)
        @Expect(Json.fromJson<Array<HashMap<String, Int64>>>(Json.toJson(
            emptyArrayMaps, options: JsonWriteOptions.pretty())).size, 0)
        @Expect(Json.fromJson<ArrayList<Array<Int64>>>(Json.toJson(
            emptyListArrays, options: JsonWriteOptions.pretty())).size, 0)
        @Expect(Json.fromJson<ArrayList<ArrayList<Int64>>>(Json.toJson(
            emptyListLists, options: JsonWriteOptions.pretty())).size, 0)
        @Expect(Json.fromJson<HashMap<String, ArrayList<Int64>>>(Json.toJson(
            emptyMapLists, options: JsonWriteOptions.pretty())).size, 0)
        @Expect(Json.fromJson<HashMap<String, HashMap<String, Int64>>>(Json.toJson(
            emptyMapMaps, options: JsonWriteOptions.pretty())).size, 0)
    }

    @TestCase
    func allTopLevelNestingPairsCoverNonEmptyOuterWithEmptyInner(): Unit {
        let arrayArrays: Array<Array<Int64>> = [Array<Int64>()]
        let arrayLists: Array<ArrayList<Int64>> = [ArrayList<Int64>()]
        let arrayMaps: Array<HashMap<String, Int64>> = [HashMap<String, Int64>()]
        let listArrays = ArrayList<Array<Int64>>([Array<Int64>()])
        let listLists = ArrayList<ArrayList<Int64>>([ArrayList<Int64>()])
        let listMaps = ArrayList<HashMap<String, Int64>>([HashMap<String, Int64>()])
        let mapArrays = HashMap<String, Array<Int64>>()
        mapArrays.add("empty", Array<Int64>())
        let mapLists = HashMap<String, ArrayList<Int64>>()
        mapLists.add("empty", ArrayList<Int64>())
        let mapMaps = HashMap<String, HashMap<String, Int64>>()
        mapMaps.add("empty", HashMap<String, Int64>())

        @Expect(Json.toJson(arrayArrays), "[[]]")
        @Expect(Json.toJson(arrayLists), "[[]]")
        @Expect(Json.toJson(arrayMaps), "[{}]")
        @Expect(Json.toJson(listArrays), "[[]]")
        @Expect(Json.toJson(listLists), "[[]]")
        @Expect(Json.toJson(listMaps), "[{}]")
        @Expect(Json.toJson(mapArrays), "{\"empty\":[]}")
        @Expect(Json.toJson(mapLists), "{\"empty\":[]}")
        @Expect(Json.toJson(mapMaps), "{\"empty\":{}}")

        @Expect(Json.fromJson<Array<Array<Int64>>>(Json.toJson(
            arrayArrays, options: JsonWriteOptions.pretty()))[0].size, 0)
        @Expect(Json.fromJson<Array<ArrayList<Int64>>>(Json.toJson(
            arrayLists, options: JsonWriteOptions.pretty()))[0].size, 0)
        @Expect(Json.fromJson<Array<HashMap<String, Int64>>>(Json.toJson(
            arrayMaps, options: JsonWriteOptions.pretty()))[0].size, 0)
        @Expect(Json.fromJson<ArrayList<Array<Int64>>>(Json.toJson(
            listArrays, options: JsonWriteOptions.pretty()))[0].size, 0)
        @Expect(Json.fromJson<ArrayList<ArrayList<Int64>>>(Json.toJson(
            listLists, options: JsonWriteOptions.pretty()))[0].size, 0)
        @Expect(Json.fromJson<ArrayList<HashMap<String, Int64>>>(Json.toJson(
            listMaps, options: JsonWriteOptions.pretty()))[0].size, 0)
        @Expect(Json.fromJson<HashMap<String, Array<Int64>>>(Json.toJson(
            mapArrays, options: JsonWriteOptions.pretty()))["empty"].size, 0)
        @Expect(Json.fromJson<HashMap<String, ArrayList<Int64>>>(Json.toJson(
            mapLists, options: JsonWriteOptions.pretty()))["empty"].size, 0)
        @Expect(Json.fromJson<HashMap<String, HashMap<String, Int64>>>(Json.toJson(
            mapMaps, options: JsonWriteOptions.pretty()))["empty"].size, 0)
    }

    @TestCase
    func remainingGeneratedNestingFieldsCoverEmptyInnerAndOuterValues(): Unit {
        let emptyMap = HashMap<String, Int64>()
        let emptyList = ArrayList<Int64>()
        let mapLists = HashMap<String, ArrayList<Int64>>()
        mapLists.add("empty", emptyList)
        let mapMaps = HashMap<String, HashMap<String, Int64>>()
        mapMaps.add("empty", emptyMap)
        let value = ExternalRemainingNestingEnvelope(
            [Array<Int64>()],
            [emptyMap],
            ArrayList<Array<Int64>>([Array<Int64>()]),
            ArrayList<ArrayList<Int64>>([emptyList]),
            mapLists,
            mapMaps
        )

        let compact = Json.toJson(value)
        @Assert(compact,
            "{\"arrayArrays\":[[]],\"arrayMaps\":[{}],\"listArrays\":[[]]," +
            "\"listLists\":[[]],\"mapLists\":{\"empty\":[]},\"mapMaps\":{\"empty\":{}}}")
        let decoded = Json.fromJson<ExternalRemainingNestingEnvelope>(compact)
        @Expect(decoded.arrayArrays[0].size, 0)
        @Expect(decoded.arrayMaps[0].size, 0)
        @Expect(decoded.listArrays[0].size, 0)
        @Expect(decoded.listLists[0].size, 0)
        @Expect(decoded.mapLists["empty"].size, 0)
        @Expect(decoded.mapMaps["empty"].size, 0)

        let pretty = Json.toJson(value, options: JsonWriteOptions.pretty())
        let prettyDecoded = Json.fromJson<ExternalRemainingNestingEnvelope>(pretty)
        @Expect(prettyDecoded.arrayArrays[0].size, 0)
        @Expect(prettyDecoded.arrayMaps[0].size, 0)
        @Expect(prettyDecoded.listArrays[0].size, 0)
        @Expect(prettyDecoded.listLists[0].size, 0)
        @Expect(prettyDecoded.mapLists["empty"].size, 0)
        @Expect(prettyDecoded.mapMaps["empty"].size, 0)

        let empty = ExternalRemainingNestingEnvelope(
            Array<Array<Int64>>(0, repeat: Array<Int64>()),
            Array<HashMap<String, Int64>>(0, repeat: HashMap<String, Int64>()),
            ArrayList<Array<Int64>>(),
            ArrayList<ArrayList<Int64>>(),
            HashMap<String, ArrayList<Int64>>(),
            HashMap<String, HashMap<String, Int64>>()
        )
        let emptyCompact = Json.toJson(empty)
        @Assert(emptyCompact,
            "{\"arrayArrays\":[],\"arrayMaps\":[],\"listArrays\":[]," +
            "\"listLists\":[],\"mapLists\":{},\"mapMaps\":{}}")
        let emptyPretty = Json.toJson(empty, options: JsonWriteOptions.pretty())
        let emptyCompactDecoded = Json.fromJson<ExternalRemainingNestingEnvelope>(emptyCompact)
        @Expect(emptyCompactDecoded.arrayArrays.size, 0)
        @Expect(emptyCompactDecoded.arrayMaps.size, 0)
        @Expect(emptyCompactDecoded.listArrays.size, 0)
        @Expect(emptyCompactDecoded.listLists.size, 0)
        @Expect(emptyCompactDecoded.mapLists.size, 0)
        @Expect(emptyCompactDecoded.mapMaps.size, 0)
        let emptyPrettyDecoded = Json.fromJson<ExternalRemainingNestingEnvelope>(emptyPretty)
        @Expect(emptyPrettyDecoded.arrayArrays.size, 0)
        @Expect(emptyPrettyDecoded.arrayMaps.size, 0)
        @Expect(emptyPrettyDecoded.listArrays.size, 0)
        @Expect(emptyPrettyDecoded.listLists.size, 0)
        @Expect(emptyPrettyDecoded.mapLists.size, 0)
        @Expect(emptyPrettyDecoded.mapMaps.size, 0)

        let fullMap = HashMap<String, Int64>()
        fullMap.add("count", 3)
        let fullList = ArrayList<Int64>([1, 2])
        let fullMapLists = HashMap<String, ArrayList<Int64>>()
        fullMapLists.add("team", fullList)
        let fullMapMaps = HashMap<String, HashMap<String, Int64>>()
        fullMapMaps.add("team", fullMap)
        let full = ExternalRemainingNestingEnvelope(
            [[1, 2]],
            [fullMap],
            ArrayList<Array<Int64>>([[1, 2]]),
            ArrayList<ArrayList<Int64>>([fullList]),
            fullMapLists,
            fullMapMaps
        )
        let fullCompact = Json.toJson(full)
        @Assert(fullCompact,
            "{\"arrayArrays\":[[1,2]],\"arrayMaps\":[{\"count\":3}]," +
            "\"listArrays\":[[1,2]],\"listLists\":[[1,2]]," +
            "\"mapLists\":{\"team\":[1,2]},\"mapMaps\":{\"team\":{\"count\":3}}}")
        let fullDecoded = Json.fromJson<ExternalRemainingNestingEnvelope>(fullCompact)
        @Expect(fullDecoded.arrayArrays[0][1], 2)
        @Expect(fullDecoded.arrayMaps[0]["count"], 3)
        @Expect(fullDecoded.listArrays[0][1], 2)
        @Expect(fullDecoded.listLists[0][1], 2)
        @Expect(fullDecoded.mapLists["team"][1], 2)
        @Expect(fullDecoded.mapMaps["team"]["count"], 3)
        let fullPretty = Json.toJson(full, options: JsonWriteOptions.pretty())
        let fullPrettyDecoded = Json.fromJson<ExternalRemainingNestingEnvelope>(fullPretty)
        @Expect(fullPrettyDecoded.arrayArrays[0][1], 2)
        @Expect(fullPrettyDecoded.arrayMaps[0]["count"], 3)
        @Expect(fullPrettyDecoded.listArrays[0][1], 2)
        @Expect(fullPrettyDecoded.listLists[0][1], 2)
        @Expect(fullPrettyDecoded.mapLists["team"][0], 1)
        @Expect(fullPrettyDecoded.mapMaps["team"]["count"], 3)
    }

    @TestCase
    func originalGeneratedNestingFieldsCoverNonEmptyOuterWithEmptyInner(): Unit {
        let arrayLists: Array<ArrayList<Int64>> = [ArrayList<Int64>()]
        let listMaps = ArrayList<HashMap<String, Int64>>([HashMap<String, Int64>()])
        let mapArrays = HashMap<String, Array<Int64>>()
        mapArrays.add("empty", Array<Int64>())
        let value = ExternalCollectionEnvelope(arrayLists, listMaps, mapArrays)

        let compact = Json.toJson(value)
        @Assert(compact,
            "{\"arrayLists\":[[]],\"listMaps\":[{}],\"mapArrays\":{\"empty\":[]}}")
        let compactDecoded = Json.fromJson<ExternalCollectionEnvelope>(compact)
        @Expect(compactDecoded.arrayLists[0].size, 0)
        @Expect(compactDecoded.listMaps[0].size, 0)
        @Expect(compactDecoded.mapArrays["empty"].size, 0)

        let pretty = Json.toJson(value, options: JsonWriteOptions.pretty())
        let prettyDecoded = Json.fromJson<ExternalCollectionEnvelope>(pretty)
        @Expect(prettyDecoded.arrayLists[0].size, 0)
        @Expect(prettyDecoded.listMaps[0].size, 0)
        @Expect(prettyDecoded.mapArrays["empty"].size, 0)
    }

    @TestCase
    func specialDirectAndCustomFieldsRoundTripNonEmptyCompactAndPretty(): Unit {
        let metrics = HashMap<String, Int64>()
        metrics.add("count", 3)
        let value = ExternalFieldBranchEnvelope(
            ArrayList<String>(["alpha", "仓颉"]),
            metrics,
            Some("neo"),
            [ExternalUser(7, "Alice")],
            Some(ExternalUser(8, "Bob")),
            [9, 10]
        )

        let compact = Json.toJson(value)
        @Assert(compact,
            "{\"tags\":[\"alpha\",\"仓颉\"],\"metrics\":{\"count\":3},\"nickname\":\"neo\"," +
            "\"members\":[{\"id\":7,\"name\":\"Alice\"}]," +
            "\"maybeMember\":{\"id\":8,\"name\":\"Bob\"},\"customNumbers\":[9,10]}")
        let compactDecoded = Json.fromJson<ExternalFieldBranchEnvelope>(compact)
        @Expect(compactDecoded.tags[1], "仓颉")
        @Expect(compactDecoded.metrics["count"], 3)
        @Expect(compactDecoded.nickname.getOrThrow(), "neo")
        @Expect(compactDecoded.members[0].name, "Alice")
        @Expect(compactDecoded.maybeMember.getOrThrow().id, 8)
        @Expect(compactDecoded.customNumbers[1], 10)

        let pretty = Json.toJson(value, options: JsonWriteOptions.pretty())
        @Expect(pretty.contains("\n  \"tags\""))
        let prettyDecoded = Json.fromJson<ExternalFieldBranchEnvelope>(pretty)
        @Expect(prettyDecoded.tags[0], "alpha")
        @Expect(prettyDecoded.metrics["count"], 3)
        @Expect(prettyDecoded.members[0].id, 7)
        @Expect(prettyDecoded.customNumbers[0], 9)
    }

    @TestCase
    func specializedFieldsShareCompactRawObjectAndPreservePrettyFallback(): Unit {
        let metrics = HashMap<String, Int64>()
        metrics.add("count", 3)
        let populated = ExternalFastReadEnvelope(
            ArrayList<String>(["alpha", "仓颉"]), metrics, Some("neo"))

        let compact = Json.toJson(populated)
        @Assert(compact,
            "{\"tags\":[\"alpha\",\"仓颉\"],\"metrics\":{\"count\":3},\"nickname\":\"neo\"}")
        let decoded = Json.fromJson<ExternalFastReadEnvelope>(compact)
        @Expect(decoded.tags[1], "仓颉")
        @Expect(decoded.metrics["count"], 3)
        @Expect(decoded.nickname.getOrThrow(), "neo")

        let empty = ExternalFastReadEnvelope(
            ArrayList<String>(), HashMap<String, Int64>(), None<String>)
        let emptyCompact = Json.toJson(empty)
        @Assert(emptyCompact, "{\"tags\":[],\"metrics\":{}}")
        let emptyDecoded = Json.fromJson<ExternalFastReadEnvelope>(emptyCompact)
        @Expect(emptyDecoded.tags.isEmpty())
        @Expect(emptyDecoded.metrics.isEmpty())
        @Expect(emptyDecoded.nickname.isNone())

        let pretty = Json.toJson(populated, options: JsonWriteOptions.pretty())
        @Expect(pretty.contains("\n  \"tags\""))
        @Expect(Json.fromJson<ExternalFastReadEnvelope>(pretty).nickname.getOrThrow(), "neo")
    }

    @TestCase
    func generatedIntMapFieldGrowsBufferAndEscapesLongKeys(): Unit {
        let longName = StringBuilder()
        for (_ in 0..320) { longName.append("x") }
        let plain = longName.toString()
        let escaped = plain + "\"\\\n仓颉"
        let metrics = HashMap<String, Int64>()
        metrics.add(plain, Int64.Max)
        metrics.add(escaped, Int64.Min)
        let value = ExternalFastReadEnvelope(ArrayList<String>(["head"]), metrics, Some("tail"))

        let encoded = Json.toJson(value, codec: ExternalFastReadEnvelopeJson)
        let decoded = Json.fromJson<ExternalFastReadEnvelope>(encoded)
        @Expect(decoded.tags[0], "head")
        @Assert(decoded.metrics.size, 2)
        @Expect(decoded.metrics[plain], Int64.Max)
        @Expect(decoded.metrics[escaped], Int64.Min)
        @Expect(decoded.nickname.getOrThrow(), "tail")
    }

    @TestCase
    func specializedFastReadPreservesFailureCodesAndPaths(): Unit {
        let invalidTag = "{\"tags\":[\"ok\",1],\"metrics\":{},\"nickname\":\"neo\"}"
        let tagsError = externalFastReadError(invalidTag)
        @Expect(tagsError.code, "parse_error")
        @Expect(tagsError.path, "/tags/1")

        let streamError = @AssertThrows[JsonException](
            Json.fromJson<ExternalFastReadEnvelope>(BytesReader(ByteView(invalidTag))))
        @Expect(streamError.code, tagsError.code)
        @Expect(streamError.path, "/tags/1")

        let listError = @AssertThrows[JsonException](
            Json.fromJson("[\"first\",\"second\",3]", codec: JsonCodecs.arrayList(JsonCodecs.string)))
        @Expect(listError.code, "parse_error")
        @Expect(listError.path, "/2")

        let metricsError = externalFastReadError(
            "{\"tags\":[],\"metrics\":{\"count\":\"bad\"},\"nickname\":null}")
        @Expect(metricsError.code, "parse_error")
        @Expect(metricsError.path, "/metrics/count")

        let optionError = externalFastReadError(
            "{\"tags\":[],\"metrics\":{},\"nickname\":1}")
        @Expect(optionError.code, "parse_error")
        @Expect(optionError.path, "/nickname")

        let duplicateError = externalFastReadError(
            "{\"tags\":[],\"tags\":[],\"metrics\":{},\"nickname\":null}")
        @Expect(duplicateError.code, "duplicate_key")
        @Expect(duplicateError.path, "/tags")
    }

    @TestCase
    func generatedOptionFieldOmitsNoneAndRoundTripsSome(): Unit {
        let noneCompact = Json.toJson(ExternalOptionalUserEnvelope(None<ExternalUser>))
        @Assert(noneCompact, "{}")
        @Expect(Json.fromJson<ExternalOptionalUserEnvelope>(noneCompact).member.isNone())

        let someCompact = Json.toJson(
            ExternalOptionalUserEnvelope(Some(ExternalUser(12, "Tao"))))
        @Assert(someCompact, "{\"member\":{\"id\":12,\"name\":\"Tao\"}}")
        let decoded = Json.fromJson<ExternalOptionalUserEnvelope>(someCompact)
        @Expect(decoded.member.getOrThrow().id, 12)
        @Expect(decoded.member.getOrThrow().name, "Tao")
    }

    @TestCase
    func specialDirectAndCustomFieldsRoundTripEmptyCompactAndPretty(): Unit {
        let value = ExternalFieldBranchEnvelope(
            ArrayList<String>(),
            HashMap<String, Int64>(),
            None<String>,
            Array<ExternalUser>(0, repeat: ExternalUser(0, "")),
            None<ExternalUser>,
            Array<Int64>()
        )

        let compact = Json.toJson(value)
        @Assert(compact,
            "{\"tags\":[],\"metrics\":{},\"nickname\":null,\"members\":[],\"customNumbers\":[]}")
        let compactDecoded = Json.fromJson<ExternalFieldBranchEnvelope>(compact)
        @Expect(compactDecoded.tags.size, 0)
        @Expect(compactDecoded.metrics.size, 0)
        @Expect(compactDecoded.nickname.isNone())
        @Expect(compactDecoded.members.size, 0)
        @Expect(compactDecoded.maybeMember.isNone())
        @Expect(compactDecoded.customNumbers.size, 0)

        let pretty = Json.toJson(value, options: JsonWriteOptions.pretty())
        @Expect(pretty.contains("\n"))
        let prettyDecoded = Json.fromJson<ExternalFieldBranchEnvelope>(pretty)
        @Expect(prettyDecoded.tags.size, 0)
        @Expect(prettyDecoded.metrics.size, 0)
        @Expect(prettyDecoded.members.size, 0)
        @Expect(prettyDecoded.customNumbers.size, 0)
    }

    @TestCase
    func emptyTopLevelNestedCollectionsRoundTripCompactAndPretty(): Unit {
        let arrayLists = Array<ArrayList<Int64>>(0, repeat: ArrayList<Int64>())
        let listMaps = ArrayList<HashMap<String, Int64>>()
        let mapArrays = HashMap<String, Array<Int64>>()

        @Expect(Json.toJson(arrayLists), "[]")
        @Expect(Json.toJson(listMaps), "[]")
        @Expect(Json.toJson(mapArrays), "{}")
        @Expect(Json.fromJson<Array<ArrayList<Int64>>>("[]").size, 0)
        @Expect(Json.fromJson<ArrayList<HashMap<String, Int64>>>("[]").size, 0)
        @Expect(Json.fromJson<HashMap<String, Array<Int64>>>("{}").size, 0)
        @Expect(Json.fromJson<Array<ArrayList<Int64>>>(
            Json.toJson(arrayLists, options: JsonWriteOptions.pretty())).size, 0)
        @Expect(Json.fromJson<ArrayList<HashMap<String, Int64>>>(
            Json.toJson(listMaps, options: JsonWriteOptions.pretty())).size, 0)
        @Expect(Json.fromJson<HashMap<String, Array<Int64>>>(
            Json.toJson(mapArrays, options: JsonWriteOptions.pretty())).size, 0)
    }

    @TestCase
    func nonEmptyTopLevelNestedCollectionsRoundTripCompactAndPretty(): Unit {
        let numbers = ArrayList<Int64>([1, 2])
        let arrayLists: Array<ArrayList<Int64>> = [numbers]
        let metrics = HashMap<String, Int64>()
        metrics.add("count", 3)
        let listMaps = ArrayList<HashMap<String, Int64>>([metrics])
        let mapArrays = HashMap<String, Array<Int64>>()
        mapArrays.add("team", [4, 5])

        let compactArrayLists = Json.toJson(arrayLists)
        let compactListMaps = Json.toJson(listMaps)
        let compactMapArrays = Json.toJson(mapArrays)
        @Expect(compactArrayLists, "[[1,2]]")
        @Expect(compactListMaps, "[{\"count\":3}]")
        @Expect(compactMapArrays, "{\"team\":[4,5]}")
        @Expect(Json.fromJson<Array<ArrayList<Int64>>>(compactArrayLists)[0][1], 2)
        @Expect(Json.fromJson<ArrayList<HashMap<String, Int64>>>(compactListMaps)[0]["count"], 3)
        @Expect(Json.fromJson<HashMap<String, Array<Int64>>>(compactMapArrays)["team"][1], 5)

        let prettyArrayLists = Json.toJson(arrayLists, options: JsonWriteOptions.pretty())
        let prettyListMaps = Json.toJson(listMaps, options: JsonWriteOptions.pretty())
        let prettyMapArrays = Json.toJson(mapArrays, options: JsonWriteOptions.pretty())
        @Expect(prettyArrayLists.contains("\n"))
        @Expect(prettyListMaps.contains("\n"))
        @Expect(prettyMapArrays.contains("\n"))
        @Expect(Json.fromJson<Array<ArrayList<Int64>>>(prettyArrayLists)[0][0], 1)
        @Expect(Json.fromJson<ArrayList<HashMap<String, Int64>>>(prettyListMaps)[0]["count"], 3)
        @Expect(Json.fromJson<HashMap<String, Array<Int64>>>(prettyMapArrays)["team"][0], 4)
    }

    @TestCase
    func emptyGeneratedFieldsRoundTripCompactAndPretty(): Unit {
        let value = externalEmptyEnvelope()
        let compact = Json.toJson(value)
        @Expect(compact, "{\"arrayLists\":[],\"listMaps\":[],\"mapArrays\":{}}")
        let compactDecoded = Json.fromJson<ExternalCollectionEnvelope>(compact)
        @Expect(compactDecoded.arrayLists.size, 0)
        @Expect(compactDecoded.listMaps.size, 0)
        @Expect(compactDecoded.mapArrays.size, 0)

        let pretty = Json.toJson(value, options: JsonWriteOptions.pretty())
        @Expect(pretty.contains("\n"))
        let prettyDecoded = Json.fromJson<ExternalCollectionEnvelope>(pretty)
        @Expect(prettyDecoded.arrayLists.size, 0)
        @Expect(prettyDecoded.listMaps.size, 0)
        @Expect(prettyDecoded.mapArrays.size, 0)
    }

    @TestCase
    func nonEmptyGeneratedFieldsRoundTripCompactAndPretty(): Unit {
        let value = externalNonEmptyEnvelope()
        let compact = Json.toJson(value)
        @Expect(compact,
            "{\"arrayLists\":[[1,2]],\"listMaps\":[{\"count\":3}],\"mapArrays\":{\"team\":[4,5]}}")
        let compactDecoded = Json.fromJson<ExternalCollectionEnvelope>(compact)
        @Expect(compactDecoded.arrayLists[0][1], 2)
        @Expect(compactDecoded.listMaps[0]["count"], 3)
        @Expect(compactDecoded.mapArrays["team"][1], 5)

        let pretty = Json.toJson(value, options: JsonWriteOptions.pretty())
        @Expect(pretty.contains("\n  \"arrayLists\""))
        let prettyDecoded = Json.fromJson<ExternalCollectionEnvelope>(pretty)
        @Expect(prettyDecoded.arrayLists[0][0], 1)
        @Expect(prettyDecoded.listMaps[0]["count"], 3)
        @Expect(prettyDecoded.mapArrays["team"][0], 4)
    }
}

private var externalCursorReads: Int64 = 0
private var externalCursorWrites: Int64 = 0
private var externalCursorSemanticReads: Int64 = 0
private var externalCursorSemanticWrites: Int64 = 0
private var externalLegacyReads: Int64 = 0
private var externalLegacyWrites: Int64 = 0

class ExternalCursorValue {
    public let value: Int64
    public init(value: Int64) { this.value = value }
}

private class ExternalCursorValueCodec <: JsonCodec<ExternalCursorValue> &
    GeneratedCursorReadCodecV1<ExternalCursorValue> &
    GeneratedCursorWriteCodecV1<ExternalCursorValue> {
    public func write(value: ExternalCursorValue, writer: JsonWriter): Unit {
        externalCursorSemanticWrites++
        writer.writeInt64(value.value)
    }
    public func read(reader: JsonReader): ExternalCursorValue {
        externalCursorSemanticReads++
        ExternalCursorValue(reader.readInt64())
    }
    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): ExternalCursorValue {
        let _ = reader
        externalCursorReads++
        ExternalCursorValue(cursor.readRawInt64())
    }
    public func supportsCompactCursorWrite(): Bool { true }
    public func writeCompactWithCursor(value: ExternalCursorValue,
        writer: GeneratedSupportV1Writer, cursor: GeneratedSupportV1WriteCursor): Unit {
        let _ = writer
        externalCursorWrites++
        cursor.writeRawInt64(value.value)
    }
}

private class ExternalLegacyValueCodec <: JsonCodec<ExternalCursorValue> {
    public func write(value: ExternalCursorValue, writer: JsonWriter): Unit {
        externalLegacyWrites++
        writer.writeInt64(value.value)
    }
    public func read(reader: JsonReader): ExternalCursorValue {
        externalLegacyReads++
        ExternalCursorValue(reader.readInt64())
    }
}

private let ExternalCursorValueJson: JsonCodec<ExternalCursorValue> = ExternalCursorValueCodec()
private let ExternalLegacyValueJson: JsonCodec<ExternalCursorValue> = ExternalLegacyValueCodec()

@JsonCodec
class ExternalCursorCodecEnvelope {
    @JsonUsing[JsonCodecs.stringMap(JsonCodecs.arrayList(ExternalCursorValueJson))]
    public let values: HashMap<String, ArrayList<ExternalCursorValue>>
    public init(values: HashMap<String, ArrayList<ExternalCursorValue>>) { this.values = values }
}

@JsonCodec
class ExternalLegacyCodecEnvelope {
    @JsonUsing[JsonCodecs.arrayList(ExternalLegacyValueJson)]
    public let values: ArrayList<ExternalCursorValue>
    public init(values: ArrayList<ExternalCursorValue>) { this.values = values }
}

@Test
class GeneratedCustomCursorCodecTest {
    private func resetCounters(): Unit {
        externalCursorReads = 0
        externalCursorWrites = 0
        externalCursorSemanticReads = 0
        externalCursorSemanticWrites = 0
        externalLegacyReads = 0
        externalLegacyWrites = 0
    }

    @TestCase
    func optInCustomCodecKeepsCursorAcrossNestedContainersAndEntrypoints(): Unit {
        resetCounters()
        let items = ArrayList<ExternalCursorValue>([
            ExternalCursorValue(7), ExternalCursorValue(8)])
        let values = HashMap<String, ArrayList<ExternalCursorValue>>()
        values.add("items", items)
        let value = ExternalCursorCodecEnvelope(values)

        let text = Json.toJson(value)
        @Expect(text, "{\"values\":{\"items\":[7,8]}}")
        let bytes = Json.toJsonBytes(value)
        let output = MemoryStream()
        Json.writeJson(value, output)
        @Expect(String.fromUtf8(bytes), text)
        @Expect(String.fromUtf8(output.toArray()), text)
        @Expect(externalCursorWrites, 6)
        @Expect(externalCursorSemanticWrites, 0)

        @Expect(Json.fromJson<ExternalCursorCodecEnvelope>(text).values["items"][1].value, 8)
        @Expect(Json.fromJson<ExternalCursorCodecEnvelope>(bytes).values["items"][0].value, 7)
        @Expect(externalCursorReads, 4)
        @Expect(externalCursorSemanticReads, 0)

        let input = BytesReader(ByteView(bytes))
        @Expect(Json.fromJson<ExternalCursorCodecEnvelope>(input).values["items"][1].value, 8)
        @Expect(externalCursorSemanticReads, 2)
    }

    @TestCase
    func nonOptInCustomCodecFallsBackBeforeCompactBytesAreWritten(): Unit {
        resetCounters()
        let value = ExternalLegacyCodecEnvelope(ArrayList<ExternalCursorValue>([
            ExternalCursorValue(3), ExternalCursorValue(4)]))

        let text = Json.toJson(value)
        @Expect(text, "{\"values\":[3,4]}")
        @Expect(externalLegacyWrites, 2)
        @Expect(Json.fromJson<ExternalLegacyCodecEnvelope>(text).values[1].value, 4)
        @Expect(externalLegacyReads, 2)

        let pretty = Json.toJson(value, options: JsonWriteOptions.pretty())
        @Expect(pretty.contains("\n  \"values\""))
        @Expect(Json.fromJson<ExternalLegacyCodecEnvelope>(pretty).values[0].value, 3)
    }
}
