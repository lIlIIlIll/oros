package oros_config_http

import oros.config.{ConfigError, Source, resolve}
import oros.http.{HttpAssemblyException, HttpOrigin}
import oros.serialization.LimitError
import oros.toml.{TomlError, parse as parseToml}
import std.net.{IPAddress, IPv6Address}

struct Settings {
    let url: String
    let secure: Bool
    let originSource: String
    let targetSource: String

    init(url: String, secure: Bool, originSource: String, targetSource: String) {
        this.url = url
        this.secure = secure
        this.originSource = originSource
        this.targetSource = targetSource
    }
}

func settingsFrom(argv: Array<String>): Option<Settings> {
    if (argv.size != 3 || (argv[0] != "A-first" && argv[0] != "B-first")) { return None }
    try {
        let a = Source("A", parseToml(argv[1]))
        let b = Source("B", parseToml(argv[2]))
        let merged = resolve(if (argv[0] == "A-first") { [a, b] } else { [b, a] })
        let originText = match (merged.text("origin")) {
            case Some(value) => value
            case None => return None
        }
        let target = match (merged.text("target")) {
            case Some(value) => value
            case None => return None
        }
        let origin = HttpOrigin.parse(originText)
        let address = match (IPAddress.tryParse(origin.endpointHost)) {
            case Some(numeric) => numeric
            case None => return None
        }
        if (origin.requestTarget != "/" || origin.host.startsWith("[") != (address is IPv6Address) ||
            target.startsWith("//")) {
            return None
        }
        // Apply HTTP's origin-form validation without normalizing the request target.
        let checked = origin.withTarget(target)
        let base = if (originText.endsWith("/")) { originText[0..originText.size - 1] } else { originText }
        Some(Settings(base + checked.requestTarget, checked.isSecure,
            merged.origin("origin").getOrThrow().name, merged.origin("target").getOrThrow().name))
    } catch (_: TomlError) {
        None
    } catch (_: LimitError) {
        None
    } catch (_: ConfigError) {
        None
    } catch (_: HttpAssemblyException) {
        None
    }
}
