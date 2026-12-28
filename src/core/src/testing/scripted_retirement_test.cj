package oros.testing

@When[test]
import oros.io.{EngineLimits, ProviderEngine}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func scriptedAdapterFailureDoesNotCommitAnAttachment(): Unit {
    let expected = try {
        let size = blackBox(Array<Byte>(Int64.Max, repeat: 0)).size
        throw IllegalStateException("Expected allocation rejection, got ${size}")
    } catch (error: OutOfMemoryError) { error }
    let engine = ProviderEngine(EngineLimits(4096, 1, 1), ManualClock())
    let binding = ScriptedRetirementBinding([0x61])
    let caps = scriptedRetirementCapabilities(8)
    try {
        binding.failNextAdapterAllocationForTest(expected)
        let preserved = try { engine.bindStream(binding, caps); false } catch (error: Error) { refEq(expected, error) }
        @Expect(preserved && binding.stage == RetirementStage.Ready && !binding.hostHeld)
        let views = engine.bindStream(binding, caps)
        @Expect(binding.stage == RetirementStage.Attached && !views.direct.isClosed())
    } finally { engine.shutdown() }
}
