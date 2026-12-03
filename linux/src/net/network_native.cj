/*
 * Native declarations and byte-level helpers for the Linux network provider.
 *
 * This file is the only place the `ol_network` C ABI appears in `oros_linux.net`.
 * The managed facade in `network.cj` works in `IPSocketAddress` values and never
 * sees a descriptor, a sockaddr or a poll set.
 *
 * Contract (see `linux/native/ol_network.h` and docs/oros/wirestack-interfaces.md):
 *   - Every call is a bounded state operation: no I/O wait, no join, and no
 *     managed object crosses the ABI.
 *   - Addresses are copied in as raw IP octets (4 for IPv4, 16 for IPv6) taken
 *     from `IPAddress.writeBigEndian`, never as a sockaddr image, and copied out
 *     as octets plus `[family, port, scope]`.
 *   - A result status of 0 is success, a positive value is that operation's
 *     errno, and a negative value is the stop class the adapter latched.
 */
package oros_linux.net

import oros.bytes.ByteView
import oros.io.{IOErrorKind, IOException}
import std.net.{IPAddress, IPSocketAddress, IPv4Address, IPv6Address}

foreign {
    func ol_net_new(requestCapacity: Int64, payloadCapacity: Int64, error: CPointer<Int32>): CPointer<Unit>
    func ol_net_take_wake_fd(engine: CPointer<Unit>): Int32
    func ol_net_listener(engine: CPointer<Unit>, octets: CPointer<UInt8>, family: Int32, port: Int32,
        scopeId: Int32, backlog: Int32, error: CPointer<Int32>): CPointer<Unit>
    func ol_net_datagram(engine: CPointer<Unit>, octets: CPointer<UInt8>, family: Int32, port: Int32,
        scopeId: Int32, error: CPointer<Int32>): CPointer<Unit>
    func ol_net_endpoint_close(endpoint: CPointer<Unit>): Int32
    func ol_net_endpoint_closed(endpoint: CPointer<Unit>): Int32
    func ol_net_endpoint_free(endpoint: CPointer<Unit>): Int32
    func ol_net_address(handle: CPointer<Unit>, which: Int32, octets: CPointer<UInt8>, capacity: Int32,
        family: CPointer<Int32>, port: CPointer<Int32>, scopeId: CPointer<Int32>): Int32
    func ol_net_prepare(engine: CPointer<Unit>, op: Int32, endpoint: CPointer<Unit>, size: Int64,
        key: Int64, error: CPointer<Int32>): CPointer<Unit>
    func ol_net_request_peer(request: CPointer<Unit>, octets: CPointer<UInt8>, family: Int32,
        port: Int32, scopeId: Int32): Int32
    func ol_net_request_buffer(request: CPointer<Unit>): CPointer<UInt8>
    func ol_net_submit(engine: CPointer<Unit>, request: CPointer<Unit>): Int32
    func ol_net_request_stop(request: CPointer<Unit>, stopCode: Int32): Int32
    func ol_net_take(engine: CPointer<Unit>): CPointer<Unit>
    func ol_net_take_fault(engine: CPointer<Unit>): Int32
    func ol_net_result_status(request: CPointer<Unit>): Int32
    func ol_net_result_count(request: CPointer<Unit>): Int64
    func ol_net_result_value(request: CPointer<Unit>): Int64
    func ol_net_result_native(request: CPointer<Unit>): Int32
    func ol_net_take_fd(request: CPointer<Unit>): Int32
    func ol_net_ack(engine: CPointer<Unit>, request: CPointer<Unit>): Int32
    func ol_net_free(request: CPointer<Unit>): Int32
    func ol_net_stop(engine: CPointer<Unit>): Unit
    func ol_net_request_shutdown(engine: CPointer<Unit>): CPointer<Unit>
    func ol_net_exit_outcome(exitControl: CPointer<Unit>): Int32
    func ol_net_exit_stage(engine: CPointer<Unit>): Int32
    func ol_net_ack_exit(engine: CPointer<Unit>): Int32
    func ol_net_destroyable(engine: CPointer<Unit>): Int32
    func ol_net_destroy(engine: CPointer<Unit>): Int32
    /* POSIX close, declared per package; used only to reclaim an owned fd. */
    func close(fd: Int32): Int32
    /*
     * Qualification only. Present in the instrumented archive, absent from the
     * shipping one, so these are referenced exclusively from the replaced
     * `network_qualification.cj`.
     */
    func ol_test_net_break_next_command(): Unit
}

