/* Adapted for Oros from yjson_macros 78c7e32bc70fcf5975e7b8f704c669e655bb2e4b.
 * Apache-2.0: see third_party/yjson_macros/LICENSE in the source distribution. */
macro package oros_json_macros

import std.ast.*
import std.collection.*

internal func appendObjectProviders(sb: StringBuilder, model: ObjectCodecModel): Unit {
    let decl = model.declaration
    let name = model.name
    let generics = model.genericNames
    let genericText = model.genericText
    let targetType = model.targetType
    let constraints = model.constraints
    let codecName = model.codecName
    let declaredSuperTypes = model.declaredSuperTypes
    let isClass = model.isClass
    let staticCompact = model.staticCompact
    let visibility = if (hasModifier(decl, TokenKind.PUBLIC)) { "public " } else { "" }
    let canProvideCodec = !hasModifier(decl, TokenKind.OPEN) &&
        !hasModifier(decl, TokenKind.ABSTRACT)
    let hasSuperType = !declaredSuperTypes.isEmpty()
    let canProvideCompact = staticCompact && !hasSuperType
    let exposedCodecType = if (staticCompact && !hasSuperType) {
        "GeneratedCompactCursorWriteCodecV1<${targetType}>"
    } else {
        "JsonCodec<${targetType}>"
    }
    let completeCodecName = "__YJsonCompleteCodec_${name}"
    if (canProvideCodec && hasSuperType) {
        appendLine(sb, 0, "private class ${completeCodecName}${genericText} <: JsonCodec<${targetType}>${constraints} {")
        appendLine(sb, 1, "private let own: GeneratedObjectCodecV1<${targetType}>")
        appendLine(sb, 1, "init(own: GeneratedObjectCodecV1<${targetType}>) { this.own = own }")
        appendLine(sb, 1, "public func write(value: ${targetType}, writer: JsonWriter): Unit {")
        appendLine(sb, 2, "let context = GeneratedSupportV1.writeState(writer)")
        appendLine(sb, 2, "context.enterObject(value)")
        appendLine(sb, 2, "try {")
        appendLine(sb, 3, "writer.startObject()")
        // std.ast exposes only supertype spellings, so composition goes through
        // the typed inherited-field protocol: interface supertypes write
        // nothing, a real base class writes its own ancestor chain, and an
        // unannotated base class is rejected instead of losing fields.
        for (superType in declaredSuperTypes) {
            appendLine(sb, 3, "GeneratedSupportV1.writeInheritedObjectFields<${superType}>(value, writer)")
        }
        appendLine(sb, 3, "own.writeObjectFields(value, writer)")
        appendLine(sb, 3, "writer.endObject()")
        appendLine(sb, 2, "} finally { context.leaveObject() }")
        appendLine(sb, 1, "}")
        appendLine(sb, 1, "public func read(reader: JsonReader): ${targetType} {")
        for (superType in declaredSuperTypes) {
            appendLine(sb, 2, "GeneratedSupportV1.requireInheritedObjectFields<${superType}>()")
        }
        appendLine(sb, 2, "own.read(reader)")
        appendLine(sb, 1, "}")
        appendLine(sb, 0, "}")
    }
    if (generics.isEmpty()) {
        appendLine(sb, 0, "private let __yJsonConcrete_${name} = ${codecName}()")
        if (canProvideCodec && hasSuperType) {
            appendLine(sb, 0, "${visibility}let ${name}Json: JsonCodec<${name}> = ${completeCodecName}(__yJsonConcrete_${name})")
        } else {
            appendLine(sb, 0, "${visibility}let ${name}Json: ${exposedCodecType} = __yJsonConcrete_${name}")
        }
        if (canProvideCodec) {
            let compactProvider = if (canProvideCompact) {
                " & GeneratedCompactCodecProviderV1<${name}>"
            } else { "" }
            appendLine(sb, 0, "extend ${name} <: GeneratedCodecProviderV1<${name}> & GeneratedObjectCodecProviderV1<${name}>${compactProvider} {")
            appendLine(sb, 1, "public static func generatedCodecV1(_: GeneratedCodecTokenV1<${name}>): JsonCodec<${name}> { GeneratedSupportV1.requireProtocolVersion(1); ${name}Json }")
            appendLine(sb, 1, "public static func generatedObjectCodecV1(_: GeneratedCodecTokenV1<${name}>): GeneratedObjectCodecV1<${name}> { GeneratedSupportV1.requireProtocolVersion(1); __yJsonConcrete_${name} }")
            if (canProvideCompact) {
                appendLine(sb, 1, "public static func generatedCompactRawV1(value: ${name}, writer: JsonDirectWriter): Unit { GeneratedSupportV1.enterGeneratedEntry(); __yJsonConcrete_${name}.writeCompactRawWithWriter(value, writer) }")
            }
            appendLine(sb, 0, "}")
            if (canProvideCompact) {
                appendLine(sb, 0, "extend YJson {")
                appendLine(sb, 1, "public static func toJson(value: ${name}, codec!: GeneratedCompactCursorWriteCodecV1<${name}>, options!: JsonWriteOptions = JsonWriteOptions.defaults): String {")
                appendLine(sb, 2, "GeneratedSupportV1.enterGeneratedEntry()")
                appendLine(sb, 2, "let writer = YJson.acquireGeneratedCompactStringWriter(options)")
                appendLine(sb, 2, "try {")
                appendLine(sb, 3, "if (codec.supportsCompactRaw() && writer.tryBeginGeneratedCompactRawValue()) {")
                appendLine(sb, 4, "codec.writeCompactRawWithWriter(value, writer)")
                appendLine(sb, 4, "return writer.finishGeneratedCompactString()")
                appendLine(sb, 3, "}")
                appendLine(sb, 3, "codec.write(value, writer)")
                appendLine(sb, 3, "writer.finishString()")
                appendLine(sb, 2, "} finally { YJson.releaseGeneratedCompactStringWriter(writer) }")
                appendLine(sb, 1, "}")
                appendLine(sb, 1, "public static func fromJson(text: String, codec!: GeneratedCompactCursorWriteCodecV1<${name}>, options!: JsonReadOptions = JsonReadOptions.defaults): ${name} {")
                appendLine(sb, 2, "GeneratedSupportV1.enterGeneratedEntry()")
                appendLine(sb, 2, "if (GeneratedSupportV1.usesDefaultFastReadOptions(options)) {")
                appendLine(sb, 3, "let reader = GeneratedSupportV1.newValidatedFastReader(text)")
                appendLine(sb, 3, "let result = codec.readFast(reader)")
                appendLine(sb, 3, "reader.expectEnd()")
                appendLine(sb, 3, "return result")
                appendLine(sb, 2, "}")
                appendLine(sb, 2, "let reader = GeneratedSupportV1.newSemanticReader(text, options)")
                appendLine(sb, 2, "let result = codec.read(reader)")
                appendLine(sb, 2, "GeneratedSupportV1.finishReader(reader)")
                appendLine(sb, 2, "result")
                appendLine(sb, 1, "}")
                appendLine(sb, 0, "}")
            }
        } else {
            appendLine(sb, 0, "extend ${name} <: GeneratedObjectCodecProviderV1<${name}> {")
            appendLine(sb, 1, "public static func generatedObjectCodecV1(_: GeneratedCodecTokenV1<${name}>): GeneratedObjectCodecV1<${name}> { GeneratedSupportV1.requireProtocolVersion(1); __yJsonConcrete_${name} }")
            appendLine(sb, 0, "}")
        }
        if (isClass) {
            appendInheritedFieldsProvider(sb, model.declaredSuperTypes, model.targetType, model.genericText, model.constraints)
            appendInheritedDecodeProvider(sb, codecName, targetType, genericText, constraints)
        }
        return
    }

    if (canProvideCodec && hasSuperType) {
        appendLine(sb, 0, "${visibility}func ${name}Json${genericText}(): JsonCodec<${targetType}>${constraints} { let own = ${codecName}${genericText}(); ${completeCodecName}${genericText}(own) }")
    } else {
        appendLine(sb, 0, "${visibility}func ${name}Json${genericText}(): ${exposedCodecType}${constraints} { ${codecName}${genericText}() }")
    }
    if (canProvideCodec) {
        let compactProvider = if (canProvideCompact) {
            " & GeneratedCompactCodecProviderV1<${targetType}>"
        } else { "" }
        appendLine(sb, 0, "extend${genericText} ${targetType} <: GeneratedCodecProviderV1<${targetType}> & GeneratedObjectCodecProviderV1<${targetType}>${compactProvider}${constraints} {")
        appendLine(sb, 1, "public static func generatedCodecV1(_: GeneratedCodecTokenV1<${targetType}>): JsonCodec<${targetType}> { GeneratedSupportV1.requireProtocolVersion(1); ${name}Json${genericText}() }")
        appendLine(sb, 1, "public static func generatedObjectCodecV1(_: GeneratedCodecTokenV1<${targetType}>): GeneratedObjectCodecV1<${targetType}> { GeneratedSupportV1.requireProtocolVersion(1); ${codecName}${genericText}() }")
        if (canProvideCompact) {
            appendLine(sb, 1, "public static func generatedCompactRawV1(value: ${targetType}, writer: JsonDirectWriter): Unit { GeneratedSupportV1.enterGeneratedEntry(); ${codecName}${genericText}().writeCompactRawWithWriter(value, writer) }")
        }
        appendLine(sb, 0, "}")
    } else {
        appendLine(sb, 0, "extend${genericText} ${targetType} <: GeneratedObjectCodecProviderV1<${targetType}>${constraints} {")
        appendLine(sb, 1, "public static func generatedObjectCodecV1(_: GeneratedCodecTokenV1<${targetType}>): GeneratedObjectCodecV1<${targetType}> { GeneratedSupportV1.requireProtocolVersion(1); ${codecName}${genericText}() }")
        appendLine(sb, 0, "}")
    }
    if (isClass) {
        appendInheritedFieldsProvider(sb, model.declaredSuperTypes, model.targetType, model.genericText, model.constraints)
        appendInheritedDecodeProvider(sb, codecName, targetType, genericText, constraints)
    }
}

