package oros.cli

import oros.text.parse.{ParseError, integer}
import std.collection.{ArrayList, HashMap}

/*
 * A small, explicit command line. Arguments always come from a caller-provided
 * array: nothing here reads the process argv implicitly, so a test drives the
 * same code path as production and the result is fully determined by inputs.
 */

/* A declared option: long name, optional short letter, and required-ness. */
public class Spec {
    public let name: String
    public let short: Option<Byte>
    public let takesValue: Bool
    public let required: Bool
    public let help: String

    public init(name: String, short!: Option<Byte> = None, takesValue!: Bool = true,
        required!: Bool = false, help!: String = "") {
        if (name.size == 0) { throw IllegalArgumentException("option name must not be empty") }
        if (name.startsWith("-")) { throw IllegalArgumentException("option name excludes dashes") }
        if (name.contains("=")) { throw IllegalArgumentException("option name cannot contain '='") }
        if (let Some(letter) <- short) {
            if (letter < 0x21 || letter > 0x7E || letter == 0x2D) {
                throw IllegalArgumentException("short option must be one printable ASCII byte other than '-'")
            }
        }
        this.name = name
        this.short = short
        this.takesValue = takesValue
        this.required = required
        this.help = help
    }
}

/* A branch declares subcommands; a leaf declares its own options and operands. */
public class Command {
    public let name: String
    public let help: String
    private let specs = ArrayList<Spec>()
    private let positionals = ArrayList<String>()
    private let requiredPositionals: ArrayList<Bool> = ArrayList<Bool>()
    private let children = ArrayList<Command>()
    private var parent: Option<Command> = None
    private var valueChoices: Option<HashMap<String, Array<String>>> = None
    private var operandChoices: Option<HashMap<Int64, Array<String>>> = None

    public init(name: String, help!: String = "") {
        if (name.size == 0 || name.startsWith("-")) {
            throw IllegalArgumentException("command name must be non-empty without a dash")
        }
        this.name = name
        this.help = help
    }

    public func option(name: String, short!: Option<Byte> = None, takesValue!: Bool = true,
        required!: Bool = false, help!: String = ""): Command {
        requireLeaf()
        let spec = Spec(name, short: short, takesValue: takesValue, required: required, help: help)
        for (option in specs) {
            if (option.name == spec.name) { throw IllegalArgumentException("duplicate option --${name}") }
            if (spec.short.isSome() && option.short == spec.short) {
                throw IllegalArgumentException("duplicate short option for --${name}")
            }
        }
        specs.add(spec)
        this
    }

    public func positional(name: String, required!: Bool = false): Command {
        requireLeaf()
        positionals.add(name)
        requiredPositionals.add(required)
        this
    }

    public func options(): Array<Spec> { specs.toArray() }

    public func positionalNames(): Array<String> { positionals.toArray() }

    public func positionalRequired(): Array<Bool> { requiredPositionals.toArray() }

    /* Returns this branch. A child may belong to only one branch. */
    public func subcommand(command: Command): Command {
        if (!specs.isEmpty() || !positionals.isEmpty()) {
            throw IllegalArgumentException("a command with options or arguments cannot declare subcommands")
        }
        var ancestor = Some(this)
        while (let Some(node) <- ancestor) {
            if (refEq(node, command)) { throw IllegalArgumentException("cyclic subcommand declaration") }
            ancestor = node.parent
        }
        if (command.parent.isSome()) { throw IllegalArgumentException("the subcommand already has a parent") }
        if (findChild(command.name).isSome()) { throw IllegalArgumentException("duplicate subcommand ${command.name}") }
        children.add(command)
        command.parent = Some(this)
        this
    }

    public func subcommands(): Array<Command> { children.toArray() }

    /* Optional literal suggestions; they do not constrain accepted values. */
    public func completeOption(name: String, values: Array<String>): Command {
        for (spec in specs) {
            if (spec.name != name) { continue }
            if (!spec.takesValue) { throw IllegalArgumentException("--${name} does not take a value") }
            let choices = match (valueChoices) {
                case Some(existing) => existing
                case None =>
                    let created = HashMap<String, Array<String>>()
                    valueChoices = Some(created)
                    created
            }
            choices[name] = values.clone()
            return this
        }
        throw IllegalArgumentException("unknown option --${name}")
    }

    public func completePositional(index: Int64, values: Array<String>): Command {
        if (index < 0 || index >= positionals.size) { throw IllegalArgumentException("unknown argument ${index}") }
        let choices = match (operandChoices) {
            case Some(existing) => existing
            case None =>
                let created = HashMap<Int64, Array<String>>()
                operandChoices = Some(created)
                created
        }
        choices[index] = values.clone()
        this
    }

    internal prop hasChildren: Bool { get() { !children.isEmpty() } }

    internal func findChild(name: String): Option<Command> {
        for (child in children) { if (child.name == name) { return Some(child) } }
        None
    }

    internal func choicesForOption(name: String): Option<Array<String>> {
        match (valueChoices) {
            case Some(choices) => choices.get(name)
            case None => None
        }
    }

