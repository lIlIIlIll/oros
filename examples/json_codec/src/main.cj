/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_codec_consumer

import std.collection.*
import oros.json.*
import oros_json_macros.*
import oros_json_macros.Json as JsonLiteral

private func require(condition: Bool, message: String): Unit {
    if (!condition) { throw Exception(message) }
}

private func requireJsonError(expectedCode: String, action: () -> Unit): Unit {
    try {
        action()
        throw Exception("expected JsonException with code ${expectedCode}")
    } catch (error: JsonException) {
        require(error.code == expectedCode, "expected ${expectedCode}, got ${error.code}")
    }
}

@JsonCodec
class ExternalUser {
    public let id: Int64
    public let name: String

    public init(id: Int64, name: String) {
        this.id = id
        this.name = name
    }
}

@JsonCodec
enum ExternalEvent {
    Ready | Renamed(String, Int64)
}

@JsonCodec
@JsonSubtype["dog", ExternalDog]
@JsonSubtype["cat", ExternalCat]
@JsonPolymorphic[discriminator: "kind"]
open class ExternalAnimal {
    public let id: Int64

    public init(id: Int64) {
        this.id = id
    }
}

@JsonCodec
class ExternalDog <: ExternalAnimal {
    public let bark: String

    public init(id: Int64, bark: String) {
        super(id)
        this.bark = bark
    }
}

@JsonCodec
class ExternalCat <: ExternalAnimal {
    public let lives: Int64

    public init(id: Int64, lives: Int64) {
        super(id)
        this.lives = lives
    }
}

main(): Unit {
    let literal = @JsonLiteral({
        "a": 1,
        "b": "2",
        "nested": [true, null, -3, 1.5],
    })
    let literalObject = literal.asObject()
    require(literalObject.get("a").getOrThrow().asInt64() == 1,
        "@Json integer field was not converted")
    require(literalObject.get("b").getOrThrow().asString() == "2",
        "@Json string field was not converted")
    require(literalObject.get("nested").getOrThrow().asArray().size() == 4,
        "@Json nested array was not converted")
    require(literalObject.get("nested").getOrThrow().asArray()[2].asInt64() == -3,
        "@Json negative number was not converted")
    require(literal.toJson() == "{\"a\":1,\"b\":\"2\",\"nested\":[true,null,-3,1.5]}",
        "@Json tree serialization was not stable")
    let exponentWithPlus = JsonNode.number("1E+1000")
    let exact = @JsonLiteral([18446744073709551616, -9223372036854775809, 0.0100, 1E1000, $(exponentWithPlus)])
    let requiredText = ["18446744073709551616", "-9223372036854775809", "0.0100", "1E1000", "1E+1000"]
    for (i in 0..requiredText.size) {
        require(exact.asArray()[i].asNumberText() == requiredText[i], "@Json preserves exact number ${i}")
    }
    GeneratedSupportV1.requireProtocolVersion(1)
    requireJsonError("generated_protocol_mismatch", { => GeneratedSupportV1.requireProtocolVersion(2) })

    let dynamicKey = "user"
    let interpolated = @JsonLiteral({
        $(dynamicKey): $(ExternalUser(8, "Bob")),
    })
    require(interpolated.asObject().get("user").getOrThrow().asObject()
        .get("name").getOrThrow().asString() == "Bob",
        "@Json interpolation was not converted")
    let literalFlag = @JsonLiteral({"enabled": true})
    require(literalFlag.asObject().get("enabled").getOrThrow().asBool(),
        "@Json boolean literal was not converted")

    let sameKey = "same"
    let overwritten = @JsonLiteral({
        $(sameKey): 1,
        $(sameKey): 2,
    })
    require(overwritten.asObject().get("same").getOrThrow().asInt64() == 2,
        "@Json dynamic key did not use LastWins")


    let userJson = Json.toJson(ExternalUser(7, "Alice"))
    let user = Json.fromJson<ExternalUser>(userJson)
    require(userJson == "{\"id\":7,\"name\":\"Alice\"}", "unexpected user JSON")
    require(user.id == 7 && user.name == "Alice", "user roundtrip failed")

    let users = ArrayList<ExternalUser>([ExternalUser(8, "Bob"), ExternalUser(9, "Lin")])
    let usersJson = Json.toJson(users)
    let nested = Json.fromJson<ArrayList<HashMap<String, ArrayList<ExternalUser>>>>(
        "[{\"team\":${usersJson}}]")
    let nestedUsers = nested[0].get("team")
    require(nestedUsers.isSome(), "recursive generated container key missing")
    require(nestedUsers.getOrThrow()[1].name == "Lin",
        "recursive generated container roundtrip failed")

    let fastUser = Json.fromJson(userJson, codec: ExternalUserJson)
    let fastUserBytes = Json.fromJson(unsafe { userJson.rawData() }, codec: ExternalUserJson)
    require(fastUser.id == 7 && fastUser.name == "Alice", "fast string decode failed")
    require(fastUserBytes.id == 7 && fastUserBytes.name == "Alice", "fast bytes decode failed")
    requireJsonError("unknown_field", { =>
        let _ = Json.fromJson(
            "{\"id\":7,\"name\":\"Alice\",\"extra\":true}",
            codec: ExternalUserJson,
            options: JsonReadOptions(unknownFieldPolicy: JsonUnknownFieldPolicy.Reject)
        )
    })

    let eventJson = Json.toJson(ExternalEvent.Renamed("Alice", 8))
    match (Json.fromJson<ExternalEvent>(eventJson)) {
        case ExternalEvent.Renamed(name, revision) =>
            require(name == "Alice" && revision == 8, "associated enum roundtrip failed")
        case _ => throw Exception("associated enum constructor was not preserved")
    }

    let animal: ExternalAnimal = ExternalDog(41, "loud")
    let animalJson = Json.toJson(animal)
    require(animalJson == "{\"kind\":\"dog\",\"id\":41,\"bark\":\"loud\"}", "unexpected polymorphic JSON")
    match (Json.fromJson<ExternalAnimal>(animalJson)) {
        case dog: ExternalDog =>
            require(dog.id == 41 && dog.bark == "loud", "base-typed subtype data was not preserved")
        case _ => throw Exception("base-typed runtime subtype was not preserved")
    }
    match (Json.fromJson<ExternalAnimal>(animalJson, options: JsonReadOptions(maxDepth: 1))) {
        case dog: ExternalDog =>
            require(dog.id == 41 && dog.bark == "loud", "scalar subtype fields consumed container depth")
        case _ => throw Exception("maxDepth=1 polymorphic subtype was not preserved")
    }

    let directDogJson = Json.toJson(ExternalDog(42, "direct"))
    require(directDogJson == "{\"id\":42,\"bark\":\"direct\"}",
        "concrete subtype did not include inherited fields")
    let directDog = Json.fromJson<ExternalDog>(directDogJson)
    require(directDog.id == 42 && directDog.bark == "direct", "concrete subtype direct API failed")

    requireJsonError("missing_discriminator", { =>
        let _ = Json.fromJson<ExternalAnimal>("{\"bark\":\"loud\"}")
    })
    requireJsonError("unknown_discriminator", { =>
        let _ = Json.fromJson<ExternalAnimal>("{\"kind\":\"bird\"}")
    })
    requireJsonError("buffered_value_too_large", { =>
        let _ = Json.fromJson<ExternalAnimal>(
            "{\"kind\":\"dog\",\"bark\":\"too large\"}",
            options: JsonReadOptions(maxBufferedValueBytes: 8)
        )
    })

    println("codec integration checks passed")
}
