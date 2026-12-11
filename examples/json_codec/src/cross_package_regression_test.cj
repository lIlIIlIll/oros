/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_codec_consumer

import oros.io.Reader
import oros.json.*
import std.collection.*
import std.convert.Parsable
import std.math.numeric.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*

class FixedChunkInputStream <: Reader {
    private let bytes: Array<Byte>
    private let chunkSize: Int64
    private var start: Int64 = 0

    public init(text: String, chunkSize: Int64) {
        unsafe {
            this.bytes = text.rawData()
        }
        this.chunkSize = chunkSize
    }

    public func read(buf: Array<Byte>): Int64 {
        if (start >= bytes.size) {
            return 0
        }
        let remaining = bytes.size - start
        var readSize = chunkSize
        if (readSize > buf.size) {
            readSize = buf.size
        }
        if (readSize > remaining) {
            readSize = remaining
        }
        bytes.copyTo(buf, start, 0, readSize)
        start += readSize
        readSize
    }
}

/// Emits exactly one caller-selected prefix before exposing the remainder.
/// This catches tokens whose semantic state must survive every possible chunk
/// boundary without turning a zero-length read into a false end-of-input.
class SplitPointInputStream <: Reader {
    private let bytes: Array<Byte>
    private let splitPoint: Int64
    private var start: Int64 = 0

    public init(text: String, splitPoint: Int64) {
        unsafe { this.bytes = text.rawData() }
        this.splitPoint = splitPoint
    }

    public init(bytes: Array<Byte>, splitPoint: Int64) {
        this.bytes = bytes
        this.splitPoint = splitPoint
    }

    public func read(buf: Array<Byte>): Int64 {
        if (start >= bytes.size) { return 0 }
        let boundary = if (start < splitPoint) { splitPoint } else { bytes.size }
        var readSize = boundary - start
        if (readSize > buf.size) { readSize = buf.size }
        bytes.copyTo(buf, start, 0, readSize)
        start += readSize
        readSize
    }
}
private class CoverageSemanticIntCodec <: JsonCodec<Int64> {
    public func write(value: Int64, writer: JsonWriter): Unit {
        writer.writeInt64(value)
    }

    public func read(reader: JsonReader): Int64 {
        reader.readInt64()
    }
}

private class CoverageReifiedValue {
    let value: Int64

    init(value: Int64) { this.value = value }
}

private class CoverageReifiedCodec <: GeneratedCodecV1<CoverageReifiedValue> {
    public func write(value: CoverageReifiedValue, writer: JsonWriter): Unit {
        writer.writeInt64(value.value)
    }

    public func read(reader: JsonReader): CoverageReifiedValue {
        let value = reader.readInt64()
        if (value < 0) {
            throw JsonException("Coverage codec rejected the value",
                code: "coverage_value_rejected")
        }
        CoverageReifiedValue(value)
    }

    public func readFast(reader: GeneratedSupportV1Reader): CoverageReifiedValue {
        let value = reader.readRawInt64()
        if (value < 0) {
            throw JsonException("Coverage codec rejected the value",
                code: "coverage_value_rejected")
        }
        CoverageReifiedValue(value)
    }
}

extend CoverageReifiedValue <: GeneratedCodecProviderV1<CoverageReifiedValue> {
    public static func generatedCodecV1(_: GeneratedCodecTokenV1<CoverageReifiedValue>): JsonCodec<CoverageReifiedValue> {
        CoverageReifiedCodec()
    }
}

func isFastCodec<T>(codec: JsonCodec<T>): Bool {
    match (codec) { case _: GeneratedCodecV1<T> => true; case _ => false }
}

@Test
class CrossPackageGeneratedRegressionTest {
    private func bytes(text: String): Array<Byte> {
        unsafe {
            text.rawData()
        }
    }

    private func compactTemporalStatsText(ratios: String): String {
        "{\"createdAt\":\"2024-06-20T14:42:33+08:00\"," +
            "\"totalEvents\":123456789012345678901234567890," +
            "\"averageLatency\":12.375," +
            "\"checkpoints\":[\"2024-06-20T14:42:33+08:00\",\"2024-06-20T15:12:33+08:00\"]," +
            "\"ratios\":" + ratios + "}"
    }

