package endpoint_ownership

import oros.bytes.ByteView
import oros.io.IOOptions
import oros.net.UnixEndpoint
import oros_linux.net.{LinuxTcpListener, LinuxUdpSocket}

func rejectUnixPeer(socket: LinuxUdpSocket, peer: UnixEndpoint): Unit {
    socket.connect(peer)
    let _ = socket.sendTo(peer, ByteView.empty)
}

func rejectStoppedClose(listener: LinuxTcpListener, socket: LinuxUdpSocket, options: IOOptions): Unit {
    listener.close(options: options)
    socket.close(options: options)
}
