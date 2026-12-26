package oros_sync_example

import oros.bytes.ByteView
import oros.io.*
import std.runtime.{getAllocatedHeapSize, getGCCount}

/* Named phases delimit the allocation observer's windows on the pinned SDK.
 * All setup, printing and result snapshots are outside those windows. */
func measuredReadBytes(reader: BytesReader, input: Array<Byte>): Unit {
    for (i in 0..input.size) {
        match (reader.readByte()) {
            case Some(b) => if (b != Byte(i % 251)) { throw IllegalStateException("readByte content") }
            case None => throw IllegalStateException("early EOF")
        }
    }
}

func measuredWriteBytes(writer: BufferedWriter<MemoryStream>, input: Array<Byte>): Unit {
    for (i in 0..input.size) { writer.writeByte(Byte(i)) }
}

func measuredControlArrays(held: Array<Array<Byte>>, input: Array<Byte>): Unit {
    for (i in 0..input.size) { held[i] = Array<Byte>(1, repeat: input[i]) }
}

func measuredBytesDone(reader: BytesReader, writer: BufferedWriter<MemoryStream>, output: MemoryStream,
    held: Array<Array<Byte>>, input: Array<Byte>): Unit {
    require(reader.readByte().isNone() && reader.position == input.size, "readByte EOF")
    require(writer.bufferedBytes == input.size, "writeByte pending")
    writer.flush()
    requireBytes(output.toArray(), input, "writeByte content")
    held[0][0] = 0xff
    require(held[1][0] == 1 && held[input.size-1][0] == input[input.size-1], "control arrays not independent")
}

func byteAllocationWitness(): Unit {
    let count: Int64 = 64
    let input = Array<Byte>(count, {i => Byte(i)})
    let reader = BytesReader(ByteView(input))
    let output = MemoryStream(capacity: count)
    let writer = BufferedWriter(output, capacity: count)
    let held = Array<Array<Byte>>(count, repeat: Array<Byte>())
    measuredReadBytes(reader, input)
    measuredWriteBytes(writer, input)
    measuredControlArrays(held, input)
    measuredBytesDone(reader, writer, output, held, input)
    println("PASS byte-allocation")
}

/* Complement the type-specific observer: heap usage must not rise in a
 * collection-free window; do not mistake allocation followed by GC for zero. */
func byteReadHeapWitness(): Unit {
    let count: Int64 = 131072
    let input = Array<Byte>(count, {i => Byte(i % 251)})
    let reader = BytesReader(ByteView(input))
    measuredReadBytes(reader, input)
    reader.seek(SeekFrom.Begin(0))
    let collections = getGCCount()
    let before = getAllocatedHeapSize()
    measuredReadBytes(reader, input)
    let delta = getAllocatedHeapSize() - before
    let cycles = getGCCount() - collections
    println("[sync] readByte calls=${count} allocated-heap-delta=${delta} collections=${cycles}")
    require(delta == 0 && cycles == 0 && reader.position == count && reader.readByte().isNone(),
        "readByte allocated, collected, or returned an incorrect cursor/EOF")
    println("PASS read-byte-heap")
}