    internal func choicesForPositional(index: Int64): Option<Array<String>> {
        match (operandChoices) {
            case Some(choices) => choices.get(index)
            case None => None
        }
    }

    private func requireLeaf(): Unit {
        if (hasChildren) { throw IllegalArgumentException("a command with subcommands cannot declare options or arguments") }
    }
}

/* The parsed form of one command invocation. */
public class Match {
    private let command: Command
    private let route: Array<String>
    private let values = HashMap<String, String>()
    private let flags = HashMap<String, Bool>()
    private let args = ArrayList<String>()

    init(command: Command, route: Array<String>) {
        this.command = command
        this.route = route
    }

    func setValue(name: String, value: String): Unit { values[name] = value }

    func setFlag(name: String): Unit { flags[name] = true }

    func addPositional(value: String): Unit { args.add(value) }

    public prop commandName: String { get() { command.name } }

    /* Includes the Command supplied to parse, then each selected subcommand. */
    public func commandPath(): Array<String> { route.clone() }

    /* Typed accessors return None for "not supplied", never a silent default. */
    public func text(name: String): Option<String> { values.get(name) }

    public func integer(name: String): Option<Int64> {
        match (values.get(name)) {
            case Some(raw) => Some(int64Value(raw, name))
            case None => None
        }
    }

    public func boolean(name: String): Bool {
        match (flags.get(name)) {
            case Some(value) => value
            case None =>
                match (values.get(name)) {
                    case Some(raw) => booleanValue(raw, name)
                    case None => false
                }
        }
    }

    public func positional(index: Int64): Option<String> {
        if (index < 0 || index >= args.size) { return None }
        Some(args[index])
    }

    public func positionals(): Array<String> { args.toArray() }

    public func provided(name: String): Bool { values.contains(name) || flags.contains(name) }
}

/* A usage problem: carries the offending token so the message can quote it. */
public class UsageError <: Exception {
    public let token: Option<String>

    public init(message: String, token!: Option<String> = None) {
        super(message)
        this.token = token
    }
}

/* A typed value that does not match the declared type. */
func int64Value(raw: String, name: String): Int64 {
    try {
        /* The one shared numeric parser keeps error categories consistent. */
        let parsed = integer(raw)
        if (parsed.next != raw.size) {
            throw UsageError("--${name} expects an integer", token: Some(raw))
        }
        parsed.value
    } catch (_: ParseError) {
        throw UsageError("--${name} expects an integer", token: Some(raw))
    }
}

func booleanValue(raw: String, name: String): Bool {
    if (raw == "true") { return true }
    if (raw == "false") { return false }
    throw UsageError("--${name} expects true or false", token: Some(raw))
}

/*
 * Parses `args` against a declared command. Long options are `--name` or
 * `--name=value`; a short option is one letter. `--` ends option parsing, so a
 * positional that begins with a dash remains expressible.
 */
public func parse(command: Command, args: Array<String>): Match {
    let route = ArrayList<String>()
    let (leaf, start) = selectCommand(command, args, route: Some(route))
    if (leaf.hasChildren) { throw UsageError("missing subcommand for ${leaf.name}") }
    let result = Match(leaf, route.toArray())
    scanArguments(leaf, args, start, result: Some(result))
    result
}

/* Consumes exact subcommand names before interpreting any options. */
internal func selectCommand(root: Command, args: Array<String>, route!: Option<ArrayList<String>> = None): (Command, Int64) {
    var command = root
    var index: Int64 = 0
    if (let Some(path) <- route) { path.add(command.name) }
    while (command.hasChildren && index < args.size) {
        let token = args[index]
        command = match (command.findChild(token)) {
            case Some(child) => child
            case None => throw UsageError("unknown subcommand for ${command.name}", token: Some(token))
        }
        if (let Some(path) <- route) { path.add(command.name) }
        index++
    }
    (command, index)
}

internal struct ArgumentState {
    let onlyPositionals: Bool
    let nextPositional: Int64
    let pending: Option<Spec>

    init(onlyPositionals: Bool, nextPositional: Int64, pending: Option<Spec>) {
        this.onlyPositionals = onlyPositionals
        this.nextPositional = nextPositional
        this.pending = pending
    }
}

