package peek_witness

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.*
import std.fs.{File, exists}

func observe(op: Operation<ByteView>): ByteView { op.await() }

main(): Unit {
    spawnScoped {
        let (reader, writer) = pipeAsync(4)
        let op = reader.peek()
        let observer = spawnScoped { observe(op) }
        while (!exists("parked")) { sleep(Duration.millisecond) }
        if (op.isCompleted || writer.write(ByteView("ABCD")).await() != 4) { throw IllegalStateException("bad preparation") }
        while (!op.isCompleted) { sleep(Duration.millisecond) }
        while (!exists("held")) { sleep(Duration.millisecond) }
        writer.abort().await()
        if (!writer.isClosed()) { throw IllegalStateException("peer did not finish abort") }
        File.writeTo("aborted", [0x31])
        let view = observer.await()
        let rejected = try { reader.consume(1); false } catch (e: IOException) { e.kind == IOErrorKind.BrokenPipe && e.transferred == 0 }
        if (!rejected || view.size != 4 || String.fromUtf8(view.toArray()) != "ABCD") { throw IllegalStateException("lost sealed peek") }
        reader.close().await()
        println("PASS peek waiter saw ABCD after peer abort; consume(1)=BrokenPipe(0)")
    }.await()
}
