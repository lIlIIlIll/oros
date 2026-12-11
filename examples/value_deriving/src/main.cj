package oros_value_deriving_consumer

import oros.serialization.{ExactNumber, Field, LimitError, Limits, Map, TypeError, Value, ValueMapping}
import oros_json_macros.DeriveValue
import std.convert.Formattable
import std.math.numeric.{BigInt, Decimal}

@DeriveValue
struct Sample {
    public let small: Int8
    public let wide: UInt64
    public let big: BigInt
    public let precise: Decimal
    public let token: ExactNumber
    public let rounded: Float32

    public init(small: Int8, wide: UInt64, big: BigInt, precise: Decimal, token: ExactNumber, rounded: Float32) {
        this.small = small; this.wide = wide; this.big = big; this.precise = precise
        this.token = token; this.rounded = rounded
    }
}

@DeriveValue[Field<String>("wire-name", { v => v.asText() }, { v => Value.Text(v) }, defaultValue: Some({ => "fallback" }))]
class Named {
    public let label: String
    public init(label: String) { this.label = label }
}

@DeriveValue
class Primary {
    public Primary(public let amount!: Int64) {}
}

@DeriveValue[Field<String>("wire-name", { v => v.asText() }, { v => Value.Text(v) })]
class AdaptedPrimary {
    public AdaptedPrimary(public let label: String) {}
}

@DeriveValue
class Mixed {
    public Mixed(count!: Int64, public let label!: String) { this.count = count }
    public let count: Int64
}

private func literal(text: String): Value { Value.Number(ExactNumber(text)) }

private func require(ok: Bool, detail: String): Unit {
    if (!ok) { throw Exception(detail) }
}

main(): Unit {
    let fields = Map()
    fields.put("small", literal("127.0"))
    fields.put("wide", literal("18446744073709551615.0"))
    fields.put("big", literal("9007199254740993e1"))
    fields.put("precise", literal("0.00000000000000000000001"))
    fields.put("token", literal("1.00E+005"))
    fields.put("rounded", literal("1.250000000001"))
    let input = Value.Record(fields)
    let mapping = SampleValueMapping()
    let sample = mapping.fromValue(input)
    require(sample.small == 127 && sample.wide == UInt64.Max && sample.big == BigInt(90071992547409930) &&
        sample.precise == Decimal(BigInt(1), 23) && sample.token.numberText == "1.00E+005" && sample.rounded == 1.25,
        "generated fields must select their own conversion")
    require(mapping.toValue(sample).asObject().get("token").getOrThrow().asNumber().numberText == "1.00E+005",
        "an ExactNumber field does not normalize its token")
    let boundary = Sample(sample.small, sample.wide, sample.big, sample.precise, sample.token, 0.0123456789)
    require(mapping.fromValue(mapping.toValue(boundary)).rounded == boundary.rounded,
        "float encoding must not round again to six decimal places")
    var encodeNonFinite = false
    try {
        let _ = mapping.toValue(Sample(sample.small, sample.wide, sample.big, sample.precise, sample.token, Float32.NaN))
    } catch (_: OverflowException) { encodeNonFinite = true }
    require(encodeNonFinite, "float encoding rejects non-finite fields")
    for (token in ["128.0", "-129"]) {
        fields.put("small", literal(token))
        var rejected = false
        try { let _ = mapping.fromValue(input) } catch (_: OverflowException) { rejected = true }
        require(rejected, "narrow integer overflow: ${token}")
    }
    fields.put("small", literal("1.5"))
    var fraction = false
    try { let _ = mapping.fromValue(input) } catch (_: TypeError) { fraction = true }
    require(fraction, "integral field must reject a fraction")
    fields.put("small", literal("1.0"))
    fields.put("rounded", literal("1.000000059604644775390625"))
    require(mapping.fromValue(input).rounded.toBits() == 0x3f800000u32, "Float32 midpoint ties to even")
    fields.put("rounded", literal("1.0000000596046447753906251"))
    require(mapping.fromValue(input).rounded.toBits() == 0x3f800001u32, "do not round to binary64 before binary32")
    fields.put("rounded", literal("1e100"))
    var floatOverflow = false
    try { let _ = mapping.fromValue(input) } catch (_: OverflowException) { floatOverflow = true }
    require(floatOverflow, "finite Float64 must still fit the selected Float32")
    fields.put("rounded", literal("1e0"))
    var budget = false
    try { let _ = SampleValueMapping(limits: Limits(maxNumericConversionDigits: 8)).fromValue(input) }
    catch (error: LimitError) { budget = error.limit == "numeric-conversion" }
    require(budget, "generated BigInt field must use the mapping budget")
    let named = NamedValueMapping()
    let namedFields = Map()
    require(named.fromValue(Value.Record(namedFields)).label == "fallback", "explicit default for missing wire name")
    namedFields.put("wire-name", Value.Null)
    var presentNull = false
    try { let _ = named.fromValue(Value.Record(namedFields)) } catch (_: TypeError) { presentNull = true }
    require(presentNull && named.toValue(Named("x")).asObject().get("wire-name").getOrThrow().asText() == "x",
        "explicit wire strategy handles presence and encode symmetrically")
    let primary = PrimaryValueMapping()
    let adapted = AdaptedPrimaryValueMapping()
    let primaryFields = Map()
    primaryFields.put("amount", Value.Integer(42))
    require(primary.fromValue(Value.Record(primaryFields)).amount == 42 &&
        primary.toValue(Primary(amount: 43)).asObject().get("amount").getOrThrow().asInteger() == 43,
        "a named public primary-constructor field participates in both directions")
    let adaptedFields = Map()
    adaptedFields.put("wire-name", Value.Text("read"))
    require(adapted.fromValue(Value.Record(adaptedFields)).label == "read" &&
        adapted.toValue(AdaptedPrimary("write")).asObject().get("wire-name").getOrThrow().asText() == "write",
        "a primary-constructor field honors its explicit adapter")
    let mixedMapping = MixedValueMapping()
    let mixedFields = Map()
    mixedFields.put("count", Value.Integer(17))
    mixedFields.put("label", Value.Text("decoded"))
    let mixed = mixedMapping.fromValue(Value.Record(mixedFields))
    let mixedEncoded = mixedMapping.toValue(Mixed(count: 23, label: "encoded")).asObject()
    require(mixed.count == 17 && mixed.label == "decoded" &&
        mixedEncoded.get("count").getOrThrow().asInteger() == 23 &&
        mixedEncoded.get("label").getOrThrow().asText() == "encoded",
        "named constructor and member parameters both receive their labels")
    println("PASS value-deriving")
}
