package oros_installed_accel

import oros.json.*
import oros_json_native_accel.JsonNativeAccel
import std.runtime.blackBox

private class FailingPrimitivesProvider <: JsonNativePrimitivesProviderV1 {
    FailingPrimitivesProvider(private let failure: OutOfMemoryError) {}

    public func identity(): String { "failing-primitives-fixture" }
    public func protocolVersion(): Int64 { 1 }
    public func abiVersion(): Int64 { 1 }
    public func activate(): Unit { throw Exception("failed primitives must not activate") }

    public func primitives(): JsonNativeAccelerationPrimitivesV1 { throw failure }
}

main(): Unit {
    // Keep the allocation observable: -O2 can fold a size-only read to Int64.Max.
    let failure = try {
        let size = blackBox(Array<Byte>(Int64.Max, repeat: 0)).size
        throw IllegalStateException("expected an allocation Error, got ${size} bytes")
    } catch (error: OutOfMemoryError) { error }
    var sawFailure = false
    try {
        initializeJsonAccelerationV1(FailingPrimitivesProvider(failure))
    } catch (error: Error) {
        sawFailure = refEq(error, failure)
    }
    if (!sawFailure) { throw Exception("provider failure must propagate unchanged") }
    JsonNativeAccel.initialize()
    if (Json.fromJson<UInt64>("18446744073709551615") != UInt64.Max) {
        throw Exception("standalone acceleration changed UInt64.Max")
    }
    println("PASS json-standalone-accel")
}
