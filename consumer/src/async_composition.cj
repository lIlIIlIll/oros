package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{TaskScope, spawnScoped}
import oros.io.*
import oros.time.Clock
import oros_linux.*

private class ObservedPipeRead <: AsyncReader {
    private let reader: AsyncPipeReader
    private let stopAt: Int64
    private let owner: Int64
    private let beforeLeaf: Bool
    let reached = Latch()
    let proceed = Latch()
    private var calls: Int64 = 0

    init(reader: AsyncPipeReader, stopAt: Int64, beforeLeaf!: Bool = false) {
        this.reader = reader
        this.stopAt = stopAt
        this.beforeLeaf = beforeLeaf
        owner = TaskScope.current().getOrThrow().identity
    }

    public prop clock: Clock { get() { reader.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        require(TaskScope.current().getOrThrow().identity == owner, "child lost the original task scope")
        calls++
        if (calls == stopAt && beforeLeaf) { reached.open(); proceed.wait() }
        let result = reader.read(destination, options: options)
        if (calls == stopAt && !beforeLeaf) {
            require(!result.isCompleted, "child was not in flight at the stop barrier")
            reached.open()
        }
        result
    }
}

func asyncComposition(file: String): Unit {
    spawnScoped {
        let (input, output) = pipeAsync(1)
        try {
            output.write(ByteView("a")).await()
            let wrapped = ObservedPipeRead(input, 2)
            let destination = Array<Byte>(2, repeat: 0x58)
            let read = readExactAsync(wrapped, destination)
            wrapped.reached.wait()
            read.requestCancel()
            expectIO(IOErrorKind.Cancelled, 1, { => read.await() })
            expectIO(IOErrorKind.Cancelled, 1, { => read.await() })
            require(destination[0] == 0x61 && destination[1] == 0x58, "stopped child changed the unread suffix")
            output.write(ByteView("b")).await()
            require(input.readByte().await().getOrThrow() == 0x62, "child slot survived parent completion")
        } finally { input.abort().await(); output.abort().await() }
    }.await()

    spawnScoped {
        let (input, output) = pipeAsync(1)
        try {
            output.write(ByteView("c")).await()
            let wrapped = ObservedPipeRead(input, 1, beforeLeaf: true)
            let destination = Array<Byte>(1, repeat: 0x58)
            let read = readExactAsync(wrapped, destination)
            wrapped.reached.wait()
            read.requestCancel()
            wrapped.proceed.open()
            expectIO(IOErrorKind.Cancelled, 0, { => read.await() })
            require(destination[0] == 0x58 && input.readByte().await().getOrThrow() == 0x63,
                "stop before child admission consumed buffered pipe input")
        } finally { input.abort().await(); output.abort().await() }
    }.await()

    let (input, output) = pipeAsync(1)
    let destination = Array<Byte>(1, repeat: 0x58)
    let old = spawnScoped {
        let wrapped = ObservedPipeRead(input, 1)
        let read = readExactAsync(wrapped, destination)
        wrapped.reached.wait()
        read
    }.await()
    require(old.isCompleted, "original owner left with a live composed request")
    expectIO(IOErrorKind.Cancelled, 0, { => old.await() })
    spawnScoped {
        try {
            output.write(ByteView("d")).await()
            require(input.readByte().await().getOrThrow() == 0x64 && destination[0] == 0x58,
                "draining the owner did not retire the child borrow")
        } finally { input.abort().await(); output.abort().await() }
    }.await()
    asyncCloseUpgrade()
    asyncCloseUpgradeBeforeRelease()
    asyncCloseJoinsWithoutReplacingPolicy()
    asyncCloseUpgradeAtChildEntry()
    directCloseUpgradeAtChildEntry()
    asyncClosePreservesEarlierProgramFailure()
    nativeComposition(file)
}

private func nativeComposition(path: String): Unit {
    let probe = LinuxProbe(workers: 1)
    let engine = linuxEngineWithProbe(EngineLimits(2048, 1, 1), 1, 2048, probe: Some(probe))
    try {
        let views = engine.openExisting(path)
        spawnScoped {
            let destination = Array<Byte>(2, repeat: 0x58)
            let syscalls = engine.counter(LinuxEngineEvent.Syscalls)
            probe.arm(LinuxProbe.BeforeClaim)
            let op = readExactAsync(views.async, destination)
            try {
                probe.waitHit()
                op.requestCancel()
            } finally { probe.release() }
            expectIO(IOErrorKind.Cancelled, 0, { => op.await() })
            require(engine.counter(LinuxEngineEvent.Syscalls) == syscalls &&
                destination[0] == 0x58 && destination[1] == 0x58,
                "parent stop did not win before the native child claim")
            require(views.direct.position() == 0, "cancelled child advanced the shared file cursor")
            readExactDirect(views.direct, destination)
            require(destination[0] == 0x41 && destination[1] == 0x41,
                "the cancelled child did not retire original slot or cursor")
            /* This provider's payload limit is one byte. Hold the real
             * completion for a short batch and for a fully accepted batch. */
            for ((text, pending, expectedFile) in [("xyz", "yz", "xAA"), ("q", "", "qAA")]) {
                views.direct.seek(SeekFrom.Begin(0))
                probe.arm(LinuxProbe.AfterIO)
                let bytes = ByteView(text)
                let copy = copyAsync(AsyncBytesReader(bytes), views.async)
                try {
                    probe.waitHit()
                    copy.requestCancel()
                } finally { probe.release() }
                var exact = false
                try { copy.await() } catch (failure: CopyException) {
                    exact = failure.kind == IOErrorKind.Cancelled && failure.transferred == 1 &&
                        failure.readBytes == bytes.size && failure.writtenBytes == 1 &&
                        String.fromUtf8(failure.pending.toArray()) == pending
                }
                let persisted = Array<Byte>(3, repeat: 0)
                views.direct.seek(SeekFrom.Begin(0))
                readExactDirect(views.direct, persisted)
                require(exact && String.fromUtf8(persisted) == expectedFile,
                    "copy cancellation lost the native child's late acceptance or its exact suffix")
            }
            views.async.close().await()
        }.await()
    } finally { engine.shutdown() }
}

/* Deliberately expose only write and ownership, not the child's flush capability. */
private class OwnedWriter <: AsyncWriter & AsyncResource {
    private let writeTo: AsyncWriter
    private let resource: AsyncResource
    private let beforeWrite: () -> Unit
    private let beforeClose: () -> Unit
    private let beforeAbort: () -> Unit
    let waiting = Latch()
    let closing = Latch()
    var closes: Int64 = 0
    var aborts: Int64 = 0

