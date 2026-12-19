package stream_surface

import oros.bytes.ByteView
import oros.io.*
import oros.net.TcpListenerOptionName

func cannotQueryStreamSettingOnListener(): TcpListenerOptionName {
    TcpListenerOptionName.NoDelay
}

func cannotUseFileMembersAsync(stream: AsyncStream, destination: Array<Byte>, source: ByteView): Unit {
    stream.seek(SeekFrom.Begin(0))
    stream.length()
    stream.readAt(0, destination)
    stream.writeAt(0, source)
    stream.flush()
}

func cannotUseFileMembersDirect(stream: DirectStream, destination: Array<Byte>, source: ByteView): Unit {
    stream.seek(SeekFrom.Begin(0))
    stream.length()
    stream.readAt(0, destination)
    stream.writeAt(0, source)
    stream.flush()
}