// Emits the inherited-field protocol for one generated class.
//
// std.ast exposes only supertype spellings, so this conformance is the only
// way to tell a real base class from an interface at runtime: each declared
// supertype is resolved through its own typed token, interfaces write nothing,
// and a real base class contributes its complete ancestor chain exactly once.
// Registering this conformance for every generated class also makes it
// transitively available to subclasses declared in other source files.
internal func appendInheritedFieldsProvider(
    sb: StringBuilder,
    declaredSuperTypes: ArrayList<String>,
    targetType: String,
    genericText: String,
    constraints: String
): Unit {
    appendLine(sb, 0, "extend${genericText} ${targetType} <: GeneratedInheritedObjectFieldsV1<${targetType}>${constraints} {")
    appendLine(sb, 1, "public func writeInheritedObjectFieldsV1(_: GeneratedCodecTokenV1<${targetType}>, writer: JsonWriter): Unit {")
    for (superType in declaredSuperTypes) {
        appendLine(sb, 2, "GeneratedSupportV1.writeInheritedObjectFields<${superType}>(this, writer)")
    }
    appendLine(sb, 2, "generatedObjectCodecV1Of<${targetType}>().writeObjectFields(this, writer)")
    appendLine(sb, 1, "}")
    appendLine(sb, 0, "}")
}

