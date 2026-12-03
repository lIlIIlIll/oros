package io_error_kind_negative

import oros.io.{IOException, IOErrorKind}

func invalidProgressForm(raw: Int32): IOException {
    IOException(raw, 3, nativeStatus: 5)
}

func invalidMessageForm(raw: Int32): IOException {
    IOException(raw, "unclassified", transferred: 3)
}

func invalidIntegerRead(error: IOException): Int32 {
    error.kind
}

func invalidMixedComparison(raw: Int32): Bool {
    IOErrorKind.Busy == raw
}