/* Completion scans the same syntax, without a Match or end-of-input requirements. */
internal func scanArguments(command: Command, args: Array<String>, start: Int64,
    result!: Option<Match> = None): ArgumentState {
    let declared = command.options()
    let positionals = command.positionalNames()
    var position = start
    var positionalIndex: Int64 = 0
    var onlyPositionals = false
    while (position < args.size) {
        let token = args[position]
        position++
        if (!onlyPositionals && token == "--") {
            onlyPositionals = true
            continue
        }
        if (!onlyPositionals && token.startsWith("--")) {
            let body = token[2..token.size]
            let (name, inline) = splitInline(body)
            let option = findLong(declared, name)
            if (let Some(found) <- option) {
                if (found.takesValue) {
                    let value = match (inline) {
                        case Some(given) => given
                        case None =>
                            if (position >= args.size) {
                                if (result.isNone()) { return ArgumentState(onlyPositionals, positionalIndex, Some(found)) }
                                throw UsageError("--${name} requires a value", token: Some(token))
                            }
                            let next = args[position]
                            position++
                            next
                    }
                    if (let Some(parsed) <- result) { parsed.setValue(found.name, value) }
                } else {
                    if (inline.isSome()) {
                        throw UsageError("--${name} does not take a value", token: Some(token))
                    }
                    if (let Some(parsed) <- result) { parsed.setFlag(found.name) }
                }
            } else {
                throw UsageError("unknown option --${name}", token: Some(token))
            }
            continue
        }
        if (!onlyPositionals && token.size >= 2 && token[0] == 0x2D) {
            let letter = token[1]
            let option = findShort(declared, letter)
            match (option) {
                case Some(found) =>
                    if (found.takesValue) {
                        /* `-n5` and `-n 5` are both accepted; the rest is the value. */
                        if (token.size > 2) {
                            if (let Some(parsed) <- result) { parsed.setValue(found.name, token[2..token.size]) }
                        } else {
                            if (position >= args.size) {
                                if (result.isNone()) { return ArgumentState(onlyPositionals, positionalIndex, Some(found)) }
                                throw UsageError("option requires a value", token: Some(token))
                            }
                            let value = args[position]
                            position++
                            if (let Some(parsed) <- result) { parsed.setValue(found.name, value) }
                        }
                    } else {
                        if (token.size > 2) {
                            throw UsageError("combined short flags are not supported", token: Some(token))
                        }
                        if (let Some(parsed) <- result) { parsed.setFlag(found.name) }
                    }
                /*
                 * Quote the whole token: a short option may be a multi-byte
                 * character, and `String.fromUtf8` on its first byte alone
                 * would throw before the UsageError could be reported.
                 */
                case None => throw UsageError("unknown option", token: Some(token))
            }
            continue
        }
        if (positionalIndex >= positionals.size) {
            throw UsageError("unexpected argument", token: Some(token))
        }
        if (let Some(parsed) <- result) { parsed.addPositional(token) }
        positionalIndex++
    }
    /* Required checks run after the scan so the message names the missing item. */
    if (let Some(parsed) <- result) {
        for (option in declared) {
            if (option.required && !parsed.provided(option.name)) {
                throw UsageError("missing required option --${option.name}")
            }
        }
        let required = command.positionalRequired()
        for (i in 0..positionals.size) {
            if (required[i] && i >= positionalIndex) {
                throw UsageError("missing required argument ${positionals[i]}")
            }
        }
    }
    ArgumentState(onlyPositionals, positionalIndex, None)
}

func splitInline(body: String): (String, Option<String>) {
    for (i in 0..body.size) {
        if (body[i] == 0x3D) { return (body[0..i], Some(body[i + 1..body.size])) }
    }
    (body, None)
}

func findLong(declared: Array<Spec>, name: String): Option<Spec> {
    for (option in declared) {
        if (option.name == name) { return Some(option) }
    }
    None
}

func findShort(declared: Array<Spec>, letter: Byte): Option<Spec> {
    for (option in declared) {
        match (option.short) {
            case Some(declaredLetter) =>
                if (declaredLetter == letter) { return Some(option) }
            case None => ()
        }
    }
    None
}

/* Usage text is derived from the declarations, so it cannot drift from them. */
public func usage(program: String, command: Command): String {
    let builder = StringBuilder()
    builder.append("Usage: ${program} ${command.name}")
    if (command.hasChildren) {
        builder.append(" <command>\n")
        if (command.help.size > 0) { builder.append("\n${command.help}\n") }
        builder.append("\nCommands:\n")
        for (child in command.subcommands()) {
            builder.append("  ${child.name}")
            if (child.help.size > 0) { builder.append("  ${child.help}") }
            builder.append("\n")
        }
        return builder.toString()
    }
    let declared = command.options()
    if (declared.size > 0) { builder.append(" [options]") }
    let names = command.positionalNames()
    let required = command.positionalRequired()
    var requiredThrough: Int64 = 0
    for (i in 0..names.size) {
        if (required[i]) { requiredThrough = i + 1 }
    }
    for (i in 0..names.size) {
        builder.append(if (i < requiredThrough) { " <${names[i]}>" } else { " [<${names[i]}>]" })
    }
    builder.append("\n")
    if (command.help.size > 0) { builder.append("\n${command.help}\n") }
    if (declared.size > 0) {
        builder.append("\nOptions:\n")
        for (option in declared) {
            builder.append("  ")
            match (option.short) {
                /* Spec validates the short option as a printable ASCII byte. */
                case Some(letter) => builder.append("-${String.fromUtf8([letter])}, ")
                case None => builder.append("    ")
            }
            builder.append("--${option.name}")
            if (option.takesValue) { builder.append(" <value>") }
            if (option.required) { builder.append(" (required)") }
            if (option.help.size > 0) { builder.append("\n        ${option.help}") }
            builder.append("\n")
        }
    }
    builder.toString()
}
