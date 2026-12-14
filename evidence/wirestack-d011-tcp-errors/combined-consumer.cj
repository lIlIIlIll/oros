package oros_network_installed_consumer
import oros.io.{IOException, IOErrorKind}
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase}
main(): Int64 {
    let primitive = IOException(IOErrorKind.Other, 0, nativeStatus: 111)
    try { throw NetworkIOException(NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused,
        primitive.kind, primitive.transferred, nativeStatus: primitive.nativeStatus, causes: [primitive]) }
    catch (failure: IOException) {
        if (let Some(typed) <- (failure as NetworkIOException)) {
            match ((typed.phase, typed.code)) { case (TcpConnect, ConnectRefused) => (); case _ => return 2 }
            if (failure.kind != IOErrorKind.Other || failure.nativeStatus != 111 || failure.transferred != 0 ||
                !refEq(failure.causes[0], primitive)) { return 3 }
            println("PASS installed combined NetworkIOException runtime class and exact cause")
            return 0
        }
        return 4
    }
}