/* Qualification-only parks on the dispatcher and the connection caller. */
class NetHandOffStage {
    static let BeforeAdopt: Int32 = 1
    static let AdoptedBeforeCommit: Int32 = 2
    static let Committed: Int32 = 3
    static let SealedBeforeDetach: Int32 = 4
    static let DetachedBeforeDecision: Int32 = 5
}

/* Opcodes, mirroring ol_network.h. */
class NetOp {
    static let Connect: Int32 = 1
    static let Accept: Int32 = 2
    static let ReceiveFrom: Int32 = 3
    static let SendTo: Int32 = 4
}

class NetFamily {
    static let IPv4: Int32 = 4
    static let IPv6: Int32 = 6
}

/* The ABI's "not decided" status; a decided record never reports it. */
class NetResult {
    static let NotDecided: Int32 = -4
}

class NetAddressSelector {
    static let Local: Int32 = 0
    static let Peer: Int32 = 1
}

/* One address in the ABI's own shape: raw IP octets plus family, port, scope. */
class NetAddressParts {
    let octets: Array<Byte>
    let family: Int32
    let port: Int32
    let scope: Int32

    init(octets: Array<Byte>, family: Int32, port: Int32, scope: Int32) {
        this.octets = octets
        this.family = family
        this.port = port
        this.scope = scope
    }
}

/* Splits one `std.net` address into raw IP octets for the native copy-in. */
func splitNetAddress(address: IPSocketAddress): NetAddressParts {
    let ip = address.address
    if (address.isIPv6()) {
        let ipv6 = (ip as IPv6Address).getOrThrow()
        let octets = Array<Byte>(16, repeat: 0)
        ipv6.writeBigEndian(octets)
        let scope: Int32 = match (ipv6.scopeId) {
            case Some(value) => Int32(value)
            case None => Int32(0)
        }
        return NetAddressParts(octets, NetFamily.IPv6, Int32(address.port), scope)
    }
    let ipv4 = (ip as IPv4Address).getOrThrow()
    let octets = Array<Byte>(4, repeat: 0)
    ipv4.writeBigEndian(octets)
    NetAddressParts(octets, NetFamily.IPv4, Int32(address.port), 0)
}

/* Rebuilds one `std.net` address from the ABI's octets and metadata. */
func joinNetAddress(octets: Array<Byte>, family: Int32, port: Int32, scope: Int32): IPSocketAddress {
    if (family == NetFamily.IPv6 && octets.size == 16) {
        let ipv6 = IPv6Address.readBigEndian(octets)
        let scoped = if (scope == 0) { ipv6 } else { ipv6.scope(UInt32(scope)) }
        let address: IPAddress = scoped
        return IPSocketAddress(address, UInt16(port))
    }
    if (octets.size == 4) {
        let address: IPAddress = IPv4Address.readBigEndian(octets)
        return IPSocketAddress(address, UInt16(port))
    }
    throw IllegalStateException("Native network address has an unsupported octet count")
}

/* Runs `body` with the array's octets pinned for the duration of one call. */
func withNetOctets<T>(octets: Array<Byte>, body: (CPointer<UInt8>) -> T): T {
    unsafe {
        let pin = acquireArrayRawData(octets)
        try {
            body(CPointer<UInt8>(pin.pointer))
        } finally {
            releaseArrayRawData(pin)
        }
    }
}

/* Runs `create` with a one-element Int32 out-parameter pinned. */
func withNetError(create: (CPointer<Int32>) -> CPointer<Unit>): (Option<CPointer<Unit>>, Int32) {
    let error = Array<Int32>(1, repeat: 0)
    let handle = unsafe {
        let pin = acquireArrayRawData(error)
        try {
            create(CPointer<Int32>(pin.pointer))
        } finally {
            releaseArrayRawData(pin)
        }
    }
    (if (unsafe { handle.isNull() }) { None<CPointer<Unit>> } else { Some(handle) }, error[0])
}

