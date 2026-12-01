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
        scope.failNextRetirementRegistrationForTest(expected)
        try {
            scope.registerRetirement({ => () })
            false
        } catch (error: Error) {
            refEq(error, expected)
        } catch (_: Exception) {
            false
        }
    }.await()
    if (!settled) {
        throw IllegalStateException("TaskScope did not preserve its registration Error")
    }
}
