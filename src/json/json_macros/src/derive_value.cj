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

/**
 * 在 class 或 struct 前写 `@DeriveValue`，为公开实例字段生成格式中立的 `ValueMapping`，无需 JSON codec。
 *
 * 导入 `oros_json_macros.DeriveValue` 和 `oros.serialization.*`。宏按声明顺序收集字段，
 * 包括主构造函数的公开成员参数，跳过静态和非公开字段。模型须提供相应的构造函数；
 * 主构造函数的具名参数按名称传入。默认以字段名为键，读取时缺少字段会报错。
 *
 * 支持 Bool、String、Value、各宽度的有符号和无符号整数（8 至 64 位）、BigInt、Decimal、
 * ExactNumber、Float32 和 Float64。浮点编码需导入 `std.convert.Formattable`，
 * 分别使用 9 位和 17 位有效数字以便往返；非有限值在编码时抛出 `OverflowException`。
 * 其他类型可用带方括号的重载为全部字段显式提供适配器。
 *
 * @param input 含显式字段类型的模型声明词法单元。
 * @return 原声明和同一作用域内的 `模型名ValueMapping` 类声明，提供 `fromValue` 与 `toValue`。
 * @throws Exception 宏展开时输入不是 class 或 struct，或无法为字段类型生成默认适配器。
 * @example 自动映射主构造函数中的公开字段
 * ```cangjie
 * import oros.serialization.*
 * import oros_json_macros.DeriveValue
 *
 * @DeriveValue
 * class Primary {
 *     public Primary(public let amount!: Int64) {}
 * }
 *
 * main() {
 *     let mapping = PrimaryValueMapping()
 *     let saved = mapping.toValue(Primary(amount: 7))
 *     println(mapping.fromValue(saved).amount) // 预期输出：7
 * }
 * ```
 * @group 10-application 应用 API
 * @tag macro
 */
public macro DeriveValue(input: Tokens): Tokens { deriveValue(Tokens(), input) }

/**
 * 在模型前写 `@DeriveValue[适配器表达式列表]`，用 `Field<T>` 指定外部键名、缺失值策略或自定义字段转换。
 *
 * 非空列表须按声明顺序覆盖每个公开实例字段，包括主构造函数中的公开成员参数。
 * 空列表采用自动映射。构造映射实例时求值各表达式，字段类型是否匹配由编译器检查。
 * 读取时通过各适配器取得构造参数；默认值只处理缺失键，显式 null 仍交给解码函数。
 *
 * @param adapters 方括号内用逗号分隔的表达式词法单元，每项产生对应字段类型的 `Field<T>`。
 * @param input 有匹配构造函数、显式声明字段类型的 class 或 struct 声明词法单元。
 * @return 原声明与生成的 `模型名ValueMapping` 类声明；适配器决定读写策略，不依赖 JSON 格式。
 * @throws Exception 宏展开时声明类型不受支持、表达式无法解析或非空列表的项数与字段数不同。
 * @example 改用外部键名并为缺失字段提供默认值
 * ```cangjie
 * import oros.serialization.*
 * import oros_json_macros.DeriveValue
 *
 * @DeriveValue[Field<String>("wire-name", { v => v.asText() }, { v => Value.Text(v) },
 *     defaultValue: Some({ => "fallback" }))]
 * class Named {
 *     public let label: String
 *     public init(label: String) { this.label = label }
 * }
 *
 * main() {
 *     let mapping = NamedValueMapping()
 *     println(mapping.fromValue(Value.Record(Map())).label) // 预期输出：fallback
 * }
 * ```
 * @group 10-application 应用 API
 * @tag macro
 */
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