/*
 * Maps a refused native call's errno onto an Oros kind.
 *
 * `ECANCELED` (125) from this ABI is never a caller stop: the adapter raises it
 * only when the engine was fenced or the endpoint handle is already closing
 * (`ol_net_prepare`, `ol_net_open_endpoint`, `ol_net_submit`), which is the same
 * condition `EBADF` reports for a retired handle. A caller's own stop arrives as
 * a decided negative stop class from a submitted record, never as this errno, so
 * reporting `Cancelled` here would invent a stop the caller never requested.
 * The original errno is kept in `nativeStatus` either way.
 */
func netCallKind(errno: Int32): IOErrorKind {
    if (errno == 11 || errno == 16) {
        IOErrorKind.Busy
    } else if (errno == 125 || errno == 9) {
        IOErrorKind.Closed
    } else {
        IOErrorKind.Other
    }
}

func netCallFailure(status: Int32, message: String): IOException {
    let errno = -status
    let kind = netCallKind(errno)
    IOException(kind, 0, nativeStatus: errno,
        causes: [IOException(kind, message)])
}

/* Negative errno from a refused call, as a thrown Oros error. */
func checkNetCall(status: Int32, message: String): Unit {
    if (status >= 0) { return }
    throw netCallFailure(status, message)
}

/*
 * A decided operation. A positive status is that operation's errno; a negative
 * status is the stop class. `nativeStatus` keeps the errno observed in the same
 * generation, so a real error is never lost behind a stop.
 */
/*
 * The errno a decided operation itself observed.
 *
 * This is the syscall's own result, not an admission refusal: `ECANCELED` here
 * means the kernel reported it for this generation, so it stays `Other` with its
 * real code instead of being folded into the staging "lane is closed" class.
 * Only retirement (`EBADF`) and capacity (`EAGAIN`/`EBUSY`) keep a class of their
 * own, and an already arbitrated negative stop class never reaches this map.
 */
func netDecidedKind(errno: Int32): IOErrorKind {
    if (errno == 11 || errno == 16) {
        IOErrorKind.Busy
    } else if (errno == 9) {
        IOErrorKind.Closed
    } else {
        IOErrorKind.Other
    }
}

func netResultFailure(status: Int32, nativeStatus: Int32, transferred: Int64): IOException {
    let kind = match (status) {
        case -1 => IOErrorKind.Cancelled
        case -2 => IOErrorKind.TimedOut
        case -3 => IOErrorKind.Closed
        case _ => if (status > 0) { netDecidedKind(status) } else { IOErrorKind.Other }
    }
    let code: Int32 = if (nativeStatus > 0) { nativeStatus } else if (status > 0) { status } else { 0 }
    IOException(kind, transferred, nativeStatus: code)
}

/* Creates the engine and one reactor thread; never returns a partial engine. */
func newNetworkDriver(requestCapacity: Int64, payloadCapacity: Int64): CPointer<Unit> {
    if (requestCapacity <= 0 || payloadCapacity < 0) {
        throw IllegalArgumentException("Network capacity must be positive (payload may be zero)")
    }
    let (handle, error) = withNetError { errorPin =>
        unsafe { ol_net_new(requestCapacity, payloadCapacity, errorPin) }
    }
    match (handle) {
        case Some(engine) => engine
        case None =>
            checkNetCall(error, "Native network engine could not start")
            throw IllegalStateException("Native network engine did not initialize")
    }
}

/* Takes ownership of the completion read end exactly once. */
func takeNetworkWakeFD(engine: CPointer<Unit>): Int32 {
    let fd = unsafe { ol_net_take_wake_fd(engine) }
    if (fd < 0) { throw netCallFailure(fd, "Completion channel is not transferable") }
    fd
}

func createNetworkListener(engine: CPointer<Unit>, address: IPSocketAddress, backlog: Int32): CPointer<Unit> {
    let parts = splitNetAddress(address)
    let (handle, error) = withNetError { errorPin =>
        withNetOctets(parts.octets) { octets =>
            unsafe {
                ol_net_listener(engine, octets, parts.family, parts.port, parts.scope, backlog, errorPin)
            }
        }
    }
    match (handle) {
        case Some(endpoint) => endpoint
        case None =>
            checkNetCall(error, "Listener could not be created")
            throw IllegalStateException("Native listener was not created")
    }
}