    private func assertTemporalStatsBenchmarkValue(value: TemporalStats): Unit {
        @Expect(value.createdAt, DateTime.parse("2024-06-20T14:42:33+08:00", DateTimeFormat.RFC3339))
        @Expect(value.totalEvents, BigInt.parse("123456789012345678901234567890"))
        @Expect(value.averageLatency, Decimal.parse("12.375"))
        @Expect(value.checkpoints.size, 2)
        @Expect(value.checkpoints[0], DateTime.parse("2024-06-20T14:42:33+08:00", DateTimeFormat.RFC3339))
        @Expect(value.checkpoints[1], DateTime.parse("2024-06-20T15:12:33+08:00", DateTimeFormat.RFC3339))
        @Expect(value.ratios.size, 2)
        @Expect(value.ratios["p50"], Decimal.parse("12.5"))
        @Expect(value.ratios["p99"], Decimal.parse("98.25"))
    }

    @TestCase
    func composedGeneratedObjectContainersRetainSemantics(): Unit {
        let person = samplePerson()
        let values = ArrayList<Person>()
        values.add(person)
        let arrayCodec = JsonCodecs.arrayList(PersonJson)
        let arrayText = YJson.toJson(values, codec: arrayCodec)
        @Expect(YJson.fromJson(arrayText, codec: arrayCodec)[0].address.zipcode, person.address.zipcode)
        let valuesByName = HashMap<String, Person>()
        valuesByName["owner"] = person
        let mapCodec = JsonCodecs.stringMap(PersonJson)
        let mapText = YJson.toJson(valuesByName, codec: mapCodec)
        @Expect(YJson.fromJson(mapText, codec: mapCodec)["owner"].address.street, person.address.street)
    }


    @TestCase
    func concurrentTypedStreamCallsKeepIndependentState(): Unit {
        let text = YJson.toJson(sampleLargeProfileRecords(count: 128))
        let count: Int64 = 16
        let futures = ArrayList<Future<Int64>>()
        for (index in 0..count) {
            futures.add(spawn {
                let chunk = index % 7 + 1
                YJson.fromJson<ArrayList<ProfileRecord>>(
                    FixedChunkInputStream(text, chunk)).size
            })
        }
        for (future in futures) { @Expect(future.get(), 128) }
    }


