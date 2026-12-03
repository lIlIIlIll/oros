package oros_sync_example

import oros.io.{IOErrorKind, IOException}

/* No wildcard: an external client can exhaustively handle precisely these twelve cases. */
private func expectedCode(kind: IOErrorKind): Int32 {
    match (kind) {
        case Closed => -3
        case UnexpectedEof => -6
        case WriteZero => -7
        case InvalidData => -8
        case LimitExceeded => -9
        case Interrupted => -10
        case TimedOut => -2
        case Cancelled => -1
        case Busy => -4
        case BrokenPipe => -11
        case Faulted => -12
        case Other => -5
    }
}

func checkTypedErrors(): Unit {
    for (code in -12i32..= -1i32) {
        let kind = IOErrorKind.fromStatusCode(code)
        let error = IOException(kind, "read failure", transferred: 3)
        require(expectedCode(error.kind) == code && error.kind.statusCode == code && error.transferred == 3,
            "wrong public error class or diagnostic code for ${code}")
    }
    require(IOErrorKind.fromStatusCode(5) == IOErrorKind.Other && IOErrorKind.fromStatusCode(-99) == IOErrorKind.Other,
        "unknown provider status was exposed as a new error class")
    let cause = IllegalStateException("original")
    let supplied: Array<Exception> = [cause]
    let error = IOException(IOErrorKind.Interrupted, 2, nativeStatus: 4, causes: supplied)
    supplied[0] = error
    error.causes[0] = error
    require(error.kind == IOErrorKind.Interrupted && error.nativeStatus == 4 && error.transferred == 2 &&
        refEq(error.causes[0], cause) && error.message.contains("I/O status -10"),
        "typed construction discarded the raw diagnostics or exposed the cause array")
    println("[sync] typed-errors cases=12 native=4 original-cause=retained")
}
