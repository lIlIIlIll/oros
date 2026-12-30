package oros.testing

import oros.bytes.ByteView
import oros.io.{BufferedRead, IOException, IOErrorKind, Writer}
import std.collection.ArrayList
import std.sync.Monitor

/**
 * 描述测试读取源中的数据、失败前缀或文件结束；仅用于测试，不在 combined 生产包中。
 */
public enum Step {
    /**
     * 按给定字节顺序提供数据，空数组跳过。
     */
    | Emit(Array<Byte>)
    /**
     * 模拟指定错误种类和非负前缀长度的失败。先交付对应数量的零字节，再报告零进度错误，正前缀长度保留在原因中。
     */
    | Fail(IOErrorKind, Int64)
    /**
     * 结束读取，后续步骤不再执行。
     */
    | Eof
}

/**
 * 仅供测试的缓冲读取端，按脚本交付数据、短读和延迟错误。脚本耗尽后返回 EOF；仅用于测试，不在 combined 生产包中。
 */
public class ScriptedReader <: BufferedRead {
    private let gate = Monitor()
    private let steps: ArrayList<Step>
    private var next: Int64 = 0
    /* Bytes of the current Emit step already delivered. */
    private var offset: Int64 = 0
    private var current: Option<Array<Byte>> = None
    private var finished = false
    private let chunk: Int64
    private var consumed: Int64 = 0
    /*
     * A failure observed while this call already produced bytes. It is reported
     * on the next call, matching the buffered-read "data first, error later"
     * ordering rather than throwing away the prefix.
     */
    private var deferred: Option<IOException> = None
    private var failureBlock: Option<Array<Byte>> = None
    private var failureBytesLeft: Int64 = 0

    /**
     * 复制步骤序列。Emit 的字节数组到该步开始读取时才复制，此前修改可影响输入。
     * @param steps 按执行顺序给出的数据或终止步骤。
     * @param chunk 一次 read 最多交付的字节数，默认 Int64.Max，不限制 peek。
     * @throws IllegalArgumentException chunk 不为正或失败前缀长度为负。
     */
    public init(steps: Array<Step>, chunk!: Int64 = Int64.Max) {
        if (chunk <= 0) { throw IllegalArgumentException("Chunk must be positive") }
        this.steps = ArrayList<Step>()
        for (step in steps) {
            if (let Step.Fail(_, count) <- step) {
                if (count < 0) { throw IllegalArgumentException("Negative scripted failure prefix") }
            }
            this.steps.add(step)
        }
        this.chunk = chunk
    }

    /**
     * 统计已读取或用 consume 跳过的字节数。
     * @return 累计消费量，包含失败步骤交付的零字节，不计仅预览的内容。
     */
    public prop bytesConsumed: Int64 {
        get() { synchronized(gate) { consumed } }
    }

    /**
     * 以字节计量脚本中的读取位置。
     * @return 从零开始的累计消费量，与 bytesConsumed 相同。
     */
    public prop position: Int64 {
        get() { synchronized(gate) { consumed } }
    }

    /* Reports a held failure once no data is left, then clears it. */
    private func takeDeferred(): Unit {
        if (let Some(error) <- deferred) {
            deferred = None
            throw error
        }
    }

    /**
     * 预览当前连续块的剩余部分，不推进读取位置。
     * @return 当前块的未消费视图，EOF 时为空。
     * @throws IOException 数据交付完后报告一次脚本错误，本次进度为零。
     */
    public func peek(): ByteView {
        synchronized(gate) {
            if (current.isNone() && !advance()) { takeDeferred(); return ByteView.empty }
            let pending = current.getOrThrow()
            ByteView(pending).slice(offset, pending.size - offset)
        }
    }

    /**
     * 跳过当前已载入区间的前缀，不跨块读取。
     * @param count 要消费的字节数，没有当前块时只能为零。
     * @throws IllegalArgumentException 长度为负或超过当前可用字节数。
     */
    public func consume(count: Int64): Unit {
        synchronized(gate) {
            if (current.isNone()) {
                if (count != 0) { throw IllegalArgumentException("Nothing to consume") }
                return
            }
            let pending = current.getOrThrow()
            let available = pending.size - offset
            if (count < 0 || count > available) {
                throw IllegalArgumentException("Consume past the exposed interval")
            }
            offset += count
            consumed += count
            if (offset == pending.size) { current = None; offset = 0 }
        }
    }

    /**
     * 读取并消费一个字节。
     * @return 下一个字节，EOF 时为 None。
     * @throws IOException 失败前缀耗尽后报告一次零进度错误。
     */
    public func readByte(): Option<Byte> {
        synchronized (gate) {
            if (let Some(bytes) <- current) { return readCurrentByte(bytes) }
            if (!advance()) { takeDeferred(); return None }
            readCurrentByte(current.getOrThrow())
        }
        /* `advance` inside the lock does not call out, so no user code runs here. */
    }

    private func readCurrentByte(pending: Array<Byte>): Option<Byte> {
        let value = ByteView(pending).byteAt(offset)
        offset++
        consumed++
        if (offset == pending.size) { current = None; offset = 0 }
        value
    }

