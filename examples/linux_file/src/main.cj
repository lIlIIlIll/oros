package oros_linux_file_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{CapabilitySet, EngineLimits, IOOptions, SeekFrom}
import oros.fs.FilePublishMode
import oros_linux.{LinuxCombined, LinuxDirectory, LinuxEngine}
import std.env.getTempDirectory
import std.fs.{Directory, remove}

foreign {
    func pipe(fds: CPointer<Int32>): Int32
    func write(fd: Int32, source: CPointer<UInt8>, size: Int64): Int64
    func close(fd: Int32): Int32
}

func readPipe(engine: LinuxCombined): Unit {
    let fds = Array<Int32>(2, repeat: -1)
    let made = unsafe {
        let pinned = acquireArrayRawData(fds)
        let result = pipe(CPointer<Int32>(pinned.pointer))
        releaseArrayRawData(pinned)
        result
    }
    if (made != 0) { throw IllegalStateException("Could not create a pipe") }
    try {
        let stream = engine.adoptStream(fds[0], CapabilitySet(CapabilitySet.StreamReadOperations, 2048, 4096))
        fds[0] = -1
        try {
            let sent: Array<Byte> = [0x70]
            let written = unsafe {
                let pinned = acquireArrayRawData(sent)
                let count = write(fds[1], CPointer<UInt8>(pinned.pointer), sent.size)
                releaseArrayRawData(pinned)
                count
            }
            if (written != 1) { throw IllegalStateException("Could not write the pipe byte") }
            let data = Array<Byte>(2, repeat: 0x58)
            let reader = stream.async.reader.getOrThrow()
            let read = spawnScoped { reader.read(data, options: IOOptions()).await() }.await()
            if (read != 1 || data[0] != 0x70 || data[1] != 0x58) {
                throw IllegalStateException("Wrong pipe transfer or destination prefix")
            }
        } finally {
            spawnScoped { stream.direct.close() }.await()
        }
    } finally {
        unsafe {
            if (fds[0] >= 0) { close(fds[0]); () }
            close(fds[1])
            ()
        }
    }
}

private func atomicFile(): Unit {
    let directory = Directory.createTemp(getTempDirectory())
    try {
        let engine = LinuxEngine(EngineLimits(4096, 2, 4), 2, 2048)
        try {
            let root = engine.openDirectory(directory.toString())
            try {
                spawnScoped {
                    let options = IOOptions()
                    root.writeAtomically("note", ByteView.empty, FilePublishMode.CreateOnly, { => () }, options: options)
                    if (root.readFileBytes("note", 0, options: options).size != 0) {
                        throw IllegalStateException("Nonempty new file")
                    }
                    root.writeAtomically("note", ByteView("a中"), FilePublishMode.Replace, { =>
                        if (root.readFileBytes("note", 0, options: options).size != 0) {
                            throw IllegalStateException("Stage became visible before publication")
                        }
                    }, options: options)
                    if (String.fromUtf8(root.readFileBytes("note", 4, options: options)) != "a中") {
                        throw IllegalStateException("Incomplete atomic replacement")
                    }
                }.await()
            } finally { root.close() }
        } finally { engine.shutdown() }
    } finally { remove(directory, recursive: true) }
    println("PASS atomic-file")
}

main(args: Array<String>) {
    if (args.size != 1) { throw IllegalArgumentException("Expected an existing writable file path") }
    let engine = LinuxCombined(EngineLimits(4096, 1, 2), 2, 2048)
    try {
        let file = engine.openFile(args[0])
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
            // The file stays bound while the same host adopts, reads and closes the pipe.
            readPipe(engine)
            if (spawnScoped { file.direct.position() }.await() != 3) {
                throw IllegalStateException("Closing the pipe changed the live file")
            }
        } finally {
            spawnScoped { file.direct.close() }.await()
        }
    } finally {
        engine.shutdown()
    }
    atomicFile()
    println("PASS linux-mixed")
    println("PASS linux-file")
}