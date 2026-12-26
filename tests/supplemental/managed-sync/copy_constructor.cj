package copy_constructor_negative

import oros.bytes.ByteView
import oros.io.{CopyException, IOErrorKind}

func fabricated(): CopyException {
    CopyException(IOErrorKind.Other, "", readBytes: 2, writtenBytes: 1, pending: ByteView("b"))
}
