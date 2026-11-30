package budget_negative

import oros.concurrent.CancellationToken
import oros.io.{AdmittedRequest, CallContext, Direction, ProviderHost, SlotKey}

func alter(request: AdmittedRequest): Unit {
    request.nativeBytes = 0
}

func readmit(host: ProviderHost, request: AdmittedRequest): Unit {
    host.admit(request)
}

func fabricate(request: AdmittedRequest): AdmittedRequest {
    AdmittedRequest(request.admission, request.request, 0)
}

/* A provider cannot build a caller context: suspendability is the host's verdict. */
func forgeContext(slot: SlotKey): CallContext {
    CallContext(1, CancellationToken.none, slot, Direction.Read, false)
}
