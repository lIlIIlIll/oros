package oros.cli

import oros.text.parse.{ParseError, integer}
import std.collection.{ArrayList, HashMap}

/*
 * A small, explicit command line. Arguments always come from a caller-provided
 * array: nothing here reads the process argv implicitly, so a test drives the
 * same code path as production and the result is fully determined by inputs.
 */

/**
 * 描述一个长选项、可选的短别名以及取值和必填规则。
 */
public class Spec {
    /**
     * 标识选项并用于查询解析结果。
     *
     * @return 不含前导双连字符的长名称。
     */
    public let name: String
    /**
     * 指定单字节短别名。
     *
     * @return 可见 ASCII 字节，未配置时为 None。
     */
    public let short: Option<Byte>
    /**
     * 区分取值选项与开关。
     *
     * @return 需要提供选项值时为 true。
     */
    public let takesValue: Bool
    /**
     * 说明能否省略此选项。
     *
     * @return 必须显式提供时为 true。
     */
    public let required: Bool
    /**
     * 为用法文本提供选项说明。
     *
     * @return 声明时的帮助文本。
     */
    public let help: String

    /**
     * 校验选项名并记录解析规则。
     *
     * @param name 非空、不以连字符开头且不含等号的长名。
     * @param short 可见 ASCII 字节，不能为连字符，默认 None。
     * @param takesValue 是否要求值，默认 true。
     * @param required 是否必须出现，默认 false。
     * @param help 帮助文字，默认空串。
     * @throws IllegalArgumentException 长名或短别名不合法。
     */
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

/**
 * 构建命令树，分支只能声明子命令，叶子可声明选项和位置参数。
 */
public class Command {
    /**
     * 标识命令树中的节点。
     *
     * @return 用于精确选择该命令的名称。
     */
    public let name: String
    /**
     * 说明该命令的用途。
     *
     * @return 声明时的帮助文本。
     */
    public let help: String
    private let specs = ArrayList<Spec>()
    private let positionals = ArrayList<String>()
    private let requiredPositionals: ArrayList<Bool> = ArrayList<Bool>()
    private let children = ArrayList<Command>()
    private var parent: Option<Command> = None
    private var valueChoices: Option<HashMap<String, Array<String>>> = None
    private var operandChoices: Option<HashMap<Int64, Array<String>>> = None

    /**
     * 创建尚无参数和子命令的节点。
     *
     * @param name 非空且不以连字符开头的命令名。
     * @param help 命令说明，默认空串。
     * @throws IllegalArgumentException 名称为空或以连字符开头。
     */
    public init(name: String, help!: String = "") {
        if (name.size == 0 || name.startsWith("-")) {
            throw IllegalArgumentException("command name must be non-empty without a dash")
        }
        this.name = name
        this.help = help
    }

    /**
     * 向叶命令追加一个选项。
     *
     * @param name 符合 Spec 规则的长名。
     * @param short 可选短别名，默认 None。
     * @param takesValue 是否要求值，默认 true。
     * @param required 是否必须出现，默认 false。
     * @param help 选项说明，默认空串。
     * @return 当前命令，便于继续声明。
     * @throws IllegalArgumentException 已有子命令，或名称不合法或重复。
     */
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

    /**
     * 按顺序声明一个位置参数。
     *
     * @param name 用法中显示的参数名称。
     * @param required 是否必须提供到该位置，默认 false。
     * @return 当前命令，便于继续声明。
     * @throws IllegalArgumentException 已有子命令。
     */
    public func positional(name: String, required!: Bool = false): Command {
        requireLeaf()
        positionals.add(name)
        requiredPositionals.add(required)
        this
    }

    /**
     * 列出当前节点的选项，不递归子命令。
     *
     * @return 按声明顺序排列的选项数组快照。
     */
    public func options(): Array<Spec> { specs.toArray() }

    /**
     * 列出位置参数的显示名称。
     *
     * @return 按位置排列的名称数组快照。
     */
    public func positionalNames(): Array<String> { positionals.toArray() }

    /**
     * 列出位置参数的必填规则。
     *
     * @return 与 positionalNames 一一对应的布尔数组快照。
     */
    public func positionalRequired(): Array<Bool> { requiredPositionals.toArray() }

