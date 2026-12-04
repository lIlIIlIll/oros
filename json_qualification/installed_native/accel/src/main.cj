package oros_installed_accel

import oros.json.YJson
import oros_json_native_accel.YJsonNativeAccel

main(): Unit {
    YJsonNativeAccel.initialize()
    if (YJson.fromJson<UInt64>("18446744073709551615") != UInt64.Max) {
        throw Exception("standalone acceleration changed UInt64.Max")
    }
    println("PASS json-standalone-accel")
}
