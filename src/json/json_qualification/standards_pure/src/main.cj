package oros_json_standards_pure

import oros_json_standards_conformance.runStandards
import std.env.{exit, getCommandLine}

main(): Unit {
    let args = getCommandLine()
    if (args.size != 2) { eprintln("usage: standards_pure MANIFEST"); exit(2) }
    if (!runStandards(args[1])) { exit(1) }
}
