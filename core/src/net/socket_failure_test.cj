package oros.net

import oros.io.{IOErrorKind, IOException, IOFailureReason}
import std.unittest.*
import std.unittest.testmacro.*

@Test
func socketFailureRejectsCrossLifecycleOperations(): Unit {
    let failure = IOException(IOErrorKind.Other, 0, nativeStatus: 22)
    let cases: Array<(SocketFailureStage, Array<SocketOperation>)> = [
        (SocketFailureStage.Creation, [SocketOperation.Create]),
        (SocketFailureStage.Configuration, [SocketOperation.SetOption]),
        (SocketFailureStage.Binding, [SocketOperation.Bind, SocketOperation.Connect, SocketOperation.GetLocalAddress]),
        (SocketFailureStage.Listening, [SocketOperation.Listen, SocketOperation.GetLocalAddress]),
        (SocketFailureStage.Connecting, [SocketOperation.Connect, SocketOperation.GetOption,
            SocketOperation.GetLocalAddress, SocketOperation.GetPeerAddress]),
        (SocketFailureStage.Accepting, [SocketOperation.Accept, SocketOperation.SetOption, SocketOperation.GetLocalAddress]),
        (SocketFailureStage.Active, [SocketOperation.GetOption, SocketOperation.SetOption, SocketOperation.Receive,
            SocketOperation.Send, SocketOperation.Shutdown, SocketOperation.Connect, SocketOperation.GetPeerAddress,
            SocketOperation.GetLocalAddress]),
        (SocketFailureStage.Closing, [SocketOperation.Close])
    ]
    let operations = [SocketOperation.Create, SocketOperation.Bind, SocketOperation.Listen, SocketOperation.Connect,
        SocketOperation.Accept, SocketOperation.GetOption, SocketOperation.SetOption, SocketOperation.GetLocalAddress,
        SocketOperation.GetPeerAddress, SocketOperation.Receive, SocketOperation.Send, SocketOperation.Shutdown,
        SocketOperation.Close]
    for ((stage, allowed) in cases) {
        for (operation in operations) {
            if (allowed.contains(operation)) {
                let detail = SocketFailure(stage, operation, failure)
                @Expect(detail.stage == stage && detail.operation == operation && refEq(detail.cause, failure))
            } else {
                @AssertThrows[IllegalArgumentException](SocketFailure(stage, operation, failure))
            }
        }
    }
}

@Test
func socketFailurePreservesTheOriginalIoObjectAndNestedReason(): Unit {
    let inner = IOException(IOErrorKind.Other, 2, nativeStatus: 5)
    let failure = IOException(IOErrorKind.Other, 7, IOFailureReason.SocketReset, nativeStatus: 104, causes: [inner])
    let detail = SocketFailure(SocketFailureStage.Active, SocketOperation.Send, failure)
    let reported = NetworkIOException((NetworkPhase.TcpWrite, NetworkErrorCode.ConnectionReset), detail)
    let original = reported.socketFailure.getOrThrow().cause
    @Expect(refEq(original, failure) && refEq(original.causes[0], inner))
    @Expect(refEq(reported.causes[0], failure))
    @Expect(original.failureReason, Some(IOFailureReason.SocketReset))
    @Expect(reported.transferred == 7 && reported.nativeStatus == 104 && reported.endpoints.isNone())
    @Expect(NetworkIOException(NetworkPhase.Dns, NetworkErrorCode.Resolve, IOErrorKind.Other, 0).socketFailure.isNone())
}