func createNetworkDatagram(engine: CPointer<Unit>, address: IPSocketAddress): CPointer<Unit> {
    let parts = splitNetAddress(address)
    let (handle, error) = withNetError { errorPin =>
        withNetOctets(parts.octets) { octets =>
            unsafe { ol_net_datagram(engine, octets, parts.family, parts.port, parts.scope, errorPin) }
        }
    }
    match (handle) {
        case Some(endpoint) => endpoint
        case None =>
            checkNetCall(error, "Datagram socket could not be created")
            throw IllegalStateException("Native datagram socket was not created")
    }
}

/* Reads one recorded address; None when the ABI reports it was never recorded. */
func readNetworkAddress(handle: CPointer<Unit>, which: Int32): Option<IPSocketAddress> {
    let octets = Array<Byte>(16, repeat: 0)
    let family = Array<Int32>(1, repeat: 0)
    let port = Array<Int32>(1, repeat: 0)
    let scope = Array<Int32>(1, repeat: 0)
    let size = withNetOctets(octets) { buffer =>
        unsafe {
            let familyPin = acquireArrayRawData(family)
            let portPin = acquireArrayRawData(port)
            let scopePin = acquireArrayRawData(scope)
            try {
                ol_net_address(handle, which, buffer, 16, CPointer<Int32>(familyPin.pointer),
                    CPointer<Int32>(portPin.pointer), CPointer<Int32>(scopePin.pointer))
            } finally {
                releaseArrayRawData(scopePin)
                releaseArrayRawData(portPin)
                releaseArrayRawData(familyPin)
            }
        }
    }
    if (size < 0) { throw netCallFailure(size, "Recorded address could not be read") }
    if (size == 0) { return None }
    let used = if (size == 4) { 4 } else { 16 }
    let copy = Array<Byte>(used, repeat: 0)
    for (index in 0..used) { copy[index] = octets[index] }
    Some(joinNetAddress(copy, family[0], port[0], scope[0]))
}

/*
 * Stages one request, with the exact admission status. `-EBUSY` is the only
 * refusal that means "capacity"; every other NULL is a rejected staging, a
 * closed handle or allocation failure, and is reported as such.
 */
func prepareNetworkRequest(engine: CPointer<Unit>, opcode: Int32, endpoint: ?CPointer<Unit>,
    size: Int64): CPointer<Unit> {
    let endpointHandle = match (endpoint) {
        case Some(value) => value
        case None => unsafe { CPointer<Unit>() }
    }
    let error = Array<Int32>(1, repeat: 0)
    let request = unsafe {
        let pin = acquireArrayRawData(error)
        try {
            ol_net_prepare(engine, opcode, endpointHandle, size, 0, CPointer<Int32>(pin.pointer))
        } finally {
            releaseArrayRawData(pin)
        }
    }
    if (!unsafe { request.isNull() }) {
        if (error[0] != 0) { throw IllegalStateException("Staged network request reported a status") }
        return request
    }
    throw netStagingFailure(error[0])
}

/*
 * Admission refusal as its own class. Capacity is `Busy(0)`; a fenced engine is
 * `Closed`, an already-closed handle is `Closed`, and a rejected staging or an
 * allocation failure is `Other` — never a capacity claim it did not make.
 */
func netStagingFailure(status: Int32): IOException {
    let errno = -status
    let kind = match (errno) {
        case 16 => IOErrorKind.Busy
        /* A fenced engine or an already-closing endpoint handle: the staging
         * itself is closed, not cancelled by its caller. */
        case 125 => IOErrorKind.Closed
        case 9 => IOErrorKind.Closed
        /* -7 (E2BIG) arrives when one request exceeds the engine's whole
         * payload budget; that is a limit, not contention. */
        case 7 => IOErrorKind.LimitExceeded
        case _ => IOErrorKind.Other
    }
    IOException(kind, 0, nativeStatus: errno,
        causes: [IOException(kind, "Network request admission was refused")])
}

func setNetworkRequestPeer(request: CPointer<Unit>, address: IPSocketAddress): Unit {
    let parts = splitNetAddress(address)
    let status = withNetOctets(parts.octets) { octets =>
        unsafe { ol_net_request_peer(request, octets, parts.family, parts.port, parts.scope) }
    }
    checkNetCall(status, "Request peer address could not be set")
}

