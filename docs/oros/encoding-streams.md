# `oros.encoding` 同步流转换

把 `oros.io.Reader` 中的字节逐块转换并交给 `oros.io.Writer`。这组函数适合不想把整个输入或输出留在内存中的调用方。已有 `ByteView`／`String` 内存接口不变。

| 编码 | 输入：原始字节 → 输出：编码字节 | 输入：编码字节 → 输出：原始字节 |
| --- | --- | --- |
| Hex | `hexEncodeStream`，小写十六进制 | `hexDecodeStream`，接受两种大小写，一对数字解出一个字节 |
| Base64 | `base64EncodeStream`，RFC 4648 标准字母表，末组按需填 `=` | `base64DecodeStream`，拒绝空白、非标准字母、非末尾填充及非零填充位 |
| Percent | `percentEncodeStream`，保留 `A–Z a–z 0–9 - . _ ~`，其他字节转 `%XX` | `percentDecodeStream`，接受大小写 `%XX`，其他字节原样传递，包括 `+` |
| Form | `formEncodeStream`，同 Percent，但空格写成 `+` | `formDecodeStream`，同 Percent，但字面的 `+` 解作空格，`%2B` 仍解作 `+` |

Form 的输入是**一个组件**，不是要拆分字段的表单文档。这些函数处理字节，不做 UTF-8 校验，也不依赖 native provider。

## 参数和返回值

八个入口使用同一签名形状，例如：

```cangjie
public func formDecodeStream(from: Reader, to: Writer,
    maxInputBytes!: Int64 = Int64.Max, maxOutputBytes!: Int64 = Int64.Max): Int64
```

- `from`、`to`：必填的同步读取、写入端。函数从各自当前位置继续，不要求可定位，也不会关闭或 flush 任何一端。调用方管理端点寿命；写入接受量不等于落盘量。
- `maxInputBytes`、`maxOutputBytes`：可选、包含上限的输入和输出预算，默认各为 `Int64.Max`。零允许，负值在调用任何端点前抛出 `IllegalArgumentException`。用显式预算限制不可信输入的处理量；固定工作区本身不限制总流量。
- 返回成功时 `to` 接受的输出字节数。EOF 由一次非空读取返回 `0` 确认。读取和写入请求各不超过 4096 字节。每段成功读出的字节处理完毕后，已完成、可输出的结果会在下次读取之前写出。未完整的编码单元跨块保留；Base64 编码尾组与解码的合法填充组要到 EOF 才交付。

## 失败和输出前缀

- `EncodingError.position` 是从本次调用起算的零基**输入字节**偏移。完整单元的错误指向非法数字、字符、尾位或填充；非末尾 Base64 填充指向该组首个 `=`。EOF 截断分别指向未配对的 Hex 数字、Base64 的 EOF 偏移或 Percent/Form 的 `%`。流转换按已观察的单元报告错误，不预扫全文决定多个错误的优先级。
- 输入超限时恰好在预算后尝试一次单字节读取。非空结果证明超限并消费该探测字节，但不转换它。输出超限时不会提交超预算的编码单元，即使预算还可容纳该单元的一部分。这两类超限均抛 `IOException`，`kind` 为 `LimitExceeded`，`transferred` 为本次转换已经被写入端接受的输出总字节数。
- 输入格式错误或超限前，先交付已经完成的合法输出单元；如果交付失败，写入端的失败优先。已接受的输出不回滚，发生错误时也不保证源端停在错误偏移：一个成功的读取可能提前取得同一块的后续字节。
- 端点抛出的异常原样传播，不重试失败调用。若为 `IOException`，其 `transferred` 仍只描述该端点的失败调用，不能与另一端的单位混算。失败读取的前缀不转换，失败写入接受的前缀不重发。若非空写入返回零，转换函数抛 `IOException(WriteZero)`，`transferred` 是此前被接受的总输出字节数。端点返回越界计数时抛 `IllegalStateException`。

## 示例

将一个表单组件从 `BytesReader` 解到 `MemoryStream`。使用其他同步端点时签名不变。

```cangjie
import oros.bytes.ByteView
import oros.encoding.formDecodeStream
import oros.io.{BytesReader, MemoryStream}

main() {
    let from = BytesReader(ByteView("a+b%2B"))
    let to = MemoryStream()
    let written = formDecodeStream(from, to, maxInputBytes: 32, maxOutputBytes: 32)
    println("${written}: ${String.fromUtf8(to.toArray())}")
}
```

输出 `4: a b+`。独立公开 API 消费者还会用短读、短写和逐次供给的输入检查增量交付。用项目指定的 Daily SDK 在仓库根目录运行：

```sh
(cd examples/encoding_stream && cjpm run)
```

预期出现 `PASS encoding-stream`。
