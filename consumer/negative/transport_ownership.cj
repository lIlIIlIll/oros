package transport_ownership

import oros.net.TcpConnection
import oros.testing.MemoryDuplex

func cannotInventNetworkEndpoints(pair: MemoryDuplex): Unit {
    let _ = pair.localAddress
    let _ = pair.remoteAddress
}

func cannotDriveTheAcquisitionState(connection: TcpConnection): Unit {
    connection.markConnecting()
    connection.markAccepted()
    connection.markOpen()
    connection.markClosed()
}
