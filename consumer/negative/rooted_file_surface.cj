package rooted_file_surface

import oros.bytes.ByteView
import oros.io.{OperationRequest, ProviderReadOnlyFile, SeekFrom}

func requiresUnsupportedFileFacets(file: ProviderReadOnlyFile): Unit {
    file.write(ByteView("x"))
    file.seek(SeekFrom.Begin(0))
    let _ = OperationRequest.OpenBeneath
}
