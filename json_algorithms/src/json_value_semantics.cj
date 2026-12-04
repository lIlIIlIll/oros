/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import oros.serialization.ExactNumber

func jsonNodesEquivalent(left: JsonValueView, right: JsonValueView): Bool {
    if (left.kind() != right.kind()) { return false }
    match (left.kind()) {
        case JsonKind.Null => true
        case JsonKind.Boolean => left.asBool() == right.asBool()
        case JsonKind.String => left.asString() == right.asString()
        case JsonKind.Number => jsonNumbersEquivalent(left, right)
        case JsonKind.Array =>
            if (left.size() != right.size()) { return false }
            for (index in 0..left.size()) {
                if (!jsonNodesEquivalent(left.element(index).getOrThrow(),
                    right.element(index).getOrThrow())) { return false }
            }
            true
        case JsonKind.Object =>
            if (left.size() != right.size()) { return false }
            for (index in 0..left.size()) {
                let key = left.memberName(index)
                match (right.member(key)) {
                    case Some(other) => if (!jsonNodesEquivalent(left.memberValue(index), other)) { return false }
                    case None => return false
                }
            }
            true
    }
}

private func jsonNumbersEquivalent(left: JsonValueView, right: JsonValueView): Bool {
    jsonExactNumber(left).getOrThrow().compare(jsonExactNumber(right).getOrThrow()) == Ordering.EQ
}

func jsonExactNumber(value: JsonValueView): Option<ExactNumber> {
    if (value.kind() != JsonKind.Number) { return None }
    Some(ExactNumber(value.asNumberText()))
}