    init(writeTo: AsyncWriter, resource: AsyncResource, beforeWrite!: () -> Unit = { => () },
        beforeClose!: () -> Unit = { => () }, beforeAbort!: () -> Unit = { => () }) {
        this.writeTo = writeTo
        this.resource = resource
        this.beforeWrite = beforeWrite
        this.beforeClose = beforeClose
        this.beforeAbort = beforeAbort
    }

    public prop clock: Clock { get() { writeTo.clock } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        beforeWrite()
        let op = writeTo.write(source, options: options)
        if (!op.isCompleted) { waiting.open() }
        op
    }
    public func close(options!: IOOptions = IOOptions()): Operation<Unit> {
        closes++
        beforeClose()
        let op = resource.close(options: options)
        closing.open()
        op
    }
    public func abort(): Operation<Unit> { aborts++; beforeAbort(); resource.abort() }
    public func isClosed(): Bool { resource.isClosed() }
}

private func asyncCloseUpgrade(): Unit {
    spawnScoped {
        let (input, output) = pipeAsync(1)
        try {
            output.write(ByteView("x")).await()
            let bottom = OwnedWriter(output, output)
            let inner = AsyncBufferedWriter(bottom, capacity: 2, leaveOpen: false)
            inner.write(ByteView("y")).await()
            let middle = OwnedWriter(inner, inner)
            let outer = AsyncBufferedWriter(middle, leaveOpen: false)
            let close = outer.close()
            bottom.waiting.wait()
            require(!close.isCompleted, "outer close returned before its child's pending drain")
            outer.abort().await()
            expectIO(IOErrorKind.Cancelled, 0, { => close.await() })
            require(outer.isClosed() && inner.isClosed() && output.isClosed() && middle.aborts == 1 &&
                bottom.aborts == 1, "outer abort did not upgrade and release exactly one owned chain")
            expectIO(IOErrorKind.BrokenPipe, 0, { => input.readByte().await(); () })
            outer.abort().await()
            outer.close().await()
            require(bottom.aborts == 1, "repeated terminal restarted the child abort")
        } finally { input.abort().await(); output.abort().await() }
    }.await()
}

private func asyncCloseUpgradeBeforeRelease(): Unit {
    spawnScoped {
        let (input, output) = pipeAsync(1)
        let entered = Latch()
        let proceed = Latch()
        let bottom = OwnedWriter(output, output, beforeWrite: { => entered.open(); proceed.wait() })
        let outer = AsyncBufferedWriter(bottom, capacity: 1, leaveOpen: false)
        try {
            output.write(ByteView("x")).await()
            let active = outer.write(ByteView("y"))
            entered.wait()
            let close = outer.close()
            let abort = outer.abort()
            let joinedAbort = outer.close()
            try {
                require(!close.isCompleted && !abort.isCompleted, "terminal published before the active borrow retired")
            } finally { proceed.open() }
            expectIO(IOErrorKind.Closed, 0, { => active.await(); () })
            expectIO(IOErrorKind.Cancelled, 0, { => close.await() })
            abort.await()
            joinedAbort.await()
            require(bottom.closes == 0 && bottom.aborts == 1 && outer.isClosed(),
                "upgrade before child close ran its normal release policy")
            expectIO(IOErrorKind.BrokenPipe, 0, { => input.readByte().await(); () })
        } finally { proceed.open(); input.abort().await(); output.abort().await() }
    }.await()
}

private func asyncCloseJoinsWithoutReplacingPolicy(): Unit {
    spawnScoped {
        let (input, output) = pipeAsync(1)
        let bottom = OwnedWriter(output, output)
        try {
            output.write(ByteView("x")).await()
            let inner = AsyncBufferedWriter(bottom, capacity: 2, leaveOpen: false)
            inner.write(ByteView("y")).await()
            let child = inner.close()
            bottom.waiting.wait()
            let middle = OwnedWriter(inner, inner)
            let outer = AsyncBufferedWriter(middle, leaveOpen: false)
            let close = outer.close()
            middle.closing.wait()
            let join = outer.close(options: IOOptions(deadline: Some(output.clock.now())))
            close.requestCancel()
            expectIO(IOErrorKind.Cancelled, 0, { => close.await() })
            expectIO(IOErrorKind.Cancelled, 0, { => child.await() })
            expectIO(IOErrorKind.Cancelled, 0, { => join.await() })
            require(bottom.closes == 1 && bottom.aborts == 0 && middle.closes == 1,
                "owning close join changed release policy or repeated it")
            require(input.readByte().await().getOrThrow() == 0x78 && input.readByte().await().isNone(),
                "cancelled close drained stopped data or changed the pipe to abort")
        } finally { input.abort().await(); output.abort().await() }
    }.await()
}

private func asyncCloseUpgradeAtChildEntry(): Unit {
    spawnScoped {
        let (input, output) = pipeAsync(1)
        let closing = Latch()
        let enterClose = Latch()
        let aborting = Latch()
        let enterAbort = Latch()
        let child = OwnedWriter(output, output,
            beforeClose: { => closing.open(); enterClose.wait() },
            beforeAbort: { => aborting.open(); enterAbort.wait() })
        try {
            output.write(ByteView("x")).await()
            let outer = AsyncBufferedWriter(child, leaveOpen: false)
            let close = outer.close()
            closing.wait()
            let upgraded = spawnScoped { outer.abort().await() }
            try {
                aborting.wait()
                enterClose.open()
                child.closing.wait()
                expectIO(IOErrorKind.BrokenPipe, 0, { => input.readByte().await(); () })
                require(!close.isCompleted, "original close published while child abort was still held")
            } finally { enterClose.open(); enterAbort.open() }
            upgraded.await()
            expectIO(IOErrorKind.Cancelled, 0, { => close.await() })
        } finally { enterClose.open(); enterAbort.open(); input.abort().await(); output.abort().await() }
    }.await()
}

private class HeldDirectCloseWriter <: DirectWriter & DirectResource {
    private let output: DirectPipeWriter
    let closeEntered = Latch()
    let allowClose = Latch()
    let closeReturned = Latch()
    let abortEntered = Latch()
    let allowAbort = Latch()

