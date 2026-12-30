package oros.cli

import std.collection.{ArrayList, HashSet}

/**
 * 按声明顺序补全当前词元，调用方负责插入和转义。
 *
 * @param command 作为补全入口的命令树。
 * @param args 已完成的词元，不含程序名和当前词元。
 * @param prefix 当前词元前缀，默认空串。
 * @param maxCandidates 最多返回的不同候选数，默认 64。
 * @return 去重的字面替换候选；已完成语法无效或上限为零时为空。
 * @throws IllegalArgumentException 候选上限为负。
 */
public func complete(command: Command, args: Array<String>, prefix!: String = "",
    maxCandidates!: Int64 = 64): Array<String> {
    if (maxCandidates < 0) { throw IllegalArgumentException("negative completion limit") }
    if (maxCandidates == 0) { return Array<String>() }
    try {
        let (selected, start) = selectCommand(command, args)
        let out = CompletionList(maxCandidates)
        if (selected.hasChildren) {
            for (child in selected.subcommands()) {
                if (out.isFull) { break }
                out.add(child.name, prefix)
            }
        } else {
            completeLeaf(selected, scanArguments(selected, args, start), prefix, out)
        }
        out.snapshot()
    } catch (_: UsageError) {
        Array<String>()
    }
}

private func completeLeaf(command: Command, state: ArgumentState, prefix: String, out: CompletionList): Unit {
    if (let Some(option) <- state.pending) {
        out.addValues(command.choicesForOption(option.name), prefix)
        return
    }
    if (state.onlyPositionals) {
        out.addValues(command.choicesForPositional(state.nextPositional), prefix)
        return
    }
    let declared = command.options()
    if (prefix.startsWith("--")) {
        let (name, value) = splitInline(prefix[2..prefix.size])
        if (let Some(partial) <- value) {
            if (let Some(option) <- findLong(declared, name)) {
                if (option.takesValue) {
                    out.addValues(command.choicesForOption(option.name), partial, head: "--${name}=")
                }
            }
            return
        }
    } else if (prefix.size > 2 && prefix[0] == 0x2D) {
        if (let Some(option) <- findShort(declared, prefix[1])) {
            if (option.takesValue) {
                out.addValues(command.choicesForOption(option.name), prefix[2..prefix.size], head: prefix[0..2])
            }
        }
        return
    }
    for (option in declared) {
        if (out.isFull) { return }
        out.add("--${option.name}", prefix)
        if (!out.isFull) {
            if (let Some(letter) <- option.short) { out.add("-${String.fromUtf8([letter])}", prefix) }
        }
    }
    if (let Some(values) <- command.choicesForPositional(state.nextPositional)) {
        for (value in values) {
            if (out.isFull) { return }
            if (value.size < 2 || !value.startsWith("-")) { out.add(value, prefix) }
        }
    }
}

private class CompletionList {
    private let limit: Int64
    private let seen = HashSet<String>()
    private let candidates = ArrayList<String>()

    init(limit: Int64) { this.limit = limit }

    prop isFull: Bool { get() { candidates.size == limit } }

    func add(value: String, prefix: String): Unit {
        if (value.startsWith(prefix) && !seen.contains(value)) {
            seen.add(value)
            candidates.add(value)
        }
    }

    func addValues(values: Option<Array<String>>, prefix: String, head!: String = ""): Unit {
        if (let Some(items) <- values) {
            for (value in items) {
                if (isFull) { return }
                if (value.startsWith(prefix)) { add(if (head.isEmpty()) { value } else { head + value }, "") }
            }
        }
    }

    func snapshot(): Array<String> { candidates.toArray() }
}