/*
 * Copies the caller's bytes straight into the native payload this request
 * already reserved. Nothing is staged into a second managed array first, so an
 * oversize source is rejected by the reservation instead of being copied.
 */
func writeNetworkPayload(request: CPointer<Unit>, source: ByteView, size: Int64): Unit {
    if (size <= 0) { return }
    if (size > source.size) { throw IllegalArgumentException("Datagram payload exceeds its declared length") }
    unsafe {
        let buffer = ol_net_request_buffer(request)
        if (buffer.isNull()) { throw IllegalStateException("Network request has no payload buffer") }
        for (index in 0..size) { buffer.write(index, source[index]) }
    }
}

/* Copies the decided prefix into caller storage; never reads past `count`. */
func readNetworkPayload(request: CPointer<Unit>, destination: Array<Byte>, count: Int64): Unit {
    if (count <= 0) { return }
    if (count > destination.size) { throw IllegalStateException("Decided prefix exceeds caller storage") }
    unsafe {
        let buffer = ol_net_request_buffer(request)
        if (buffer.isNull()) { throw IllegalStateException("Network request has no payload buffer") }
        for (index in 0..count) { destination[index] = buffer.read(index) }
    }
}

/* Reclaims a descriptor this adapter already owns, after a failed hand-off. */
func closeOwnedFD(fd: Int32): Unit {
    if (fd < 0) { return }
    unsafe { close(fd); () }
}

func netHandleIdentity(handle: CPointer<Unit>): UIntNative {
    unsafe { handle.toUIntNative() }
}

/*
 * Requests endpoint closure without waiting. The descriptor may already be gone
 * (no request referenced it), so the closed probe is sampled to finish the
 * handle only when the close is already complete; otherwise the caller keeps
 * the handle registered until its last request settles.
 */
func requestEndpointClose(endpoint: CPointer<Unit>): Unit {
    checkNetCall(unsafe { ol_net_endpoint_close(endpoint) }, "Endpoint close was refused")
}

/* 1 once the endpoint descriptor is really gone, 0 while a request owns it. */
func endpointClosed(endpoint: CPointer<Unit>): Bool {
    unsafe { ol_net_endpoint_closed(endpoint) } == 1
}

/*
 * Frees a closed endpoint handle. Returns false when a request still references
 * the endpoint (its native record is not finished), which is the caller's
 * signal to retry after the last decided record rather than a fault.
 */
func freeClosedEndpoint(endpoint: CPointer<Unit>): Bool {
    let status = unsafe { ol_net_endpoint_free(endpoint) }
    if (status == 0) { return true }
    if (status == -16) { return false }
    throw netCallFailure(status, "Endpoint handle is still in use")
}

/*
 * Confirms the reactor thread is joined and its final control state retired.
 * Admission was already fenced by the caller, which drained every decided
 * record first; this only observes the join and releases the handle. Waiting is
 * on the native join confirmation and the destroyable handshake, never a
 * periodic probe of unrelated state.
 */
func retireNetworkDriver(engine: CPointer<Unit>): Int32 {
    unsafe { ol_net_stop(engine) }
    let confirmation = unsafe { ol_net_request_shutdown(engine) }
    if (unsafe { confirmation.isNull() }) {
        throw IllegalStateException("Missing network exit confirmation")
    }
    var outcome = unsafe { ol_net_exit_outcome(confirmation) }
    while (outcome == 0) {
        /* The reactor thread publishes this outcome in response to our own
         * shutdown request, so the spin is the join observation itself. */
        outcome = unsafe { ol_net_exit_outcome(confirmation) }
    }
    if (outcome != 1) { throw netCallFailure(outcome, "Network reactor could not join") }
    checkNetCall(unsafe { ol_net_ack_exit(engine) }, "Network exit confirmation is not ready")
    while (unsafe { ol_net_destroyable(engine) } == 0) {
        /* Only control references the caller already retired can remain. */
    }
    /* The joined reactor cannot publish another completion or fault. The
     * final hint might have failed after the managed dispatcher drained. */
    let fault = unsafe { ol_net_take_fault(engine) }
    checkNetCall(unsafe { ol_net_destroy(engine) }, "Network engine still owns control state")
    fault
}
