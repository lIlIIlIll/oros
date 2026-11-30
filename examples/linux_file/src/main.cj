package oros_linux_file_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{EngineLimits, SeekFrom}
import oros_linux.LinuxEngine

main(args: Array<String>) {
    if (args.size != 1) { throw IllegalArgumentException("Expected an existing writable file path") }
    let engine = LinuxEngine(EngineLimits(4096, 1, 1), 2, 2048)
    try {
        let file = engine.openExisting(args[0])
        try {
            let input: Array<Byte> = [0x58, 0x61, 0x62, 0x63, 0x59]
            let wrote = spawnScoped { file.async.writeAt(1, ByteView(input).slice(1, 3)).await() }.await()
            let result = Array<Byte>(3, repeat: 0x58)
            let read = spawnScoped { file.direct.readAt(1, result) }.await()
            if (wrote != 2 || read != 2 || result[0] != 0x61 || result[1] != 0x62 || result[2] != 0x58) {
                throw IllegalStateException("Wrong positioned transfer or destination prefix")
            }
            let initial = spawnScoped { file.direct.position() }.await()
            let sought = spawnScoped { file.async.seek(SeekFrom.Begin(3)).await() }.await()
            let current = spawnScoped { file.direct.position() }.await()
            if (initial != 0 || sought != 3 || current != 3) {
                throw IllegalStateException("Incorrect shared file cursor")
            }
        } finally {
            spawnScoped { file.direct.close() }.await()
        }
    } finally {
        engine.shutdown()
    }
    println("PASS linux-file")
}