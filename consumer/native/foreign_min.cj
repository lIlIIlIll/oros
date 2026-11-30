foreign func oros_matrix_call_foreign(callback: CFunc<() -> Int32>): Int32

@C
func nativeCallback(): Int32 { 17 }

main(): Int64 {
    let value = spawn { unsafe { oros_matrix_call_foreign(nativeCallback) } }.get()
    eprintln("foreign result=${value}")
    if (value == 17) { 0 } else { 1 }
}
