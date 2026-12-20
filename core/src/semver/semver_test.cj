package oros.semver

import std.unittest.*
import std.unittest.testmacro.*

@Test
func parsesStrictGrammarAndPreservesOriginalText(): Unit {
    let cases = ["0.0.0", "1.2.3", "10.20.30", "1.0.0-alpha", "1.0.0-0.3.7",
        "1.0.0-x.7.z.92", "1.0.0-alpha+001", "1.0.0+20130313144700",
        "1.0.0-beta+exp.sha.5114f85", "1.0.0--", "999999999999999999999999999999.2.3"]
    for (text in cases) {
        @Expect(SemVer.parse(text).toString(), text)
    }
    let bad = ["", "1", "1.2", "1.2.3.", ".1.2", "1..2", "01.2.3", "1.02.3", "1.2.03",
        "1.2.3-", "1.2.3+", "1.2.3-01", "1.2.3+a+b", "1.2.3-a..b", "1.2.3-a.b+c..d",
        "1.2.3 a", "v1.2.3", "1.2.3-alpha_build", "1.2.3\n", "1.2.3-ä", ".1.2.3", "1.2.3.4"]
    for (text in bad) {
        @ExpectThrows[IllegalArgumentException](SemVer.parse(text))
    }
}

@Test
func comparesPrecedenceWithoutNarrowingNumericIdentifiers(): Unit {
    let ordered = [
        "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta",
        "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0"
    ]
    for (i in 0..ordered.size) {
        for (j in 0..ordered.size) {
            let left = SemVer.parse(ordered[i])
            let right = SemVer.parse(ordered[j])
            let expected = if (i < j) { -1 } else if (i > j) { 1 } else { 0 }
            @Expect(left.comparePrecedence(right), expected)
        }
    }
    let hugeA = SemVer.parse("999999999999999999999999999999.0.0")
    let hugeB = SemVer.parse("1000000000000000000000000000000.0.0")
    @Expect(hugeA.comparePrecedence(hugeB), -1)
    @Expect(SemVer.parse("1.0.0-999999999999999999999999999999").comparePrecedence(
        SemVer.parse("1.0.0-1000000000000000000000000000000")), -1)
    @Expect(SemVer.parse("1.0.0-2").comparePrecedence(SemVer.parse("1.0.0-10")), -1)
    @Expect(SemVer.parse("1.0.0-1").comparePrecedence(SemVer.parse("1.0.0-a")), -1)
    @Expect(SemVer.parse("1.0.0-a").comparePrecedence(SemVer.parse("1.0.0-1")), 1)
}

@Test
func ignoresBuildMetadataInPrecedenceAndRange(): Unit {
    let a = SemVer.parse("1.2.3-alpha+build.1")
    let b = SemVer.parse("1.2.3-alpha+build.999")
    @Expect(a.comparePrecedence(b), 0)
    @Expect(b.comparePrecedence(a), 0)
    @Expect(a.toString(), "1.2.3-alpha+build.1")
    @Expect(b.toString(), "1.2.3-alpha+build.999")
    let lower = SemVer.parse("1.2.3-alpha+low")
    let upper = SemVer.parse("1.2.3+build")
    @Expect(a.inRange(lower, upper))
    @Expect(SemVer.parse("1.2.3-alpha+other").inRange(lower, upper))
    @Expect(!SemVer.parse("1.2.3").inRange(lower, upper))
}

@Test
func enforcesHalfOpenRangeAndRejectsReversedBounds(): Unit {
    let lower = SemVer.parse("1.2.3")
    let upper = SemVer.parse("2.0.0")
    @Expect(SemVer.parse("1.2.3").inRange(lower, upper))
    @Expect(SemVer.parse("1.2.4").inRange(lower, upper))
    @Expect(SemVer.parse("1.9.9").inRange(lower, upper))
    @Expect(!SemVer.parse("1.2.2").inRange(lower, upper))
    @Expect(!SemVer.parse("2.0.0").inRange(lower, upper))
    @Expect(!SemVer.parse("2.0.0").inRange(lower, lower))
    @ExpectThrows[IllegalArgumentException](
        SemVer.parse("1.5.0").inRange(SemVer.parse("2.0.0"), SemVer.parse("1.0.0")))
    @Expect(!SemVer.parse("2.0.0").inRange(SemVer.parse("2.0.0+a"), SemVer.parse("2.0.0+b")))
}
