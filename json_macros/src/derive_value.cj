macro package oros_json_macros

import std.ast.*
import std.collection.{ArrayList, HashSet}

private struct MappingField {
    MappingField(let name: String, let typeName: String, let decoded: String, let encoded: String) {}
}

private func signedReader(typeName: String): String {
    "let n = v.toInt64Exact(); " +
        "if (n < Int64(${typeName}.Min) || n > Int64(${typeName}.Max)) { " +
        "throw OverflowException(\"value does not fit ${typeName}\") }; ${typeName}(n)"
}

private func unsignedReader(typeName: String): String {
    "let n = v.toUInt64Exact(); " +
        "if (n > UInt64(${typeName}.Max)) { throw OverflowException(\"value does not fit ${typeName}\") }; ${typeName}(n)"
}

private func exactTextEncoder(): String {
    "Value.Number(ExactNumber(v.toString()))"
}

private func mappingField(name: String, typeName: String): MappingField {
    let (decoded, encoded) = match (typeName) {
        case "Int8" | "Int16" | "Int32" => (signedReader(typeName), "Value.Integer(Int64(v))")
        case "Int64" => ("v.toInt64Exact()", "Value.Integer(v)")
        case "UInt8" | "UInt16" | "UInt32" => (unsignedReader(typeName), "Value.Integer(Int64(v))")
        case "UInt64" => ("v.toUInt64Exact()", "if (v <= UInt64(Int64.Max)) { Value.Integer(Int64(v)) } " +
            "else { ${exactTextEncoder()} }")
        case "BigInt" | "std.math.numeric.BigInt" => ("v.toBigIntExact(limits: limits)", exactTextEncoder())
        case "Decimal" | "std.math.numeric.Decimal" => ("v.toDecimalExact(limits: limits)", exactTextEncoder())
        case "ExactNumber" | "oros.serialization.ExactNumber" =>
            ("match (v) { case Value.Integer(i) => ExactNumber(i.toString(), limits: limits); " +
                "case _ => v.asNumber() }", "Value.Number(v)")
        case "Float32" | "Float64" =>
            let format = if (typeName == "Float32") { ".9g" } else { ".17g" }
            let decoded = if (typeName == "Float32") {
                "match (v) { case Value.Integer(i) => Float32(i); case _ => v.asNumber().toFloat32() }"
            } else { "v.toFloat64()" }
            (decoded,
             "if (v.isInf() || v.isNaN()) { throw OverflowException(\"non-finite ${typeName}\") }; " +
                "Value.Number(ExactNumber(v.format(\"${format}\")))")
        case "Bool" => ("v.asBoolean()", "Value.Boolean(v)")
        case "String" => ("v.asText()", "Value.Text(v)")
        case "Value" | "oros.serialization.Value" => ("v", "v")
        case _ => throw Exception("@DeriveValue requires an explicit Field adapter for `${name}: ${typeName}`")
    }
    MappingField(name, typeName, decoded, encoded)
}

private func renderValueMapping(declaration: Decl, name: String, body: Body, adapters: Tokens): Tokens {
    let publicType = hasModifier(declaration, TokenKind.PUBLIC)
    let fields = ArrayList<MappingField>()
    let namedParameters = HashSet<String>()
    let arguments = adapters.toString().trimAscii()
    let usingAdapters = arguments.size != 0
    let adapted = if (usingAdapters) { CallExpr(cangjieLex("adapt(${arguments})")).arguments }
        else { ArrayList<Argument>() }
    for (member in body.decls) {
        if (let field: VarDecl <- member) {
            if (hasModifier(field, TokenKind.STATIC) || !hasModifier(field, TokenKind.PUBLIC)) { continue }
            let fieldType = field.declType.toTokens().toString().trimAscii()
            fields.add(if (usingAdapters) { MappingField(field.identifier.value, fieldType, "", "") }
                else { mappingField(field.identifier.value, fieldType) })
        }
        if (let primary: PrimaryCtorDecl <- member) {
            for (param in primary.funcParams) {
                if (param.not.kind == TokenKind.NOT) { namedParameters.add(param.identifier.value) }
                if (!param.isMemberParam() || !hasModifier(param, TokenKind.PUBLIC)) { continue }
                let paramType = param.paramType.toTokens().toString().trimAscii()
                let paramName = param.identifier.value
                fields.add(if (usingAdapters) { MappingField(paramName, paramType, "", "") }
                    else { mappingField(paramName, paramType) })
            }
        }
    }
    if (usingAdapters && fields.size != adapted.size) {
        throw Exception("@DeriveValue requires one Field adapter per public instance field")
    }
    let visibility = if (publicType) { "public " } else { "" }
    let source = StringBuilder()
    source.append("${visibility}class ${name}ValueMapping <: ValueMapping<${name}> {\n")
    for (index in 0..fields.size) {
        source.append("    private let __adapter${index}: Field<${fields[index].typeName}>\n")
    }
    source.append("    public init(limits!: Limits = Limits()) {\n")
    if (usingAdapters) {
        for (index in 0..adapted.size) {
            let adapter = adapted[index].expr.toTokens().toString().trimAscii()
            source.append("        __adapter${index} = ${adapter}\n")
        }
    }
    else {
        for (index in 0..fields.size) {
            let f = fields[index]
            source.append("        __adapter${index} = Field<${f.typeName}>(\"${f.name}\", " +
                "{ v => ${f.decoded} }, { v => ${f.encoded} })\n")
        }
    }
    source.append("    }\n    public func fromValue(value: Value): ${name} {\n")
    source.append("        let fields = value.asObject()\n        ${name}(")
    let positional = ArrayList<String>()
    let named = ArrayList<String>()
    for (index in 0..fields.size) {
        let argument = "__adapter${index}.read(fields)"
        let fieldName = fields[index].name
        if (namedParameters.contains(fieldName)) {
            named.add("${fieldName}: ${argument}")
        } else {
            positional.add(argument)
        }
    }
    positional.add(all: named)
    source.append(joinStrings(positional, ", "))
    source.append(")\n    }\n    public func toValue(value: ${name}): Value {\n" +
        "        let fields = Map()\n")
    for (index in 0..fields.size) {
        source.append("        __adapter${index}.write(fields, value.${fields[index].name})\n")
    }
    source.append("        Value.Record(fields)\n    }\n}\n")
    cangjieLex(source.toString())
}

/// Generate `<Type>ValueMapping` for public instance fields in declaration order.
/// The model supplies a constructor in that order; optional ordered `Field<T>`
/// adapters select wire names, defaults and non-scalar policies without JSON.
/// Automatic Float32/Float64 encoding uses the public std.convert Formattable
/// extension to keep enough digits for a round trip at the selected width.
public macro DeriveValue(input: Tokens): Tokens { deriveValue(Tokens(), input) }

public macro DeriveValue(adapters: Tokens, input: Tokens): Tokens { deriveValue(adapters, input) }

private func deriveValue(adapters: Tokens, input: Tokens): Tokens {
    let declaration = parseDecl(input)
    let generated = match (declaration) {
        case model: ClassDecl => renderValueMapping(model, model.identifier.value, model.body, adapters)
        case model: StructDecl => renderValueMapping(model, model.identifier.value, model.body, adapters)
        case _ => throw Exception("@DeriveValue requires a class or struct")
    }
    input + Token(TokenKind.NL).toTokens() + generated
}
