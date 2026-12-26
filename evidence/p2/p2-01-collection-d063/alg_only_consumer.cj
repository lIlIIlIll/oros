import oros.algorithm.{groupBy, countBy, distinct, union, intersect, difference}
main() {
    let words: Array<String> = ["x1", "y1", "x2"]
    let g = groupBy(words, { s: String => s[0..1] })
    let c = countBy(words, { s: String => s[0..1] })
    let nums: Array<Int64> = [1, 2, 1]
    if (g.size != 2 || c[0][1] != 2 || distinct(nums) != [1, 2] ||
        union(nums, [3]) != [1, 2, 3] || intersect(nums, [2]) != [2] || difference(nums, [2]) != [1]) {
        throw Exception("alg-only failed")
    }
    println("PASS alg-only-combined")
}
