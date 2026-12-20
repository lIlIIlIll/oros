package oros.random

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class SamplerTest {
    @TestCase
    func fixedSequencesMatchIndependentSplitMix64(): Unit {
        var zero = Sampler(0u64)
        for (expected in [5, 0, 9, 4, 7, 0]) {
            @Expect(zero.nextInt(10), expected)
        }
        var seeded = Sampler(42u64)
        for (expected in [3, 1, 8, 4, 0, 2, 5, 8]) {
            @Expect(seeded.nextInt(10), expected)
        }
        var large = Sampler(7u64)
        for (expected in [7191089600892374487, 309689372594955804, 7392729709960833539]) {
            @Expect(large.nextInt(Int64.Max), expected)
        }
        var prime = Sampler(7u64)
        for (expected in [554747637, 427130214, 502897936, 29311232, 78165165]) {
            @Expect(prime.nextInt(1000000007), expected)
        }
        var maxSeed = Sampler(0u64)
        for (expected in [7070836379803831728, 7960286522194355700, 487617019471545679, 8686239339925766637]) {
            @Expect(maxSeed.nextInt(Int64.Max), expected)
        }
    }

    @TestCase
    func rejectionPathIsUnbiasedAndDeterministic(): Unit {
        var sampler = Sampler(3u64)
        @Expect(sampler.nextInt(4611686018427387905), 3694763184872335751)
        @Expect(sampler.nextInt(4611686018427387905), 2084015055746161919)
        @Expect(sampler.nextInt(4611686018427387905), 2512858195355979525)
    }

    @TestCase
    func invalidBoundsAndCountsDoNotAdvance(): Unit {
        var sampler = Sampler(42u64)
        let _ = @AssertThrows[IllegalArgumentException](sampler.nextInt(0))
        let _ = @AssertThrows[IllegalArgumentException](sampler.nextInt(-1))
        @Expect(sampler.nextInt(10), 3)
        let items: Array<Int64> = [1, 2, 3]
        let _ = @AssertThrows[IllegalArgumentException](sampler.sample(items, -1))
        let _ = @AssertThrows[IllegalArgumentException](sampler.sample(items, 4))
        @Expect(sampler.nextInt(10), 1)
        @Expect(sampler.nextInt(1), 0)
    }

    @TestCase
    func shuffleAndSampleMatchFisherYatesAndPreserveInput(): Unit {
        var sampler = Sampler(0u64)
        let items: Array<Int64> = [10, 11, 12, 13, 14, 15, 16, 17]
        let original = items.clone()
        let shuffled = items.clone()
        sampler.shuffle(shuffled)
        @Expect(shuffled, [17, 12, 13, 10, 11, 15, 14, 16])
        @Expect(items, original)

        // Seed zero revisits displaced slots: drawing the original indices here would duplicate items.
        var partial = Sampler(0u64)
        @Expect(partial.sample(items, 7), [17, 12, 13, 10, 11, 15, 14])
        @Expect(items, original)

        var sample7 = Sampler(7u64)
        @Expect(sample7.sample(items, 3), [17, 14, 12])
        @Expect(items, original)
        var sample42 = Sampler(42u64)
        @Expect(sample42.sample(items, 3), [15, 16, 12])
        @Expect(items, original)

        var all = Sampler(42u64)
        let five: Array<Int64> = [0, 1, 2, 3, 4]
        @Expect(all.sample(five, 5), [3, 4, 2, 0, 1])
        @Expect(five, [0, 1, 2, 3, 4])
        @Expect(all.sample(five, 0).size, 0)
        var empty = Sampler(42u64)
        let none = Array<Int64>()
        empty.shuffle(none)
        @Expect(empty.sample(none, 0).size, 0)
        @Expect(empty.nextInt(10), 3)
    }
}