    init(output: DirectPipeWriter) { this.output = output }
    public prop clock: Clock { get() { output.clock } }
    public func write(bytes: ByteView, options!: IOOptions = IOOptions()): Int64 { output.write(bytes, options: options) }
    public func close(options!: IOOptions = IOOptions()): Unit {
        closeEntered.open()
        allowClose.wait()
        output.close(options: options)
        closeReturned.open()
    }
    public func abort(): Unit {
        abortEntered.open()
        allowAbort.wait()
        output.abort()
    }
    public func isClosed(): Bool { output.isClosed() }
}

private func directCloseUpgradeAtChildEntry(): Unit {
    spawnScoped {
        let (input, output) = pipeDirect(1)
        let child = HeldDirectCloseWriter(output)
        let outer = DirectBufferedWriter(child, leaveOpen: false)
        try {
            output.write(ByteView("x"))
            let close = spawnScoped { expectIO(IOErrorKind.Cancelled, 0, { => outer.close() }) }
            child.closeEntered.wait()
            let abort = spawnScoped { outer.abort() }
            try {
                child.abortEntered.wait()
                child.allowClose.open()
                child.closeReturned.wait()
                expectIO(IOErrorKind.BrokenPipe, 0, { => input.readByte(); () })
                require(!outer.isClosed(), "Direct wrapper published Closed before child abort returned")
            } finally { child.allowClose.open(); child.allowAbort.open() }
            close.await()
            abort.await()
            require(outer.isClosed() && output.isClosed(), "Direct upgrade did not retire owned resources")
        } finally {
            child.allowClose.open()
            child.allowAbort.open()
            input.abort()
            output.abort()
        }
    }.await()
}

private func asyncClosePreservesEarlierProgramFailure(): Unit {
    spawnScoped {
        let (input, output) = pipeAsync(1)
        let closeEntered = Latch()
        let releaseClose = Latch()
        let earlier = IllegalStateException("child abort failed first")
        let later = IllegalStateException("child close failed second")
        let child = OwnedWriter(output, output,
            beforeClose: { => closeEntered.open(); releaseClose.wait(); throw later },
            beforeAbort: { => throw earlier })
        let outer = AsyncBufferedWriter(child, leaveOpen: false)
        try {
            let close = outer.close()
            closeEntered.wait()
            let abort = outer.abort()
            require(!close.isCompleted && !abort.isCompleted, "program failure escaped before release retired")
            releaseClose.open()
            for (operation in [close, abort]) {
                var preserved = false
                try { operation.await() } catch (failure: IllegalStateException) { preserved = refEq(failure, earlier) }
                require(preserved, "original close or abort lost the first program failure identity")
            }
            require(outer.isClosed(), "wrapper did not close after a program failure")
        } finally { releaseClose.open(); input.abort().await(); output.abort().await() }
    }.await()
}