    /**
     * 向数组前部复制数据，可跨步骤但不超过 chunk。已产生数据时先返回进度，错误推迟到下一次非空读取或预览。
     * @param destination 接收字节的数组，空数组不推进脚本。
     * @return 本次复制的字节数，空请求或 EOF 时为零。
     * @throws IOException 本次没有可交付数据且脚本错误待报告。
     */
    public func read(destination: Array<Byte>): Int64 {
        synchronized(gate) {
            if (destination.size == 0) { return 0 }
            /* `chunk` caps this whole call, so one read is one short transfer. */
            let limit = if (destination.size < chunk) { destination.size } else { chunk }
            var written: Int64 = 0
            while (written < limit) {
                if (current.isNone() && !advance()) {
                    if (written == 0) { takeDeferred() }
                    break
                }
                let pending = current.getOrThrow()
                let available = pending.size - offset
                var take = limit - written
                if (take > available) { take = available }
                for (i in 0..take) { destination[written + i] = pending[offset + i] }
                written += take
                offset += take
                consumed += take
                if (offset == pending.size) { current = None; offset = 0 }
            }
            written
        }
    }

    /* Loads one bounded interval. Only callers know whether this read already
     * delivered bytes; a past call never determines when an error is reported. */
    private func advance(): Bool {
        while (!finished || failureBytesLeft != 0) {
            if (failureBytesLeft > 0) {
                let block = failureBlock.getOrThrow()
                let count = min(failureBytesLeft, block.size)
                failureBytesLeft -= count
                current = Some(if (count == block.size) { block } else { block.slice(0, count) })
                if (failureBytesLeft == 0) { failureBlock = None }
                offset = 0
                return true
            }
            if (next == steps.size) { finished = true; return false }
            let step = steps[next]
            next++
            match (step) {
                case Emit(bytes) =>
                    if (bytes.size != 0) { current = Some(bytes.clone()); offset = 0; return true }
                case Fail(kind, count) =>
                    let error = IOException(kind, count)
                    if (count > 0) {
                        failureBlock = Some(Array<Byte>(min(count, 4096), repeat: 0))
                        failureBytesLeft = count
                        deferred = Some(IOException(kind, 0, causes: [error]))
                    } else {
                        deferred = Some(error)
                    }
                    finished = true
                case Eof => finished = true
            }
        }
        false
    }
}

/**
 * 仅供测试的写入端，记录实际接受的字节并支持短写与指定位置失败；仅用于测试，不在 combined 生产包中。
 */
public class ScriptedWriter <: Writer {
    private let gate = Monitor()
    private let perCall: Int64
    private let failAt: Int64
    private let failKind: IOErrorKind
    private let log = ArrayList<Byte>()
    private var accepted: Int64 = 0

    /**
     * 设置单次写入上限和累计失败位置。恰好达到失败位置的写入也会抛错。
     * @param perCall 单次最多接受的字节数，默认 Int64.Max。
     * @param failAt 累计接受到该字节数时失败，默认 Int64.Max，零表示首次非空写入即失败。
     * @param failKind 注入的错误种类，默认 Other。
     * @throws IllegalArgumentException 单次上限不为正或失败位置为负。
     */
    public init(perCall!: Int64 = Int64.Max, failAt!: Int64 = Int64.Max, failKind!: IOErrorKind = IOErrorKind.Other) {
        if (perCall <= 0) { throw IllegalArgumentException("perCall must be positive") }
        if (failAt < 0) { throw IllegalArgumentException("Negative failure point") }
        this.perCall = perCall
        this.failAt = failAt
        this.failKind = failKind
    }

    /**
     * 统计所有已写入日志的字节，包括失败调用交付的前缀。
     * @return 累计接受字节数。
     */
    public prop bytesAccepted: Int64 {
        get() { synchronized(gate) { accepted } }
    }

    /**
     * 按接受顺序导出写入日志。
     * @return 与内部日志独立的字节数组快照。
     */
    public func toArray(): Array<Byte> {
        synchronized(gate) {
            let copy = Array<Byte>(log.size, repeat: 0)
            for (i in 0..log.size) { copy[i] = log[i] }
            copy
        }
    }

    /**
     * 按单次上限和失败位置接受输入前缀。空写入即使到达失败位置也返回零。
     * @param source 调用期间借用的待写字节视图。
     * @return 成功接受的字节数，可能短于请求。
     * @throws IOException 达到失败位置时抛出，transferred 为本次已记录的字节数，此后非空写入以零进度失败。
     */
    public func write(source: ByteView): Int64 {
        synchronized(gate) {
            if (source.size == 0) { return 0 }
            if (accepted >= failAt) {
                throw IOException(failKind, "Scripted write failure", transferred: 0)
            }
            var room = perCall
            let untilFailure = failAt - accepted
            if (untilFailure < room) { room = untilFailure }
            var take = source.size
            if (take > room) { take = room }
            for (i in 0..take) { log.add(source[i]) }
            accepted += take
            if (accepted >= failAt) {
                throw IOException(failKind, "Scripted write failure", transferred: take)
            }
            take
        }
    }
}
