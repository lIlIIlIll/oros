// Adapted from Wirestack src/internal/transport/deadline_test.cj, d496a242 (Apache-2.0).
package oros.testing

import oros.concurrent.CancellationSource
import oros.io.IOOptions
import oros.time.{Clock, MonotonicInstant, WakeToken}
import std.unittest.*
import std.unittest.testmacro.*

private class BudgetClock <: Clock {
    let time = ManualClock()
    var samples = 0
    public func now(): MonotonicInstant { samples++; time.now() }
    public func scheduleWake(at: MonotonicInstant, action: () -> Unit): WakeToken {
        throw IllegalStateException("deriving a budget must not register an alarm")
    }
}

@Test
func relativeDeadlineReadsItsClockOnceAndNeverRestarts(): Unit {
    let clock = BudgetClock()
    let none = IOOptions()
    @Expect(none.remainingTime(clock).isNone()); @Expect(clock.samples, 0)
    let child = none.withTimeout(Duration.second, clock)
    @Expect(clock.samples, 1)
    @Expect(child.remainingTime(clock).getOrThrow(), Duration.second)
    clock.time.advance(250 * Duration.millisecond)
    @Expect(child.remainingTime(clock).getOrThrow(), 750 * Duration.millisecond)
    clock.time.advance(750 * Duration.millisecond)
    @Expect(child.remainingTime(clock).getOrThrow(), Duration.Zero)
    clock.time.advance(Duration.second)
    @Expect(child.remainingTime(clock).getOrThrow(), Duration.Zero)
    @Expect(clock.samples, 5)
}

@Test
func relativeDeadlinePreservesEarlierParentTokenAndRejectsForeignDomains(): Unit {
    let clock = BudgetClock(); let source = CancellationSource()
    let root = IOOptions(token: source.token)
    let _ = @AssertThrows[IllegalArgumentException](root.withTimeout(Duration.Zero - Duration.nanosecond, clock))
    @Expect(clock.samples, 0)
    let parent = root.withTimeout(Duration.second, clock)
    let _ = @AssertThrows[IllegalArgumentException](parent.withTimeout(Duration.Zero - Duration.nanosecond, clock))
    @Expect(clock.samples, 1)
    let zero = parent.withTimeout(Duration.Zero, clock)
    @Expect(zero.deadline.getOrThrow() < parent.deadline.getOrThrow())
    @Expect(zero.remainingTime(clock).getOrThrow(), Duration.Zero)
    let shorter = parent.withTimeout(250 * Duration.millisecond, clock)
    @Expect(shorter.remainingTime(clock).getOrThrow(), 250 * Duration.millisecond)
    @Expect(parent.withTimeout(Duration.second, clock).deadline == parent.deadline)
    @Expect(parent.withTimeout(Int64.Max * Duration.nanosecond, clock).deadline == parent.deadline)
    clock.time.advance(2 * Duration.second)
    @Expect(parent.withTimeout(Int64.Max * Duration.nanosecond, clock).deadline == parent.deadline)
    let other = ManualClock()
    let _ = @AssertThrows[IllegalArgumentException](parent.withTimeout(Duration.Zero, other))
    let _ = @AssertThrows[IllegalArgumentException](zero.remainingTime(other))
    source.cancel(); @Expect(shorter.token.isCancellationRequested); @Expect(zero.token.isCancellationRequested)
}
