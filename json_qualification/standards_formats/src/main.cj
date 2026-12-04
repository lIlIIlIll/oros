package oros_json_standards_formats

import oros_json_standards_conformance.runStandards
import oros_json_schema_formats.StandardInternationalFormats
import std.env.{exit, getCommandLine}

main(): Unit {
    let args = getCommandLine()
    if (args.size != 2) { eprintln("usage: standards_formats MANIFEST"); exit(2) }
    if (!runStandards(args[1], plugin: Some(StandardInternationalFormats()))) { exit(1) }
}
