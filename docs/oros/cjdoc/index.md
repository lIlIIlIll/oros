# Oros API 参考

按 Ctrl+K 搜索类型或成员。这里展示 Linux x86_64 下 17 个模块的外部源码声明，包括显式选配的进程和文件服务。制品支持范围以仓库的 SUPPORT.md 为准。离线目录含机器可读的源码信息，分享前请检查内容。

源码模式只展示直接声明的接口，不包含宏自动生成的成员。含未展开宏的分组标记为 `partial`。

## 纯库

从 `oros.bytes` 的只读字节视图开始。数组别名仍能修改内容，需要独立副本时先复制。集合、时间、并发、I/O 协议、网络和 HTTP 接口也在 `oros` 中。

<!-- cjdoc-bind target="oros.bytes.ByteView" -->

## JSON 选配

基本读写使用 `oros.json`。按路径定位值时引入 `oros_json_algorithms`；派生宏、格式检查和原生后端按需引入。

<!-- cjdoc-bind target="oros_json_algorithms.JsonPointer" -->

## Linux 实现

`oros_linux` 提供原生 I/O。进程需要 `orosProcess=enabled`，HTTP 文件服务需要 `orosHttpFiles=enabled`，两者默认均不开启。系统接口、HTTP 握手、文件服务、PCRE2、SQLite 和 zlib 分属独立模块。

<!-- cjdoc-bind target="oros_linux.LinuxProcessEngine" -->

## TLS 提供方

使用 AWS-LC 时显式引入 `oros_awslc`，并准备对应的原生库。

<!-- cjdoc-bind target="oros_awslc.openAwsLcProvider" -->

## 测试辅助

`oros.testing` 仅用于测试，不在 combined 生产包中。用手动时钟控制截止时间，不依赖真实等待。

<!-- cjdoc-bind target="oros.testing.ManualClock" -->
