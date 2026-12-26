/* Adapted from Wirestack src/http/redirect.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Oros resolves references with oros.url, validates raw authorities and
 * refuses ambiguous Location fields. The policy neither opens nor drains a body. */
package oros.http

import oros.io.IOOptions
import oros.url.{parse as parseReference, render, resolve}

public enum HttpRedirectErrorCode {
    | TooManyRedirects | InsecureDowngrade | InvalidLocation | BodyNotReplayable
}

public class HttpRedirectException <: Exception {
    public let code: HttpRedirectErrorCode
    public let cause: ?Exception
    init(code: HttpRedirectErrorCode, message: String, cause!: ?Exception = None) {
        super(message)
        this.code = code
        this.cause = cause
    }
}

public struct HttpRedirectPolicy {
    public let followRedirects: Bool
    public let maximumRedirects: Int64
    public let allowHttpsDowngrade: Bool
    public let maximumDrainBytes: Int64

    public init(followRedirects!: Bool = true, maximumRedirects!: Int64 = 10,
        allowHttpsDowngrade!: Bool = false, maximumDrainBytes!: Int64 = 64 * 1024) {
        if (maximumRedirects < 0 || maximumRedirects > 100 || maximumDrainBytes < 0) {
            throw IllegalArgumentException("Invalid HTTP redirect limits")
        }
        this.followRedirects = followRedirects
        this.maximumRedirects = maximumRedirects
        this.allowHttpsDowngrade = allowHttpsDowngrade
        this.maximumDrainBytes = maximumDrainBytes
    }

    public func nextRequest(origin: HttpOrigin, request: Http1ClientRequest, response: Http1ResponseHead,
        redirectsFollowed!: Int64 = 0, limits!: HttpLimits = HttpLimits()): ?(HttpOrigin, Http1ClientRequest) {
        let status = response.status
        if (!followRedirects || !(status == 301 || status == 302 || status == 303 || status == 307 || status == 308)) {
            return None
        }
        let locations = response.headers.getAll("Location")
        if (locations.isEmpty()) { return None }
        if (locations.size != 1) { throw HttpRedirectException(InvalidLocation, "Ambiguous Location") }
        if (redirectsFollowed < 0) { throw IllegalArgumentException("Invalid redirect count") }
        if (redirectsFollowed >= maximumRedirects) { throw HttpRedirectException(TooManyRedirects, "Redirect limit reached") }
        let target = try {
            let location = locations[0]
            let scheme = if (origin.isSecure) { "https" } else { "http" }
            let ref = parseReference(location)
            if (ref.hasAuthority) {
                let _ = HttpOrigin.parse(if (ref.scheme.isSome()) { location } else { "${scheme}:${location}" })
            }
            HttpOrigin.parse(render(resolve(parseReference("${scheme}://${origin.authority}${origin.requestTarget}"), ref)))
        } catch (error: Exception) {
            throw HttpRedirectException(InvalidLocation, "Invalid redirect Location", cause: error)
        }
        if (origin.isSecure && !target.isSecure && !allowHttpsDowngrade) {
            throw HttpRedirectException(InsecureDowngrade, "HTTPS downgrade is disabled")
        }
        let rewrite = status == 303 || ((status == 301 || status == 302) && request.method.value == "POST")
        if (!rewrite) {
            if (let Some(body) <- request.body) {
                match (body.ownership) {
                    case HttpBodyOwnership.OneShot => throw HttpRedirectException(BodyNotReplayable, "Cannot replay one-shot body")
                    case HttpBodyOwnership.Replayable => ()
                }
            }
        }
        let method = if (rewrite && request.method.value != "HEAD") { HttpMethod("GET") } else { request.method }
        let crossOrigin = !origin.sameOrigin(target)
        let fields = HttpHeaders.builder(limits: limits)
        for (entry in request.headers.entries) {
            let omit = match (entry.name.toAsciiLower()) {
                case "host" => true // Always derived by the target connection.
                case "content-length" | "transfer-encoding" | "content-type" | "content-encoding" | "trailer" |
                    "content-language" | "content-location" | "content-range" | "content-disposition" |
                    "content-digest" | "repr-digest" | "digest" | "content-md5" | "expect" => rewrite
                case "authorization" | "proxy-authorization" | "cookie" | "cookie2" => crossOrigin
                case _ => false
            }
            if (!omit) { fields.add(entry.name, entry.value) }
        }
        Some((target, Http1ClientRequest(method, request.timeouts, continueWait: request.continueWait,
            headers: fields.build(), body: if (rewrite) { None } else { request.body })))
    }
}

/* Payload bound, not a bound on transport prefetch. No extra probe when all
 * budget was spent: release discards unless the actual framing proved EOF. */
func drainHttp1Body(body: Http1BodyReader, maximum: Int64, options: IOOptions): Unit {
    if (maximum == 0 || body.isComplete) { return }
    let scratch = Array<Byte>(min(maximum, 8192), repeat: 0)
    var remaining = maximum
    while (remaining > 0 && !body.isComplete) {
        let n = body.read(scratch[..min(remaining, scratch.size)], options: options)
        if (n == 0) { break }
        remaining -= n
    }
}
