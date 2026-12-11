/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_schema_formats

import std.collection.*
import oros.json.*
import oros_json_algorithms.*

// The native seam is deliberately a Boolean validator; no libidn2-owned
// allocation crosses into managed Cangjie code.
@FastNative
foreign func ol_schema_idna_validate(input: CPointer<UInt8>, length: Int64, asciiOnly: Int32): Int32

/**
 * 为 JSON Schema 安装国际化主机名、电子邮件、URI、IRI 与 URI Template 格式。主机名验证使用系统 libidn2 的 IDNA2008、Punycode 往返、Bidi 和 ContextJ 检查；需要可用的原生 libidn2。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public class StandardInternationalFormats <: JsonSchemaFormatProvider {
    /**
     * 向注册表添加八个格式断言；已注册的同名格式不会被覆盖。
     *
     * @param registry 接收 `hostname`、`idn-hostname`、`idn-email`、`uri`、`uri-reference`、`iri`、`iri-reference` 和 `uri-template` 的可变注册表。
     * @throws IllegalStateException 注册表已冻结。
     * @throws IllegalArgumentException 任一格式名称已经注册；此前成功注册的格式仍会保留。
     *
     * @example 用法（profile: schema-formats） {run}
     * ```cangjie
     * let formats = JsonSchemaFormatRegistry.withCoreFormats()
     * let provider: JsonSchemaFormatProvider = StandardInternationalFormats()
     * provider.installInto(formats)
     * let config = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats)
     * let schema = JsonSchema.parse("{\"format\":\"idn-hostname\"}", config: config)
     * println(schema.isValid(JsonNode.string("실례.테스트")))
     * println(schema.isValid(JsonNode.string("a·l")))
     * ```
     * ```output
     * true
     * false
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func installInto(registry: JsonSchemaFormatRegistry): Unit {
        registry.register("hostname", InternationalSchemaFormat("hostname"))
        registry.register("idn-hostname", InternationalSchemaFormat("idn-hostname"))
        registry.register("idn-email", InternationalSchemaFormat("idn-email"))
        registry.register("uri", InternationalSchemaFormat("uri"))
        registry.register("uri-reference", InternationalSchemaFormat("uri-reference"))
        registry.register("iri", InternationalSchemaFormat("iri"))
        registry.register("iri-reference", InternationalSchemaFormat("iri-reference"))
        registry.register("uri-template", InternationalSchemaFormat("uri-template"))
    }
}

private class InternationalSchemaFormat <: JsonSchemaFormat {
    private let name: String
    init(name: String) { this.name = name }

    public func validate(value: String): Bool {
        match (name) {
            case "hostname" => schemaIdnaHostname(value, true)
            case "idn-hostname" => schemaIdnaHostname(value, false)
            case "idn-email" => schemaIdnEmail(value)
            case "uri" => schemaUriReference(value, true, false)
            case "uri-reference" => schemaUriReference(value, false, false)
            case "iri" => schemaUriReference(value, true, true)
            case "iri-reference" => schemaUriReference(value, false, true)
            case "uri-template" => schemaUriTemplate(value)
            case _ => false
        }
    }
}

private func schemaIdnaHostname(value: String, asciiOnly: Bool): Bool {
    if (value.isEmpty() || value.startsWith(".") || value.endsWith(".")) { return false }
    let bytes = unsafe { value.rawData() }
    unsafe {
        let handle = acquireArrayRawData(bytes)
        try { ol_schema_idna_validate(handle.pointer, bytes.size, if (asciiOnly) { 1 } else { 0 }) == 1 }
        finally { releaseArrayRawData(handle) }
    }
}

private func schemaIdnEmail(value: String): Bool {
    if (value.isEmpty() || value.contains("\r") || value.contains("\n") || value.contains("\t") ||
        value.startsWith(" ") || value.endsWith(" ")) { return false }
    var at: Int64 = -1
    var quoted = false
    var escaped = false
    for (index in 0..value.size) {
        let byte = value[index]
        if (quoted) {
            if (!escaped && byte == b'\"') { quoted = false }
            if (!escaped && byte == b'\\') { escaped = true } else { escaped = false }
        } else if (byte == b'\"') { quoted = true
        } else if (byte == b'@') { if (at >= 0) { return false }; at = index }
    }
    if (quoted || at <= 0 || at >= value.size - 1) { return false }
    let local = value[0..at]
    let domain = value[at + 1..value.size]
    if (local.startsWith("\"") != local.endsWith("\"")) { return false }
    if (!local.startsWith("\"") && (local.startsWith(".") || local.endsWith(".") || local.contains("..") ||
        local.contains(" ") || local.contains("\\") || local.contains("\"") || local.contains(",") ||
        local.contains(";") || local.contains(":") || local.contains("(") || local.contains(")") ||
        local.contains("["))) { return false }
    if (domain.startsWith("[") && domain.endsWith("]")) {
        let address = domain[1..domain.size - 1]
        if (address.startsWith("IPv6:") || address.startsWith("ipv6:")) {
            return schemaIpv6(address[5..address.size])
        }
        return schemaIpv4(address)
    }
    schemaIdnaHostname(domain, false)
}

private func schemaUriReference(value: String, absolute: Bool, international: Bool): Bool {
    let pathEnd = match (schemaUriPathEnd(value, international)) {
        case Some(end) => end
        case None => return false
    }
    let schemeEnd = schemaUriSchemeColon(value, pathEnd)
    if (absolute && schemeEnd < 0) { return false }
    let pathStart = schemeEnd + 1
    var pathOffset = pathStart
    if (pathEnd - pathStart >= 2 && value[pathStart] == b'/' && value[pathStart + 1] == b'/') {
        let authorityStart = pathStart + 2
        pathOffset = authorityStart
        while (pathOffset < pathEnd && value[pathOffset] != b'/') { pathOffset++ }
        if (!schemaAuthority(value[authorityStart..pathOffset], international)) { return false }
    } else if (schemeEnd < 0) {
        // Only the first relative path segment has the no-colon rule.
        var first = pathStart
        while (first < pathEnd && value[first] != b'/') {
            if (value[first] == b':') { return false }
            first++
        }
    }
    // Raw brackets only delimit an address literal within the authority.
    for (position in pathOffset..value.size) {
        if (value[position] == b'[' || value[position] == b']') { return false }
    }
    true
}

private func schemaUriPathEnd(value: String, international: Bool): Option<Int64> {
    var index: Int64 = 0
    var pathEnd = value.size
    var inQuery = false
    var hasFragment = false
    while (index < value.size) {
        let byte = value[index]
        if (byte >= 0x80u8) {
            if (!international) { return None<Int64> }
            let width = schemaUtf8Width(byte)
            let codePoint = schemaCodePoint(value, index, width)
            if (!schemaUcsChar(codePoint) && !(inQuery && schemaIPrivate(codePoint))) { return None<Int64> }
            index += width
            continue
        }
        if (schemaUriForbidden(byte)) { return None<Int64> }
        if (byte == b'%') {
            if (value.size - index < 3 || !schemaHex(value[index + 1]) || !schemaHex(value[index + 2])) {
                return None<Int64>
            }
            index += 3
            continue
        }
        if (byte == b'#') {
            if (hasFragment) { return None<Int64> }
            hasFragment = true
            inQuery = false
        } else if (byte == b'?' && !hasFragment) {
            inQuery = true
        }
        if (pathEnd == value.size && (inQuery || hasFragment)) { pathEnd = index }
        index++
    }
    Some(pathEnd)
}

private func schemaUriForbidden(byte: Byte): Bool {
    if (byte <= 0x20u8 || byte == 0x7Fu8) { return true }
    match (byte) {
        case b'"' | b'<' | b'>' | b'{' | b'}' | b'^' | b'`' | b'|' | b'\\' => true
        case _ => false
    }
}

private func schemaAuthority(authority: String, international: Bool): Bool {
    var ats: Int64 = 0
    for (byte in unsafe { authority.rawData() }) { if (byte == b'@') { ats++ } }
    if (ats > 1) { return false }
    let hostPort = match (authority.lastIndexOf("@")) {
        case Some(found) =>
            let userInfo = authority[0..found]
            if (userInfo.contains("[") || userInfo.contains("]")) { return false }
            authority[found + 1..authority.size]
        case None => authority
    }
    if (hostPort.startsWith("[")) {
        let close = hostPort.indexOf("]")
        if (close.isNone()) { return false }
        let address = hostPort[1..close.getOrThrow()]
        if (!schemaIpv6(address) && !schemaIpvFuture(address)) { return false }
        let after = hostPort[close.getOrThrow() + 1..hostPort.size]
        return after.isEmpty() || (after.startsWith(":") && schemaAsciiDigits(after[1..after.size]))
    }
    if (hostPort.contains("[") || hostPort.contains("]")) { return false }
    var host = hostPort
    match (hostPort.lastIndexOf(":")) {
        case Some(colon) =>
            if (!schemaAsciiDigits(hostPort[colon + 1..hostPort.size])) { return false }
            host = hostPort[0..colon]
        case None => ()
    }
    if (host.contains(":")) { return false }
    if (host.isEmpty()) { return true }
    let parts = splitAscii(host, b'.')
    var numeric = parts.size == 4
    if (numeric) { for (part in parts) { if (!schemaAsciiDigits(part)) { numeric = false } } }
    if (numeric && schemaIpv4(host)) { return true }
    if (international) { return schemaIdnaHostname(host, false) }
    for (byte in unsafe { host.rawData() }) {
        // Percent triplets were checked by schemaUriPathEnd before splitting the authority.
        if (!schemaRegisteredNameByte(byte)) { return false }
    }
    true
}

private func schemaRegisteredNameByte(byte: Byte): Bool {
    if (schemaAsciiAlpha(byte) || (byte >= b'0' && byte <= b'9')) { return true }
    match (byte) {
        case b'-' | b'.' | b'_' | b'~' | b'%' => true
        case b'!' | b'$' | b'&' | b'\'' | b'(' | b')' | b'*' | b'+' | b',' | b';' | b'=' => true
        case _ => false
    }
}

private func schemaUriTemplate(value: String): Bool {
    var index: Int64 = 0
    while (index < value.size) {
        if (value[index] == b'{') {
            let start = index + 1
            var end = start
            while (end < value.size && value[end] != b'}' && value[end] != b'{') { end++ }
            if (end == value.size || value[end] != b'}' ||
                !schemaUriTemplateExpression(value[start..end])) { return false }
            index = end + 1
        } else {
            let width = schemaUriTemplateLiteralWidth(value, index)
            if (width == 0) { return false }
            index += width
        }
    }
    true
}

// RFC 6570 §2.1 permits literal brackets and hashes even where an expanded
// URI would need to escape them. It does not parse an authority or fragment.
private func schemaUriTemplateLiteralWidth(value: String, index: Int64): Int64 {
    let byte = value[index]
    if (byte == b'%') {
        return if (value.size - index >= 3 && schemaHex(value[index + 1]) &&
            schemaHex(value[index + 2])) { 3 } else { 0 }
    }
    if (byte < 0x80u8) {
        // Verified RFC 6570 erratum 6937 includes the apostrophe in this range.
        return if (byte == 0x21 || byte == 0x23 || byte == 0x24 ||
            (byte >= 0x26 && byte <= 0x3B) || byte == 0x3D || (byte >= 0x3F && byte <= 0x5B) ||
            byte == 0x5D || byte == 0x5F || (byte >= 0x61 && byte <= 0x7A) || byte == 0x7E) { 1 } else { 0 }
    }
    let width = schemaUtf8Width(byte)
    let codePoint = schemaCodePoint(value, index, width)
    if (schemaUcsChar(codePoint) || schemaIPrivate(codePoint)) { width } else { 0 }
}

private func schemaUtf8Width(lead: Byte): Int64 {
    if (lead < 0xE0u8) { 2 } else if (lead < 0xF0u8) { 3 } else { 4 }
}

private func schemaCodePoint(value: String, index: Int64, width: Int64): UInt32 {
    var codePoint = UInt32(value[index] & (0x7Fu8 >> width))
    for (offset in 1..width) { codePoint = (codePoint << 6) | UInt32(value[index + offset] & 0x3Fu8) }
    codePoint
}

// RFC 3987 §2.2. Only iquery admits iprivate; URI Template literals admit both.
private func schemaUcsChar(codePoint: UInt32): Bool {
    if (codePoint <= 0xFFFF) {
        return (codePoint >= 0xA0 && codePoint <= 0xD7FF) ||
            (codePoint >= 0xF900 && codePoint <= 0xFDCF) ||
            (codePoint >= 0xFDF0 && codePoint <= 0xFFEF)
    }
    (codePoint & 0xFFFF) <= 0xFFFD &&
        (codePoint < 0xE0000 || (codePoint >= 0xE1000 && codePoint <= 0xEFFFD))
}

private func schemaIPrivate(codePoint: UInt32): Bool {
    (codePoint >= 0xE000 && codePoint <= 0xF8FF) ||
        (codePoint >= 0xF0000 && (codePoint & 0xFFFF) <= 0xFFFD)
}

private func schemaUriTemplateExpression(expression: String): Bool {
    if (expression.isEmpty() || expression.contains("{") || expression.contains(" ") || expression.contains("\\")) {
        return false
    }
    // The operator prefix is a single ASCII byte; slicing the first byte as a
    // String would cut a multi-byte character and raise instead of returning
    // false for a non-ASCII variable name.
    let start: Int64 = if (schemaUriTemplateOperator(expression[0])) { 1 } else { 0 }
    if (start == expression.size) { return false }
    for (spec in splitAscii(expression[start..expression.size], b',')) {
        if (spec.isEmpty()) { return false }
        var name = spec
        if (spec.endsWith("*")) { name = spec[0..spec.size - 1] }
        else { match (spec.lastIndexOf(":")) {
            case Some(colon) =>
                let prefix = spec[colon + 1..spec.size]
                if (prefix.isEmpty() || prefix.size > 4 || !schemaAsciiDigits(prefix) || prefix.startsWith("0")) {
                    return false
                }
                name = spec[0..colon]
            case None => ()
        } }
        if (!schemaTemplateVariableName(name)) { return false }
    }
    true
}

private func schemaUriTemplateOperator(byte: Byte): Bool {
    byte == b'+' || byte == b'#' || byte == b'.' || byte == b'/' || byte == b';' ||
        byte == b'?' || byte == b'&'
}

private func schemaTemplateVariableName(name: String): Bool {
    if (name.isEmpty() || name.startsWith(".") || name.endsWith(".") || name.contains("..")) { return false }
    var index: Int64 = 0
    while (index < name.size) {
        let byte = name[index]
        if ((byte >= b'A' && byte <= b'Z') || (byte >= b'a' && byte <= b'z') ||
            (byte >= b'0' && byte <= b'9') || byte == b'_' || byte == b'.') { index++
        } else if (byte == b'%' && index + 2 < name.size && schemaHex(name[index + 1]) && schemaHex(name[index + 2])) {
            index += 3
        } else { return false }
    }
    true
}

private func schemaIpv4(value: String): Bool {
    let parts = splitAscii(value, b'.')
    if (parts.size != 4) { return false }
    for (part in parts) {
        if (part.isEmpty() || (part.size > 1 && part.startsWith("0")) || part.size > 3) { return false }
        var number: Int64 = 0
        for (byte in unsafe { part.rawData() }) {
            if (byte < b'0' || byte > b'9') { return false }
            number = number * 10 + Int64(byte - b'0')
        }
        if (number > 255) { return false }
    }
    true
}

private func schemaIpv6(value: String): Bool {
    if (value.isEmpty() || value.contains(":::")) { return false }
    let compression = value.indexOf("::")
    if (compression.isSome() && value[compression.getOrThrow() + 2..value.size].contains("::")) { return false }
    let left = if (compression.isSome()) { value[0..compression.getOrThrow()] } else { value }
    let right = if (compression.isSome()) { value[compression.getOrThrow() + 2..value.size] } else { "" }
    let leftCount = schemaIpv6Units(left, right.isEmpty())
    if (leftCount < 0) { return false }
    let rightCount = if (compression.isSome()) { schemaIpv6Units(right, true) } else { 0 }
    if (rightCount < 0) { return false }
    if (compression.isSome()) { leftCount + rightCount < 8 } else { leftCount == 8 }
}

private func schemaIpv6Units(value: String, allowIpv4: Bool): Int64 {
    if (value.isEmpty()) { return 0 }
    let parts = splitAscii(value, b':')
    var units: Int64 = 0
    for (index in 0..parts.size) {
        let part = parts[index]
        if (part.isEmpty()) { return -1 }
        if (part.contains(".")) {
            if (!allowIpv4 || index != parts.size - 1 || !schemaIpv4(part)) { return -1 }
            units += 2
        } else {
            if (part.size > 4) { return -1 }
            for (byte in unsafe { part.rawData() }) { if (!schemaHex(byte)) { return -1 } }
            units++
        }
    }
    units
}

private func schemaIpvFuture(value: String): Bool {
    if (value.size < 4 || (value[0] != b'v' && value[0] != b'V')) { return false }
    let dot = value.indexOf(".")
    if (dot.isNone() || dot.getOrThrow() == 1 || dot.getOrThrow() == value.size - 1) { return false }
    for (index in 1..dot.getOrThrow()) { if (!schemaHex(value[index])) { return false } }
    true
}

private func schemaUriSchemeColon(value: String, end: Int64): Int64 {
    if (end == 0 || !schemaAsciiAlpha(value[0])) { return -1 }
    for (position in 1..end) {
        let byte = value[position]
        if (byte == b':') { return position }
        if (!(schemaAsciiAlpha(byte) || (byte >= b'0' && byte <= b'9') ||
            byte == b'+' || byte == b'-' || byte == b'.')) { return -1 }
    }
    -1
}

private func schemaAsciiAlpha(byte: Byte): Bool {
    (byte >= b'A' && byte <= b'Z') || (byte >= b'a' && byte <= b'z')
}

private func schemaAsciiDigits(value: String): Bool {
    if (value.isEmpty()) { return false }
    for (byte in unsafe { value.rawData() }) { if (byte < b'0' || byte > b'9') { return false } }
    true
}

private func schemaHex(byte: Byte): Bool {
    (byte >= b'0' && byte <= b'9') || (byte >= b'a' && byte <= b'f') || (byte >= b'A' && byte <= b'F')
}

private func splitAscii(value: String, separator: Byte): ArrayList<String> {
    let result = ArrayList<String>()
    var start: Int64 = 0
    var index: Int64 = 0
    while (index < value.size) {
        if (value[index] == separator) { result.add(value[start..index]); start = index + 1 }
        index++
    }
    result.add(value[start..value.size])
    result
}
