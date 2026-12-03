package oros_tools_example

import oros.cli.{Command, UsageError, complete, parse as parseArgs, usage}

func cliDispatchAndCompletion(): Unit {
    let root = Command("workspace", help: "work with a workspace")
    let build = Command("build", help: "build one project")
        .option("format", short: Some(0x66u8), required: true)
        .option("verbose", short: Some(0x76u8), takesValue: false)
        .positional("project", required: true)
        .completeOption("format", ["json", "json", "json-lines", "text", "--literal"])
        .completePositional(0, ["local", "long name", "--literal"])
    let remote = Command("remote")
    remote.subcommand(Command("build").option("port", required: true))
    remote.subcommand(Command("list"))
    root.subcommand(build).subcommand(remote)

    let first = parseArgs(root, ["build", "-fjson", "-v", "local"])
    let nested = parseArgs(root, ["remote", "build", "--port=8080"])
    require(first.commandPath() == ["workspace", "build"] && first.text("format") == Some("json") &&
        first.boolean("verbose") && first.positional(0) == Some("local"), "direct command owns its declarations")
    require(nested.commandPath() == ["workspace", "remote", "build"] && nested.commandName == "build" &&
        nested.integer("port") == Some(8080) && !nested.provided("format"), "a same-name nested command has its own route")
    require(parseArgs(root, ["build", "--format", "outside-suggestions", "--", "--literal"])
        .positional(0) == Some("--literal"), "suggestions do not change validation or the terminator")

    var unknown = false
    try { parseArgs(root, ["remote", "unknown"]) }
    catch (error: UsageError) { unknown = error.token == Some("unknown") }
    require(unknown, "an unknown subcommand reports its actual token")
    var absent = false
    try { parseArgs(root, ["remote"]) }
    catch (error: UsageError) { absent = error.token.isNone() && error.message.contains("remote") }
    require(absent, "an incomplete route names the branch that requires a subcommand")
    var wrongOwner = false
    try { parseArgs(root, ["remote", "build", "--format=json"]) }
    catch (error: UsageError) { wrongOwner = error.token == Some("--format=json") }
    require(wrongOwner, "a sibling option is not inherited by another leaf")
    var badTree = 0
    try { remote.subcommand(root) } catch (_: IllegalArgumentException) { badTree++ }
    try { root.subcommand(Command("build")) } catch (_: IllegalArgumentException) { badTree++ }
    try { root.option("forbidden") } catch (_: IllegalArgumentException) { badTree++ }
    require(badTree == 3 && root.subcommands().size == 2, "invalid tree declarations leave the routes unchanged")
    let help = usage("tool", root)
    require(help.startsWith("Usage: tool workspace <command>\n") &&
        help.contains("  build  build one project") && help.contains("  remote"), "branch usage names its child commands")

    require(complete(root, [], prefix: "r") == ["remote"] &&
        complete(root, ["remote"], prefix: "b") == ["build"], "completion follows the active route")
    require(complete(root, ["remote", "build"], prefix: "--p") == ["--port"] &&
        complete(root, ["build"], prefix: "--p").size == 0, "completion does not leak sibling options")
    require(complete(root, ["build"], prefix: "-v") == ["-v"] &&
        complete(root, ["build", "--format"], prefix: "--l") == ["--literal"],
        "a token after a value-taking option is a value even when it looks like an option")
    require(complete(root, ["build"], prefix: "--format=j", maxCandidates: 2) ==
        ["--format=json", "--format=json-lines"], "inline completion bracketing, deduplication, selection and limit")
    require(complete(root, ["build"], prefix: "-fj", maxCandidates: 1) == ["-fjson"], "attached short value limit")
    require(complete(root, ["build", "--format=json"], prefix: "lo") == ["local", "long name"],
        "operand suggestions retain literal spaces")
    require(complete(root, ["build", "--format=json", "--"], prefix: "--") == ["--literal"],
        "the terminator disables options but keeps dashed operand values")
    require(complete(root, ["build", "--missing"], prefix: "lo").size == 0 &&
        complete(root, ["missing"], prefix: "b").size == 0,
        "invalid completed syntax yields no misleading matches")
    require(complete(root, ["remote"], maxCandidates: 0).size == 0, "zero limit returns no candidates")
    var negative = false
    try { complete(root, [], maxCandidates: -1) } catch (_: IllegalArgumentException) { negative = true }
    require(negative, "negative completion limit is a parameter error")
}
