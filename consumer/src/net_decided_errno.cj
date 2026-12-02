package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{IOException, IOErrorKind, IOOptions}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress

foreign {
    func ol_test_net_receive_ecanceled(): Unit
}

/* A decided syscall error is neither the ABI refusing submission nor a stop. */
func netDecidedErrno(): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            spawnScoped {
                let socket = net.bindDatagram(IPSocketAddress("127.0.0.1", 0))
                try {
                    let bytes: Array<Byte> = [0x58, 0x58, 0x58]
                    socket.sendTo(socket.localAddress, ByteView("xy"), options: IOOptions())
                    unsafe { ol_test_net_receive_ecanceled() }
                    try {
                        socket.receiveFrom(bytes, options: IOOptions())
                        throw IllegalStateException("recvmsg errno was reported as a successful datagram")
                    } catch (e: IOException) {
                        require(e.kind == IOErrorKind.Other && e.nativeStatus == 125 && e.transferred == 0,
                            "a decided ECANCELED was rewritten as an admission refusal or stop")
                    }
                    require(bytes[0] == 0x58 && bytes[1] == 0x58 && bytes[2] == 0x58,
                        "the failed receive touched the caller's destination")
                    let next = socket.receiveFrom(bytes, options: IOOptions())
                    require(next.transferred == 2 && next.source == socket.localAddress &&
                        bytes[0] == 0x78 && bytes[1] == 0x79 && bytes[2] == 0x58,
                        "the failed generation consumed the queued datagram")
                    println("[net] recvmsg-injected=ECANCELED result=Other(0) native=125 sentinel=585858 next=xyX source=exact")
                } finally { socket.close() }
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}
