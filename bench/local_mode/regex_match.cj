package oros_json_algorithms

import oros.json.JsonException
import std.convert.Parsable
import std.runtime.{getAllocatedHeapSize, getGCCount, isGCRunning}
import std.time.MonoTime

private const Limit: Int64 = 1000000

private func compilePattern(pattern: String): LinearRegex {
    LinearRegex.compile(pattern, LinearRegexBudget(Limit, "compile"))
}

// Every call starts with the same allowance. Include the actual work charged in the checksum.
private func sample(name: String, regex: LinearRegex, text: String, rounds: Int64, timed: Bool,
    expected!: Bool = true): Unit {
    let budget = LinearRegexBudget(Limit, "match")
    func batch(): Int64 {
        var steps: Int64 = 0
        for (_ in 0..rounds) {
            budget.reset()
            if (regex.find(text, budget, full: true) != expected) { throw IllegalStateException("Wrong ${name} result") }
            steps += Limit - budget.remaining
        }
        steps
    }
    let unit = if (timed) { "ns" } else { "heap-bytes" }
    for (iteration in 0..8) {
        let (steps, total) = if (timed) {
            let start = MonoTime.now()
            let charged = batch()
            (charged, (MonoTime.now() - start).toNanoseconds())
        } else {
            let cycles = getGCCount()
            if (isGCRunning()) { throw IllegalStateException("GC active at heap baseline") }
            let before = getAllocatedHeapSize()
            let charged = batch()
            let growth = getAllocatedHeapSize() - before
            if (growth < 0 || isGCRunning() || getGCCount() != cycles) {
                throw IllegalStateException("GC during ${name} heap sample")
            }
            (charged, growth)
        }
        if (iteration != 0) { println("${name}\t${rounds}\t${steps}\t${unit}\t${total}") }
    }
}

private func repeatedA(size: Int64): String { String.fromUtf8(Array<Byte>(size, repeat: b'a')) }

// a{n} emits one epsilon, n atoms and Accept. Vary work while holding the graph fixed.
private func sampleStates(name: String, timed: Bool): Unit {
    let parts = name.split("-")
    if (parts.size != 2 || (parts[0] != "hit" && parts[0] != "miss")) {
        throw IllegalArgumentException("Expected hit-STATES or miss-STATES")
    }
    let states = Int64.parse(parts[1])
    if (states < 4 || states > 10002) { throw IllegalArgumentException("Expected 4..10002 states") }
    let count = states - 2
    let hit = parts[0] == "hit"
    let text = if (hit) { repeatedA(count) } else { "b" }
    sample(name, compilePattern("a{${count}}"), text, 32768 / states, timed, expected: hit)
}

private func checkThreshold(): Unit {
    for (states in [255, 256, 257]) {
        let text = repeatedA(states - 2)
        let regex = compilePattern("a{${states - 2}}")
        let steps = 2 * states - 2
        let short = LinearRegexBudget(steps - 1, "match")
        try {
            let _ = regex.find(text, short, full: true)
            throw IllegalStateException("Accepted a short budget at ${states} states")
        } catch (e: JsonException) {
            if (e.code != "work_limit_exceeded") { throw e }
        }
        let exact = LinearRegexBudget(steps, "match")
        if (!regex.find(text, exact, full: true) || exact.remaining != 0) {
            throw IllegalStateException("Wrong recovery or charge at ${states} states")
        }
    }
    // 85 copies of two literals and a split, plus epsilon and Accept: 257 states.
    let search = compilePattern("(?:a|中){85}")
    let budget = LinearRegexBudget(Limit, "search")
    if (!search.find("!" + repeatedA(84) + "中", budget) || search.find(repeatedA(84), budget)) {
        throw IllegalStateException("Wrong search result across local frontier swaps")
    }
}

private func checkStateLimit(): Unit {
    // 8 * 8191 + 6 atoms, one repetition epsilon and Accept: exactly 65,536 states.
    let pattern = "(?:aaaaaaaa){8191}aaaaaa"
    let regex = compilePattern(pattern)
    let budget = LinearRegexBudget(131070, "match")
    if (!regex.find(repeatedA(65534), budget, full: true) || budget.remaining != 0) {
        throw IllegalStateException("Wrong maximum-state result or budget")
    }
    try {
        let _ = compilePattern(pattern + "a")
    } catch (e: JsonException) {
        if (e.code == "invalid_regex") { return }
        throw e
    }
    throw IllegalStateException("Accepted more than 65,536 states")
}

main(args: Array<String>) {
    if (args.size == 0 || args.size > 2 || (args.size == 2 && args[1] != "--time")) {
        throw IllegalArgumentException("Expected CASE [--time]")
    }
    let timed = args.size == 2
    let name = args[0]
    match (name) {
        case "literal" => sample(name, compilePattern("cat"), "cat", 8192, timed)
        case "branch" => sample(name, compilePattern("(?:ab|cd|中)+"), "ab中cd", 2048, timed)
        case "wide" => sample(name, compilePattern("a{256}"), repeatedA(256), 128, timed)
        case "early-miss" => sample(name, compilePattern("a{4096}"), "b", 16, timed, expected: false)
        case "long" => sample(name, compilePattern("^[a-z]+$"), repeatedA(65536), 2, timed)
        case "table" => sample(name, compilePattern("^cat$").forSchema(10000), "cat", 16384, timed)
        case "state-limit" =>
            checkThreshold()
            checkStateLimit()
        case _ => sampleStates(name, timed)
    }
}
