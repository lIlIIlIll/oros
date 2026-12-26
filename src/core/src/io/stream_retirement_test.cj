package oros.io

@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.time.SystemClock
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class StreamReleaseDiagnosticBinding <: ProviderBinding & AttachedProvider {
    private let confirmsEndpoint: Bool
    private var host: ?ProviderHost = None

    init(confirmsEndpoint: Bool) { this.confirmsEndpoint = confirmsEndpoint }

    public func attach(host: ProviderHost): AttachedProvider { this.host = Some(host); this }

    public func invoke(call: AdmittedRequest): Unit {
        if (let Close <- call.request) {
            host.getOrThrow().publish(call.admission, Completion.forIOFailure(IOErrorKind.Faulted.statusCode, 0,
                nativeStatus: 5), true)
        } else { throw IllegalStateException("Expected stream abort") }
    }

    public func shutdown(): Unit {
        if (confirmsEndpoint) {
            (host.getOrThrow() as ProviderStreamRetirement).getOrThrow().confirmStreamEndpointReleased()
        }
    }
}

@When[test]
@Test
func failedDirectStreamAbortRequiresSeparateEvidenceToConfirmEndpointRetirement(): Unit {
    for (evidence in [false, true]) {
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), SystemClock())
        try {
            let duplex = CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 4096)
            let stream = engine.bindStream(StreamReleaseDiagnosticBinding(evidence), duplex).direct
            @Expect(!stream.endpointRetirementConfirmed())
            let error = @AssertThrows[IOException](spawnScoped { stream.abort() }.await())
            @Expect(error.kind == IOErrorKind.Faulted && error.nativeStatus == 5 && error.transferred == 0)
            @Expect(stream.isClosed())
            @Expect(stream.endpointRetirementConfirmed(), evidence)
        } finally { engine.shutdown() }
    }
}