    @TestCase
    func directFastGeneratedContainersCoverEmptySmallLargeAndDuplicates(): Unit {
        let record = "{\"profile_id\":1,\"alias\":\"fast\",\"level\":3}"
        let arrayCodec = JsonCodecs.array(ProfileRecordJson)
        @Expect(YJson.fromJson("[]", codec: arrayCodec).size, 0)
        let smallArray = YJson.fromJson("[${record}]", codec: arrayCodec)
        @Expect(smallArray.size, 1)
        @Expect(smallArray[0].alias, "fast")
        let largeArrayText = "[${record},${record},${record},${record},${record},${record}]"
        @Expect(YJson.fromJson(largeArrayText, codec: arrayCodec).size, 6)

        let listCodec = JsonCodecs.arrayList(ProfileRecordJson)
        @Expect(YJson.fromJson("[]", codec: listCodec).size, 0)
        let list = YJson.fromJson("[${record},${record}]", codec: listCodec)
        @Expect(list.size, 2)
        @Expect(list[1].id, 1)

        let mapCodec = JsonCodecs.stringMap(ProfileRecordJson)
        @Expect(YJson.fromJson("{}", codec: mapCodec).size, 0)
        let map = YJson.fromJson(
            "{\"first\":${record},\"second\":${record}}", codec: mapCodec)
        @Expect(map.size, 2)
        @Expect(map["second"].level, 3)
        let duplicateError = @AssertThrows[JsonException](YJson.fromJson(
            "{\"first\":${record},\"first\":${record}}", codec: mapCodec))
        @Expect(duplicateError.code, "duplicate_key")

        let directArrayReader = GeneratedSupportV1.newFastReader("[${record}]")
        let directArray = GeneratedSupportV1.readWith(arrayCodec, directArrayReader)
        directArrayReader.expectEnd()
        @Expect(directArray.size, 1)
        let capacityText = StringBuilder("[")
        for (index in 0..96) {
            if (index > 0) { capacityText.append(",") }
            capacityText.append(record)
        }
        capacityText.append("]")
        let directCapacityArrayReader = GeneratedSupportV1.newFastReader(capacityText.toString())
        let directCapacityArray = GeneratedSupportV1.readWith(
            arrayCodec, directCapacityArrayReader)
        directCapacityArrayReader.expectEnd()
        @Expect(directCapacityArray.size, 96)
        let directCapacityListReader = GeneratedSupportV1.newFastReader(capacityText.toString())
        let directCapacityList = GeneratedSupportV1.readWith(
            listCodec, directCapacityListReader)
        directCapacityListReader.expectEnd()
        @Expect(directCapacityList.size, 96)
        let directLargeArrayReader = GeneratedSupportV1.newFastReader(largeArrayText)
        @Expect(GeneratedSupportV1.readWith(
            arrayCodec, directLargeArrayReader).size, 6)
        directLargeArrayReader.expectEnd()
        let directListReader = GeneratedSupportV1.newFastReader("[${record},${record}]")
        let directList = GeneratedSupportV1.readWith(listCodec, directListReader)
        directListReader.expectEnd()
        @Expect(directList.size, 2)
        let directMapReader = GeneratedSupportV1.newFastReader(
            "{\"first\":${record},\"second\":${record}}")
        let directMap = GeneratedSupportV1.readWith(mapCodec, directMapReader)
        directMapReader.expectEnd()
        @Expect(directMap.size, 2)
        let directDuplicateReader = GeneratedSupportV1.newFastReader(
            "{\"first\":${record},\"first\":${record}}")
        let directDuplicateError = @AssertThrows[JsonException](
            GeneratedSupportV1.readWith(mapCodec, directDuplicateReader))
        @Expect(directDuplicateError.code, "duplicate_key")

        let fallbackArrayCodec = JsonCodecs.array(CoverageSemanticIntCodec())
        let fallbackArrayReader = GeneratedSupportV1.newFastReader("[7,8]")
        let fallbackArray = GeneratedSupportV1.readWith(
            fallbackArrayCodec, fallbackArrayReader)
        fallbackArrayReader.expectEnd()
        @Expect(fallbackArray[1], 8)
        let fallbackListCodec = JsonCodecs.arrayList(CoverageSemanticIntCodec())
        let fallbackListReader = GeneratedSupportV1.newFastReader("[9,10]")
        let fallbackList = GeneratedSupportV1.readWith(
            fallbackListCodec, fallbackListReader)
        fallbackListReader.expectEnd()
        @Expect(fallbackList[1], 10)
        let fallbackMapCodec = JsonCodecs.stringMap(CoverageSemanticIntCodec())
        let fallbackMapReader = GeneratedSupportV1.newFastReader("{\"a\":11,\"b\":12}")
        let fallbackMap = GeneratedSupportV1.readWith(
            fallbackMapCodec, fallbackMapReader)
        fallbackMapReader.expectEnd()
        @Expect(fallbackMap["b"], 12)

        let directReader = GeneratedSupportV1.newFastReader(record)
        let direct = GeneratedSupportV1.readWith(ProfileRecordJson, directReader)
        directReader.expectEnd()
        @Expect(direct.id, 1)

        let generated = ProfileRecordJson
        let generatedFast = match (generated) {
            case fast: GeneratedCodecV1<ProfileRecord> => fast
            case _ => throw JsonException("generated codec lost fast contract")
        }
        let cachedReader = GeneratedSupportV1.newFastReader(record)
        let cached = GeneratedSupportV1.readWithCached(
            Some(generatedFast), generated, cachedReader)
        cachedReader.expectEnd()
        @Expect(cached.alias, "fast")

        let fallbackCodec = CoverageReifiedCodec()
        let fallbackFast: GeneratedCodecV1<CoverageReifiedValue> = fallbackCodec
        let fallbackReader = GeneratedSupportV1.newFastReader("17")
        @Expect(GeneratedSupportV1.readWithCached(
            Some(fallbackFast), fallbackCodec, fallbackReader).value, 17)
        fallbackReader.expectEnd()

        let cursorCodec = JsonCodecs.arrayList(JsonCodecs.int64)
        let cursorReader = GeneratedSupportV1.newFastReader("[4,5]")
        let cursorDecoded = GeneratedSupportV1.readWithCached(
            None<GeneratedCodecV1<ArrayList<Int64>>>, cursorCodec, cursorReader)
        cursorReader.expectEnd()
        @Expect(cursorDecoded.size, 2)
        let semanticReader = GeneratedSupportV1.newFastReader("19")
        @Expect(GeneratedSupportV1.readWithCached(
            None<GeneratedCodecV1<Int64>>, CoverageSemanticIntCodec(), semanticReader), 19)
        semanticReader.expectEnd()
    }


