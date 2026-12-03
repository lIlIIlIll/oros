package oros.concurrent

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func scopeRegistrationErrorForTest(): OutOfMemoryError {
    try {
        let bytes = Array<Byte>(Int64.Max, repeat: 0).size
        throw IllegalStateException("Expected registration Error; allocated ${bytes} bytes")
    } catch (error: OutOfMemoryError) {
        error
    }
}

@When[test]
@Test
func retirementRegistrationErrorUnregistersScope(): Unit {
    let expected = scopeRegistrationErrorForTest()
    let settled = spawnScoped {
        let scope = TaskScope.current().getOrThrow()
        scope.requestCancel()
        let stops = Array<Int64>(1, repeat: 0)
        scope.failNextRetirementRegistrationForTest(expected)
        let preserved = try {
            scope.registerRetirement({ => stops[0]++ })
            false
        } catch (error: Error) {
            refEq(error, expected)
        } catch (_: Exception) {
            false
        }
        let before = stops[0]
        let live = scope.registerRetirement({ => stops[0]++ })
        live.retired()
        preserved && before == 0 && stops[0] == 1
    }.await()
    if (!settled) {
        throw IllegalStateException("TaskScope did not preserve its registration Error")
    }
}

@When[test]
@Test
func permitAllocationCannotSpendAnUnreturnedSlot(): Unit {
    let expected = scopeRegistrationErrorForTest()
    for (blocking in [false, true]) {
        let limiter = Limiter(1)
        limiter.failNextPermitForTest(expected)
        let preserved = try {
            if (blocking) { limiter.acquire().close() } else { limiter.tryAcquire().getOrThrow().close() }
            false
        } catch (error: Error) { refEq(error, expected) }
        if (!preserved || limiter.available != 1) { throw IllegalStateException("Failed allocation spent a permit") }
        let live = limiter.tryAcquire().getOrThrow()
        if (limiter.tryAcquire().isSome()) { throw IllegalStateException("Recovered slot counted twice") }
        live.close()
        if (limiter.available != 1) { throw IllegalStateException("Recovered slot was not returned") }
    }
}
