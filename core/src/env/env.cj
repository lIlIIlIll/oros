package oros.env

import std.collection.{ArrayList, HashMap}
import std.env.{getHomeDirectory, getVariable, getVariables}

/// Reads one live process setting. Missing and empty values both return None.
/// No snapshot or caching; std.env errors (including a NUL in the name) propagate.
public func nonEmptyVariable(name: String): ?String {
    match (getVariable(name)) {
        case Some(value) where !value.isEmpty() => Some(value)
        case _ => None
    }
}

/// Expands only a leading `~` or `~/` with the live process home directory.
/// Other text is returned unchanged without querying the environment.
public func expandUserHome(text: String): String {
    if (text == "~") { return getHomeDirectory().toString() }
    if (text.size >= 2 && text[0] == 0x7E && text[1] == 0x2F) {
        return getHomeDirectory().toString() + text[1..]
    }
    text
}

/*
 * An environment is a value, not a global: `Environment` is a snapshot the
 * caller provides, so a test can run the same code with a deterministic view
 * and nothing here reads the process table implicitly.
 */
public class Environment {
    private let values: HashMap<String, String>

    /* Copies on construction: an environment is a snapshot, not a live view. */
    public init(values: HashMap<String, String>) {
        let snapshot = HashMap<String, String>()
        for ((key, value) in values) { snapshot[key] = value }
        this.values = snapshot
    }

    /* The process environment, read once at construction. */
    public static func current(): Environment {
        let snapshot = HashMap<String, String>()
        for ((key, value) in getVariables()) { snapshot[key] = value }
        Environment(snapshot)
    }

    /* An empty view: a caller must add what a program is allowed to see. */
    public static func empty(): Environment { Environment(HashMap<String, String>()) }

    public func get(name: String): Option<String> { values.get(name) }

    /* The empty string and an unset variable stay distinguishable by `get`. */
    public func getOr(name: String, fallback: String): String {
        match (values.get(name)) {
            case Some(value) => value
            case None => fallback
        }
    }

    public func contains(name: String): Bool { values.contains(name) }

    /* Returns a new view: an environment snapshot is never mutated in place. */
    public func extended(name: String, value: String): Environment {
        let copy = HashMap<String, String>()
        for ((key, existing) in values) { copy[key] = existing }
        copy[name] = value
        Environment(copy)
    }

    /* Sorted so callers can compare two views without hash order noise. */
    public func names(): Array<String> {
        let out = ArrayList<String>()
        for ((key, _) in values) { out.add(key) }
        /* Insertion sort: `oros.env` has no Oros production dependency by design. */
        let items = out.toArray()
        for (i in 1..items.size) {
            var j = i
            while (j > 0 && compareStrings(items[j - 1], items[j]) > 0) {
                let held = items[j]
                items[j] = items[j - 1]
                items[j - 1] = held
                j--
            }
        }
        items
    }
}

/*
 * One command-line invocation: the program name, then the arguments the caller
 * chose to pass. No splitting of a shell string happens here.
 */
public struct Args {
    public let program: String
    public let values: Array<String>

    public init(program: String, values: Array<String>) {
        this.program = program
        this.values = values
    }

    public static func from(argv: Array<String>): Args {
        if (argv.size == 0) { return Args("", Array<String>()) }
        Args(argv[0], argv.slice(1, argv.size - 1))
    }

    public prop size: Int64 { get() { values.size } }

    public operator func [](index: Int64): String { values[index] }

    public func toArray(): Array<String> { values.clone() }
}

/* Raised when a requested directory cannot be determined from this view. */
public class EnvError <: Exception {
    public init(message: String) { super(message) }
}

/*
 * Resolves a directory from an explicit environment view plus explicit
 * overrides. There is no hidden fallback to the process: a missing entry is an
 * error the caller must handle, which is what makes the result testable.
 */
public func directory(view: Environment, name: String): String {
    match (view.get(name)) {
        case Some(value) =>
            if (value.size == 0) { throw EnvError("${name} is empty") }
            value
        case None => throw EnvError("${name} is not set")
    }
}

/* Lexicographic compare as Int64, so callers can sort names deterministically. */
func compareStrings(left: String, right: String): Int64 {
    match (left.compare(right)) {
        case Ordering.LT => -1
        case Ordering.GT => 1
        case Ordering.EQ => 0
    }
}

/* Splits a search path on ':' and drops empty entries. */
public func searchPath(value: String): Array<String> {
    let out = ArrayList<String>()
    var start: Int64 = 0
    for (i in 0..value.size) {
        if (value[i] == 0x3A) {
            if (i > start) { out.add(value[start..i]) }
            start = i + 1
        }
    }
    if (value.size > start) { out.add(value[start..value.size]) }
    out.toArray()
}
