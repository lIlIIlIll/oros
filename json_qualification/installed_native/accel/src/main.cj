package oros_installed_accel

import oros.json.*
import oros_json_native_accel.YJsonNativeAccel

private class FailingPrimitivesProvider <: JsonNativePrimitivesProviderV1 {
    FailingPrimitivesProvider(private let failure: OutOfMemoryError) {}

    public func identity(): String { "failing-primitives-fixture" }
    public func protocolVersion(): Int64 { 1 }
    public func abiVersion(): Int64 { 1 }
    public func activate(): Unit { throw Exception("failed primitives must not activate") }

    public func primitives(): JsonNativeAccelerationPrimitivesV1 { throw failure }
}

main(): Unit {
    // This size is rejected by the runtime before any allocation.
    let failure = try {
        let size = Array<Byte>(Int64.Max, repeat: 0).size
        throw IllegalStateException("expected an allocation Error, got ${size} bytes")
    } catch (error: OutOfMemoryError) { error }
    var sawFailure = false
    try {
        initializeYJsonAccelerationV1(FailingPrimitivesProvider(failure))
    } catch (error: Error) {
        sawFailure = refEq(error, failure)
    }
    if (!sawFailure) { throw Exception("provider failure must propagate unchanged") }
    YJsonNativeAccel.initialize()
    if (YJson.fromJson<UInt64>("18446744073709551615") != UInt64.Max) {
        throw Exception("standalone acceleration changed UInt64.Max")
    }
    println("PASS json-standalone-accel")
}