// Emits the decode half of the same typed protocol. Every generated class owns
// this conformance so a subclass in any source file reaches its base through
// `GeneratedSupportV1.tryReadInheritedObjectField<Base>`; a declared interface
// resolves to a token without the conformance and reports "not an inherited
// field" instead of dropping data or failing the whole document.
internal func appendInheritedDecodeProvider(
    sb: StringBuilder,
    codecName: String,
    targetType: String,
    genericText: String,
    constraints: String
): Unit {
    appendLine(sb, 0, "extend${genericText} ${targetType} <: GeneratedInheritedObjectDecodeV1<${targetType}>${constraints} {")
    appendLine(sb, 1, "public static func tryReadInheritedObjectFieldV1(_: GeneratedCodecTokenV1<${targetType}>, wireName: String, reader: JsonReader, fields: GeneratedInheritedFieldValuesV1): Bool {")
    let bound = if (genericText.isEmpty()) { ", __yJsonConcrete_${targetType}" } else { "" }
    appendLine(sb, 2, "${codecName}${genericText}.readInheritedField(wireName, reader, fields${bound})")
    appendLine(sb, 1, "}")
    appendLine(sb, 1, "public static func applyInheritedObjectFieldsV1(_: GeneratedCodecTokenV1<${targetType}>, fields: GeneratedInheritedFieldValuesV1, target: ${targetType}): Unit {")
    appendLine(sb, 2, "${codecName}${genericText}.applyInheritedFields(fields, target)")
    appendLine(sb, 1, "}")
    appendLine(sb, 0, "}")
}