    /**
     * 挂接直接子命令，保留传入节点本身。
     *
     * @param command 尚无父节点的子命令。
     * @return 当前父命令。
     * @throws IllegalArgumentException 已有选项或位置参数、同名子命令、形成环或节点已有父级。
     */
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

    /**
     * 列出当前节点的直接子命令。
     *
     * @return 按声明顺序复制的数组，命令对象仍共享。
     */
    public func subcommands(): Array<Command> { children.toArray() }

    /**
     * 替换选项值的补全提示，不限制解析时可接受的值。
     *
     * @param name 已声明的取值选项长名。
     * @param values 按候选顺序复制的字面量数组。
     * @return 当前命令。
     * @throws IllegalArgumentException 未声明此选项或它不接受值。
     */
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

    /**
     * 替换指定位置的补全提示，不限制解析时可接受的值。
     *
     * @param index 从零开始的位置参数序号。
     * @param values 按候选顺序复制的字面量数组。
     * @return 当前命令。
     * @throws IllegalArgumentException 位置序号越界。
     */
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

/**
 * 保存一次调用选择的命令路径、选项和位置参数。
 */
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

    /**
     * 标识实际执行的叶命令。
     *
     * @return 命令路径中最后一个名称。
     */
    public prop commandName: String { get() { command.name } }

    /**
     * 复制从解析入口到叶命令的路径。
     *
     * @return 含入口名称和各级子命令名的新数组。
     */
    public func commandPath(): Array<String> { route.clone() }

    /**
     * 按长名查找选项的原始文本。
     *
     * @param name 不带前导连字符的选项名。
     * @return 最后提供的值；未提供或为开关时为 None。
     */
    public func text(name: String): Option<String> { values.get(name) }

    /**
     * 将完整选项值解析为 64 位整数。
     *
     * @param name 不带前导连字符的选项名。
     * @return 解析出的整数，无值时为 None。
     * @throws UsageError 文本不是完整的有效整数。
     */
    public func integer(name: String): Option<Int64> {
        match (values.get(name)) {
            case Some(raw) => Some(int64Value(raw, name))
            case None => None
        }
    }

    /**
     * 读取开关或严格解析小写布尔文本。
     *
     * @param name 不带前导连字符的选项名。
     * @return 开关出现或值为 true 时为真，缺失时为假。
     * @throws UsageError 已提供的文本不是 true 或 false。
     */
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

    /**
     * 按序号读取一个位置参数。
     *
     * @param index 从零开始的序号。
     * @return 相应文本，负数或越界时为 None。
     */
    public func positional(index: Int64): Option<String> {
        if (index < 0 || index >= args.size) { return None }
        Some(args[index])
    }

    /**
     * 复制全部已提供的位置参数。
     *
     * @return 按输入顺序排列的文本数组。
     */
    public func positionals(): Array<String> { args.toArray() }

    /**
     * 检查选项是否显式出现，区分缺失与布尔假值。
     *
     * @param name 不带前导连字符的长名。
     * @return 提供了值或开关时为 true。
     */
    public func provided(name: String): Bool { values.contains(name) || flags.contains(name) }
}

/**
 * 表示命令行语法、必填项或取值转换错误。
 */
public class UsageError <: Exception {
    /**
     * 辅助定位导致错误的参数。
     *
     * @return 语法错误时通常为原始参数，类型转换失败时为选项值文本。例如 `--count=abc` 的整数转换失败返回 `Some("abc")`。无法定位时为 `None`。
     */
    public let token: Option<String>

    /**
     * 用诊断和可选词元描述用法错误。
     *
     * @param message 面向调用者的错误说明。
     * @param token 出错词元，默认 None。
     */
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

/**
 * 依次选择子命令再解析叶参数；支持 `--name=value`，用 `--` 终止选项识别，不支持合并短开关。
 *
 * @param command 作为解析入口的命令树。
 * @param args 不含程序名的完整参数列表。
 * @return 叶命令及其路径和参数，重复取值选项保留最后的值。
 * @throws UsageError 子命令、选项或参数无效，或缺少必填项。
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

/**
 * 根据声明生成命令用法，不输出到终端。
 *
 * @param program 显示在用法行中的程序名。
 * @param command 需要展示的命令节点。
 * @return 包含参数提示和帮助信息的文本。
 */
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