    @TestCase
    func generatedRecursiveContainersUseTheSameStreamSemantics(): Unit {
        let text = "[{\"team\":[{\"profile_id\":7,\"alias\":\"中🙂\",\"level\":3}]}]"
        let expected = YJson.fromJson<ArrayList<HashMap<String, ArrayList<ProfileRecord>>>>(text)
        @Expect(expected.size, 1)
        assertProfileRecord(expected[0]["team"][0], 7, "中🙂", 3, "generated string")

        for (split in 1..text.size) {
            let actual = YJson.fromJson<ArrayList<HashMap<String, ArrayList<ProfileRecord>>>>(
                SplitPointInputStream(text, split))
            assertProfileRecord(actual[0]["team"][0], 7, "中🙂", 3,
                "generated split ${split}")
        }
        @Expect(YJson.toJson(expected), text)
    }

    @TestCase
    func temporalStatsCompactRatiosAndFallbackKeysKeepSemantics(): Unit {
        let compact = YJson.fromJson(compactTemporalStatsText("{\"p50\":12.5,\"p99\":98.25}"), codec: TemporalStatsJson)
        @Expect(compact.checkpoints.size, 2)
        @Expect(compact.ratios["p50"], Decimal.parse("12.5"))
        @Expect(compact.ratios["p99"], Decimal.parse("98.25"))

        let escapedKey = YJson.fromJson(compactTemporalStatsText("{\"p\\u00350\":12.5,\"p99\":98.25}"), codec: TemporalStatsJson)
        @Expect(escapedKey.ratios["p50"], Decimal.parse("12.5"))
        @Expect(escapedKey.ratios["p99"], Decimal.parse("98.25"))
    }

    @TestCase
    func temporalStatsOrderedFieldHelpersFallbackForUncachedValues(): Unit {
        let value = YJson.fromJson("{\"createdAt\":\"\\u0032024-06-20T14:42:33+08:00\"," +
                "\"totalEvents\":-42," +
                "\"averageLatency\":12.50," +
                "\"checkpoints\":[\"2024-06-20T14:42:33+08:00\",\"2024-06-20T15:12:33+08:00\"]," +
                "\"ratios\":{\"p50\":12.5,\"p99\":98.25}}", codec: TemporalStatsJson)
        @Expect(value.createdAt, DateTime.parse("2024-06-20T14:42:33+08:00", DateTimeFormat.RFC3339))
        @Expect(value.totalEvents, BigInt.parse("-42"))
        @Expect(value.averageLatency, Decimal.parse("12.50"))
        @Expect(value.averageLatency.toString(), "12.50")
    }

    @TestCase
    func temporalStatsCommonPayloadVariantsCreateFreshContainers(): Unit {
        let p50FirstText = compactTemporalStatsText("{\"p50\":12.5,\"p99\":98.25}")
        let p50First = YJson.fromJson(p50FirstText, codec: TemporalStatsJson)
        assertTemporalStatsBenchmarkValue(p50First)

        p50First.checkpoints.add(DateTime.parse("2024-06-20T16:12:33+08:00", DateTimeFormat.RFC3339))
        p50First.ratios.add("p01", Decimal.parse("0.001"))
        let p50FirstAgain = YJson.fromJson(p50FirstText, codec: TemporalStatsJson)
        assertTemporalStatsBenchmarkValue(p50FirstAgain)

        let p50Bytes = YJson.fromJson(bytes(p50FirstText), codec: TemporalStatsJson)
        assertTemporalStatsBenchmarkValue(p50Bytes)

        let p99First = YJson.fromJson(compactTemporalStatsText("{\"p99\":98.25,\"p50\":12.5}"), codec: TemporalStatsJson)
        assertTemporalStatsBenchmarkValue(p99First)

        let whitespaceFallback = YJson.fromJson(" " + p50FirstText, codec: TemporalStatsJson)
        assertTemporalStatsBenchmarkValue(whitespaceFallback)
    }
}