// Emits the per-field decode helpers on the generated codec class. They are the
// only code that knows this class's JSON names, aliases and `@JsonUsing`
// adapters, so inherited decoding reuses exactly the same decisions as a direct
// decode of the base type instead of re-deriving names from the subclass.
internal func appendInheritedDecodeCodecMethods(
    sb: StringBuilder,
    fields: ArrayList<CodecField>,
    targetType: String,
    baseType: String,
    codecName: String,
    genericText: String
): Unit {
    let concrete = "${codecName}${genericText}"
    let bound = if (genericText.isEmpty()) { ", __codec: ${concrete}" } else { "" }
    // The non-generic provider passes its existing singleton. Resolve the
    // generic instance lazily inside matching fields which need a codec.
    let codecPrefix = if (genericText.isEmpty()) { "__codec." }
        else { "fields.resolveAncestorCodec<${concrete}>({ => ${concrete}() })." }
    appendLine(sb, 1, "internal static func readInheritedField(wireName: String, reader: JsonReader, fields: GeneratedInheritedFieldValuesV1${bound}): Bool {")
    for (field in fields) {
        if (!field.writeField) { continue }
        let labels = ArrayList<String>()
        labels.add(field.jsonNameExpr)
        labels.add(all: field.aliases)
        let conditions = ArrayList<String>()
        for (label in labels) { conditions.add("wireName == ${label}") }
        appendLine(sb, 2, "if (" + joinStrings(conditions, " || ") + ") {")
        appendLine(sb, 3, "let __ctx = GeneratedSupportV1.readState(reader)")
        appendLine(sb, 3, "__ctx.pushField(wireName)")
        appendLine(sb, 3, "try {")
        let key = "\"${field.name}\""
        appendLine(sb, 4, "if (fields.contains(${key}) && GeneratedSupportV1.readOptions(reader).rejectsDuplicateKeys()) {")
        appendLine(sb, 5, "throw JsonException(\"Duplicate JSON field: \" + wireName, code: \"duplicate_key\", path: __ctx.currentPath())")
        appendLine(sb, 4, "}")
        let readValue = inheritedFieldReadExpression(field, codecPrefix: codecPrefix)
        appendLine(sb, 4, "if (!fields.tryReadConstructorOverride<${field.typeText}>(${key}, reader)) {")
        appendLine(sb, 5, "fields.put<${field.typeText}>(${key}, ${readValue})")
        appendLine(sb, 4, "}")
        appendLine(sb, 3, "} finally { __ctx.popPath() }")
        appendLine(sb, 3, "return true")
        appendLine(sb, 2, "}")
    }
    if (baseType.isEmpty()) {
        appendLine(sb, 2, "false")
    } else {
        appendLine(sb, 2, "GeneratedSupportV1.tryReadInheritedObjectField<${baseType}>(wireName, reader, fields)")
    }
    appendLine(sb, 1, "}")
    appendLine(sb, 1, "internal static func applyInheritedFields(fields: GeneratedInheritedFieldValuesV1, target: ${targetType}): Unit {")
    // Every mutable field this class declared is restored, including one that
    // also appears in its own constructor: the subclass decides which values it
    // consumes, and `take` removed exactly those from the pool. Skipping the
    // declaring class's parameters here would silently ignore a decoded value
    // whenever a subclass constructs the parent with a constant.
    for (field in fields) {
        if (!field.writeField || !field.mutable) { continue }
        appendLine(sb, 2, "if (let Some(__value) <- fields.get<${field.typeText}>(\"${field.name}\")) { target.${field.name} = __value }")
    }
    if (!baseType.isEmpty()) {
        appendLine(sb, 2, "GeneratedSupportV1.applyInheritedObjectFields<${baseType}>(fields, target)")
    }
    appendLine(sb, 1, "}")
}
