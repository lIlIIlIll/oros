package oros_path_example

import oros.path.Path

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func expectIllegal(body: () -> Unit): Unit {
    try { body() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException("Expected IllegalArgumentException")
}

/* Each row mirrors the reviewed matrix: input, absolute, normalized, parent, fileName. */
func table(): Unit {
    let rows: Array<(String, Bool, String, Option<String>, Option<String>)> = [
        ("", false, "", None, None),
        ("/", true, "/", None, None),
        ("///", true, "/", None, None),
        ("//a", true, "/a", Some("//"), Some("a")),
        ("a/", false, "a", Some(""), Some("a")),
        (".", false, ".", Some(""), None),
        ("..", false, "..", Some(""), None),
        ("a/.", false, "a", Some("a"), None),
        ("a/..", false, ".", Some("a"), None),
        ("a/../b", false, "b", Some("a/.."), Some("b")),
        ("a/../../..", false, "../..", Some("a/../.."), None),
        ("../a", false, "../a", Some(".."), Some("a")),
        ("../../a", false, "../../a", Some("../.."), Some("a")),
        ("/../a", true, "/a", Some("/.."), Some("a")),
        ("/a/../../..", true, "/", Some("/a/../.."), None),
        ("a//b///", false, "a/b", Some("a"), Some("b")),
        ("a/./b", false, "a/b", Some("a/."), Some("b")),
        (".hidden", false, ".hidden", Some(""), Some(".hidden")),
        ("...", false, "...", Some(""), Some("...")),
        ("a\\b", false, "a\\b", Some(""), Some("a\\b")),
        ("C:/a", false, "C:/a", Some("C:"), Some("a")),
        ("目录/文件", false, "目录/文件", Some("目录"), Some("文件"))
    ]
    for ((text, absolute, normalized, parent, name) in rows) {
        let path = Path(text)
        require(path.toString() == text, "spelling changed: ${text}")
        require(path.isAbsolute() == absolute, "absolute flag wrong: ${text}")
        require(path.normalize().toString() == normalized, "normalize wrong: ${text}")
        let actualParent: Option<String> = match (path.parent) {
            case None => Option<String>.None
            case Some(p) => Some(p.toString())
        }
        require(actualParent == parent, "parent wrong: ${text}")
        require(path.fileName == name, "fileName wrong: ${text}")
        require(path.normalize().normalize() == path.normalize(), "normalize not idempotent: ${text}")
        require(path.normalize().isAbsolute() == absolute, "normalize changed absoluteness: ${text}")
    }
}

func joins(): Unit {
    let rows: Array<(String, String, String, String)> = [
        ("", "", "", ""),
        ("", "a", "a", "a"),
        ("a", "", "a", "a"),
        ("/", "a", "/a", "/a"),
        ("a/", "b/", "a/b/", "a/b"),
        ("a//", "b", "a//b", "a/b"),
        ("a", ".", "a/.", "a"),
        ("/a", "../b", "/a/../b", "/b"),
        ("a", "/b", "/b", "/b"),
        ("/a", "/b", "/b", "/b"),
        ("/a", "//b", "//b", "/b")
    ]
    for ((left, right, joined, normalized) in rows) {
        let result = Path(left).join(Path(right))
        require(result.toString() == joined, "join wrong: ${left} + ${right}")
        require(result.normalize().toString() == normalized, "joined normalization wrong: ${left} + ${right}")
    }
}

func manyComponents(): Unit {
    let source = StringBuilder()
    let expected = StringBuilder()
    for (_ in 0..256) {
        source.append("/目录/./drop/..")
        expected.append("/目录")
    }
    let normalized = Path(source.toString()).normalize()
    require(normalized.toString() == expected.toString(), "long normalized path changed components")
}

func validation(): Unit {
    expectIllegal({ => Path("a\u{0}b"); () })
    expectIllegal({ => Path("a\u{0}/../b"); () })
    for (accepted in [" ", "\t", "\n", "a*b?[c]", "a\\b", "你好"]) {
        require(Path(accepted).toString() == accepted, "accepted input changed: ${accepted}")
    }
}

func values(): Unit {
    require(Path("a") != Path("a/"), "trailing separator must differ")
    require(Path("a/../b") != Path("b"), "equality must not normalize")
    require(Path("") != Path("."), "empty and dot differ")
    require(Path("//a") != Path("/a"), "root spelling differs")
    require(Path("a") == Path("a"), "equal spellings differ")
    require(Path("a").hashCode() == Path("a").hashCode(), "equal hashes required")
    require(Path("目录") == Path("目录") && Path("a\u{00e9}") != Path("a\u{0065}\u{0301}"),
        "spellings must be exact, not Unicode-normalized")
}

main() {
    table()
    joins()
    manyComponents()
    validation()
    values()
    println("PASS path")
}
