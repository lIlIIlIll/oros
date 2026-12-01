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
        this.name = name
        this.short = short
        this.takesValue = takesValue
        this.required = required
        this.help = help
    }
}

/* One declared subcommand: its own options plus positional names. */
public class Command {
    public let name: String
    public let help: String
    private let specs = ArrayList<Spec>()
    private let positionals = ArrayList<String>()
    private let requiredPositionals: ArrayList<Bool> = ArrayList<Bool>()

    public init(name: String, help!: String = "") {
        if (name.size == 0 || name.startsWith("-")) {
            throw IllegalArgumentException("command name must be non-empty without a dash")
        }
        this.name = name
        this.help = help
    }

    public func option(name: String, short!: Option<Byte> = None, takesValue!: Bool = true,
        required!: Bool = false, help!: String = ""): Command {
        specs.add(Spec(name, short: short, takesValue: takesValue, required: required, help: help))
        this
    }

    public func positional(name: String, required!: Bool = false): Command {
        positionals.add(name)
        requiredPositionals.add(required)
        this
    }

    public func options(): Array<Spec> { specs.toArray() }

    public func positionalNames(): Array<String> { positionals.toArray() }

    public func positionalRequired(): Array<Bool> { requiredPositionals.toArray() }
}

/* The parsed form of one command invocation. */
public class Match {
    private let command: Command
    private let values = HashMap<String, String>()
    private let flags = HashMap<String, Bool>()
    private let args = ArrayList<String>()

    init(command: Command) { this.command = command }

    func setValue(name: String, value: String): Unit { values[name] = value }

    func setFlag(name: String): Unit { flags[name] = true }

    func addPositional(value: String): Unit { args.add(value) }

    public prop commandName: String { get() { command.name } }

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
    let result = Match(command)
    let declared = command.options()
    let positionals = command.positionalNames()
    let required = command.positionalRequired()
    var position: Int64 = 0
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
                                throw UsageError("--${name} requires a value", token: Some(token))
                            }
                            let next = args[position]
                            position++
                            next
                    }
                    result.setValue(found.name, value)
                } else {
                    if (inline.isSome()) {
                        throw UsageError("--${name} does not take a value", token: Some(token))
                    }
                    result.setFlag(found.name)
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
                            result.setValue(found.name, token[2..token.size])
                        } else {
                            if (position >= args.size) {
                                throw UsageError("option requires a value", token: Some(token))
                            }
                            let value = args[position]
                            position++
                            result.setValue(found.name, value)
                        }
                    } else {
                        if (token.size > 2) {
                            throw UsageError("combined short flags are not supported", token: Some(token))
                        }
                        result.setFlag(found.name)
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
        result.addPositional(token)
        positionalIndex++
    }
    /* Required checks run after the scan so the message names the missing item. */
    for (option in declared) {
        if (option.required && !result.provided(option.name)) {
            throw UsageError("missing required option --${option.name}")
        }
    }
    for (i in 0..positionals.size) {
        if (required[i] && i >= positionalIndex) {
            throw UsageError("missing required argument ${positionals[i]}")
        }
    }
    result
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
    if (command.options().size > 0) { builder.append(" [options]") }
    for (name in command.positionalNames()) { builder.append(" <${name}>") }
    builder.append("\n")
    if (command.help.size > 0) { builder.append("\n${command.help}\n") }
    let declared = command.options()
    if (declared.size > 0) {
        builder.append("\nOptions:\n")
        for (option in declared) {
            builder.append("  ")
            match (option.short) {
                /*
                 * A short name is one byte by construction, so this decoding is
                 * safe here; multi-byte tokens are only echoed as whole tokens.
                 */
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
