/* Adapted from Wirestack d496a242 src/internal/tls_engine/connection_test.cj
 * and src/internal/trust/trust_test.cj (Apache-2.0). The provider owns the
 * plaintext. A deadline is observed only after the shutdown wait registers it. */
package oros.tls

import oros.bytes.ByteView
import oros.io.{DirectReader, DirectWriter, IOOptions}
import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant, WakeToken}
import std.env.getVariable
import std.fs.{Directory, File, removeIfExists}
import std.net.IPAddress
import std.sync.Monitor
import std.unittest.*
import std.unittest.testmacro.*

class ShutdownWaitClock <: Clock {
    let base = ManualClock()
    private let gate = Monitor()
    private var registered: ?MonotonicInstant = None

    public func now(): MonotonicInstant { base.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = base.scheduleWake(at, onDue)
        synchronized(gate) {
            registered = Some(at)
            gate.notifyAll()
        }
        alarm
    }

    func awaitRegistration(due: MonotonicInstant): Unit {
        synchronized(gate) {
            while (registered.isNone()) { gate.wait() }
            if (registered != Some(due)) { throw IllegalStateException("Shutdown changed its deadline") }
        }
    }
}

// Shutdown has already requested a record. Do not notify the test until the
// real stop and deadline subscriptions are installed.
class ShutdownRecordReader <: DirectReader {
    let time = ManualClock()
    private let gate = Monitor()
    private var entered = false
    private var ready = false
    public prop clock: Clock { get() { time } }

    func awaitRead(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }
    func deliver(): Unit { synchronized(gate) { ready = true; gate.notifyAll() } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                if (entered) { throw IllegalStateException("Unexpected second record read") }
                entered = true
                gate.notifyAll()
                while (!ready) {
                    options.checkActive(clock)
                    gate.wait()
                }
                options.checkActive(clock)
                destination[0] = 9u8
                1i64
            }
        })
    }
}

class BoundaryOwnershipEngine <: TlsEngine {
    var closes = 0
    var written = Array<Byte>()

    public func handshakeStep(): TlsHandshakeStep { TlsHandshakeStep.Complete }
    public func pendingCiphertext(): Int64 { 0 }
    public func drainCiphertext(_: Array<Byte>): Int64 { 0 }
    public func feedCiphertext(_: ByteView): Int64 { throw IllegalStateException("Unexpected peer record") }
    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead {
        destination[0] = 42u8
        TlsPlaintextRead.Data(1)
    }
    public func writePlaintext(source: ByteView): TlsPlaintextWrite {
        written = source.toArray()
        TlsPlaintextWrite.Consumed(source.size)
    }
    public func shutdownStep(): TlsShutdownStep { TlsShutdownStep.Complete }
    public func close(): Unit { closes++ }
    public func isClosed(): Bool { closes != 0 }
}

class ForbiddenRecordIO <: DirectReader & DirectWriter {
    private let time = ManualClock()
    var calls = 0
    public prop clock: Clock { get() { time } }
    public func read(_: Array<Byte>, options!: IOOptions): Int64 {
        calls++
        throw IllegalStateException("Unexpected record read")
    }
    public func write(_: ByteView, options!: IOOptions): Int64 {
        calls++
        throw IllegalStateException("Unexpected record write")
    }
}

@Test
func directReferenceConstructorsCannotCrossSanFamilies(): Unit {
    let address = IPAddress.parse("127.0.0.1")
    let names = TlsSubjectAltNames(["127.0.0.1", "Example.Test"], Array<IPAddress>())
    let noIp = @AssertThrows[TlsIdentityException](names.verify(TlsReferenceIdentity.ip(address)))
    @Expect(noIp.code, TlsIdentityErrorCode.NoMatchingIpSan)
    let ipOnly = TlsSubjectAltNames(Array<String>(), [address])
    let noName = @AssertThrows[TlsIdentityException](ipOnly.verify(TlsReferenceIdentity.Dns("127.0.0.1")))
    @Expect(noName.code, TlsIdentityErrorCode.NoMatchingDnsSan)
    let matched = ipOnly.verify(TlsReferenceIdentity.ip(address))
    @Expect(matched.referenceIdentity.startsWith("ip:") && matched.matchedSubjectAlternativeName.startsWith("ip:"))
    @Expect(!matched.wildcard)
    let direct = names.verify(TlsReferenceIdentity.Dns("EXAMPLE.TEST"))
    @Expect(direct.referenceIdentity == "example.test" && direct.matchedSubjectAlternativeName == "example.test")
    @Expect(!direct.wildcard)
}

// Provider-neutral context keys use canonical material, not a fixed-length
// digest. The test exercises key separation, not X.509 verification.
@Test
func trustPolicySeparatesCombinedRootsAndPinMaterial(): Unit {
    let roots = TlsCertificateChain([TlsCertificate([0x30u8, 0x03, 0x02, 0x01, 0x01])])
    let changed = TlsCertificateChain([TlsCertificate([0x30u8, 0x03, 0x02, 0x01, 0x02])])
    let custom = TlsTrustPolicy.customRoots(roots)
    @Expect(custom.contextIdentity, TlsTrustPolicy.customRoots(roots).contextIdentity)
    @Expect(custom.contextIdentity != TlsTrustPolicy.customRoots(changed).contextIdentity)
    let pin = { byte: Byte => TlsTrustPolicy.pinnedPublicKeys([TlsSubjectPublicKeyPin(Array<Byte>(32, repeat: byte))]) }
    let pinned = pin(9u8)
    @Expect(pinned.pinsSnapshot().size, 1)
    @Expect(pinned.contextIdentity, pin(9u8).contextIdentity)
    @Expect(pinned.contextIdentity != pin(4u8).contextIdentity)
    @Expect(pinned.contextIdentity != TlsTrustPolicy.system().contextIdentity)
    let base = Directory.createTemp(getVariable("TMPDIR") ?? "/tmp").toString()
    try {
        let path = base + "/ca.pem"
        File.writeTo(path, [0x41u8])
        let source = TlsSystemTrustSource.caBundle(path)
        let combined = TlsTrustPolicy.systemPlusCustomRoots(source, roots)
        let snapshot = TlsTrustPolicy.systemSnapshot(source)
        @Expect(combined.kind, TlsTrustPolicyKind.SystemPlusCustomRoots)
        @Expect(combined.contextIdentity != custom.contextIdentity && combined.contextIdentity != snapshot.contextIdentity)
        @Expect(combined.contextIdentity != TlsTrustPolicy.system().contextIdentity)
    } finally { removeIfExists(base, recursive: true) }
}
