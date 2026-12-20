package oros.glob

import oros.path.Path
import std.unittest.*
import std.unittest.testmacro.*

@Test
func matchesOriginalSegmentedPathsAndLiteralSpelling(): Unit {
    let exact = Glob("a/b")
    @Expect(exact.matches(Path("a/b")))
    @Expect(!exact.matches(Path("a/c")))
    @Expect(!exact.matches(Path("a/b/c")))
    @Expect(!exact.matches(Path("./a/b")))
    @Expect(!exact.matches(Path("a//b")))
    @Expect(Glob("").matches(Path("")))
    @Expect(!Glob("").matches(Path(".")))
    @Expect(Glob("A/b").matches(Path("A/b")))
    @Expect(!Glob("A/b").matches(Path("a/b")))
    @Expect(Glob("a\\?b").matches(Path("a?b")))
    @Expect(Glob("a\\*b").matches(Path("a*b")))
    @Expect(Glob("a\\[b").matches(Path("a[b")))
    @Expect(!Glob("**/b").matches(Path("/a/b")))
    @Expect(Glob("/**/b").matches(Path("/a/b")))
    @Expect(!Glob("/*").matches(Path("x/b")))
    @Expect(!Glob("a\\*b").matches(Path("aXYb")))
}

@Test
func matchesOneScalarAndCharacterClassesAndRanges(): Unit {
    let one = Glob("?.txt")
    @Expect(one.matches(Path("a.txt")))
    @Expect(one.matches(Path("中.txt")))
    @Expect(one.matches(Path("\u{20000}.txt")))
    @Expect(!one.matches(Path("ab.txt")))
    @Expect(!one.matches(Path(".txt")))
    @Expect(!one.matches(Path("a/b.txt")))
    let letters = Glob("[a-c]x")
    @Expect(letters.matches(Path("ax")))
    @Expect(letters.matches(Path("cx")))
    @Expect(!letters.matches(Path("dx")))
    let negated = Glob("[!a-c]x")
    @Expect(!negated.matches(Path("bx")))
    @Expect(negated.matches(Path("dx")))
    @Expect(negated.matches(Path("中x")))
    let caretNegated = Glob("[^a]x")
    @Expect(caretNegated.matches(Path("bx")))
    @Expect(!caretNegated.matches(Path("ax")))
    let escaped = Glob("[\\]a-]x")
    @Expect(escaped.matches(Path("]x")))
    @Expect(escaped.matches(Path("-x")))
    @Expect(escaped.matches(Path("ax")))
    let unicodeRange = Glob("[中-文]")
    @Expect(unicodeRange.matches(Path("中")))
    @Expect(unicodeRange.matches(Path("文")))
    @Expect(unicodeRange.matches(Path("国")))
    @Expect(!unicodeRange.matches(Path("龟")))
}

@Test
func matchesStarsInsideOneSegmentAndRecursiveDoubleStar(): Unit {
    let star = Glob("a*b*c")
    @Expect(star.matches(Path("abc")))
    @Expect(star.matches(Path("a中bc")))
    @Expect(!star.matches(Path("a/b/c")))
    @Expect(!star.matches(Path("xabc")))
    let all = Glob("*")
    @Expect(all.matches(Path("a.txt")))
    @Expect(all.matches(Path("")))
    @Expect(!all.matches(Path("a/b")))
    @Expect(all.matches(Path(".")))
    let recursive = Glob("src/**/test_?.cj")
    @Expect(recursive.matches(Path("src/test_a.cj")))
    @Expect(recursive.matches(Path("src/a/test_b.cj")))
    @Expect(recursive.matches(Path("src/a/b/c/test_c.cj")))
    @Expect(!recursive.matches(Path("src/a/b/c/test_ab.cj")))
    @Expect(!recursive.matches(Path("other/a/test_a.cj")))
    @Expect(Glob("**").matches(Path("")))
    @Expect(Glob("**").matches(Path("a/b/c")))
    @Expect(Glob("**/a").matches(Path("a")))
    @Expect(Glob("a/**").matches(Path("a")))
    @Expect(Glob("a/**").matches(Path("a/b/c")))
    @Expect(Glob("a/**").matches(Path("a/")))
    @Expect(!Glob("a**").matches(Path("a/b")))
    @Expect(Glob("a**").matches(Path("aXYb")))
    @Expect(Glob("**/*.cj").matches(Path("a/b/x.cj")))
    @Expect(Glob("**/*.cj").matches(Path("x.cj")))
}

@Test
func avoidsExponentialBacktrackingOnRepeatedStars(): Unit {
    let pattern = Glob("a*a*a*a*a*a*a*a*b")
    let text = String.fromUtf8(Array<Byte>(2000, repeat: b'a'))
    @Expect(!pattern.matches(Path(text + "c")))
    @Expect(pattern.matches(Path(text + "b")))
}

@Test
func rejectsMalformedPatternsAtConstruction(): Unit {
    for (bad in ["[", "[a", "[]", "[!]", "[^]", "a[", "a\\", "[z-a]", "[a-", "[\\", "[!a", "a/[b"]) {
        @ExpectThrows[IllegalArgumentException](Glob(bad))
    }
}
