package oros.tls

@When[test]
import oros.testing.ManualClock
@When[test]
import std.net.IPAddress
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func recapturingTheSameTicketCannotExtendAbsoluteExpiry(): Unit {
    let clock = ManualClock(); let cache = TlsSessionCache(maximumEntries: 2, maximumEncodedBytes: 16, maximumOneSessionBytes: 8, clock: clock)
    let key = TlsSessionKey("peer", "h2", "root", "none", "provider", "modern", 1u64)
    let encoded: Array<Byte> = [0x41, 0x42]
    try {
        @Expect(cache.put(key, encoded, 5u64)); clock.advance(Duration.second * 4)
        let copy = cache.take(key).getOrThrow(); copy[0] = 0
        @Expect(cache.put(key, encoded, 180u64))
        @Expect(cache.take(key).getOrThrow(), [0x41u8, 0x42u8])
        @Expect(cache.snapshot().encodedBytes, 2)
        clock.advance(Duration.second)
        @Expect(cache.snapshot().entries, 0); @Expect(cache.snapshot().encodedBytes, 0); @Expect(cache.take(key).isNone())
        @Expect(!cache.putUntil(key, encoded, clock.now()))
        @Expect(cache.put(key, encoded, 1u64, singleUse: true)); @Expect(cache.take(key).isSome() && cache.take(key).isNone())
    } finally { cache.close() }
}

@When[test]
@Test
func producedServiceKeysIsolateAuthoritySniKindAndContextEpoch(): Unit {
    let manifest = TlsProviderManifest("peer", "1", "fp", "provider", "0", 0xffffu64)
    let caps = TlsCapabilities.fromManifest(manifest, systemTrustAvailable: true)
    let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate([0x30u8])]))
    let a = TlsClientContext.builder(caps).trust(trust).alpn(["h2"]).build()
    let b = TlsClientContext.builder(caps).trust(trust).alpn(["h2"]).build()
    let ip = TlsReferenceIdentity.ip(IPAddress.tryParse("192.0.2.1").getOrThrow())
    let dns = TlsReferenceIdentity.Dns("192.0.2.1")
    let absent = None<String>
    let key = a.sessionKey(ip, absent, 443u16)
    let cache = TlsSessionCache()
    try {
        @Expect(cache.put(key, [0x15u8], 60u64))
        for (other in [a.sessionKey(dns, absent, 443u16), a.sessionKey(ip, Some("peer.test"), 443u16),
            a.sessionKey(ip, absent, 8443u16), b.sessionKey(ip, absent, 443u16)]) {
            @Expect(cache.take(other).isNone())
        }
        @Expect(cache.take(a.sessionKey(ip, absent, 443u16)).getOrThrow(), [0x15u8])
        let named = a.sessionKey(TlsReferenceIdentity.Dns("PEER.TEST."), Some("WWW.TEST."), 443u16)
        @Expect(cache.put(named, [0x22u8], 60u64))
        @Expect(cache.take(a.sessionKey(TlsReferenceIdentity.dns("peer.test"), Some("www.test"), 443u16)).getOrThrow(), [0x22u8])
    } finally { cache.close() }
}
