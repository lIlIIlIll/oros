package oros.http

@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class H2StreamResourceKeyAssembly <: HttpConnectionAssembly {
    public prop clock: Clock { get() { SystemClock() } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        throw IllegalStateException("resource-key fixture must not assemble")
    }
}

@When[test]
@Test
class Http2StreamResourceTest {
    private func request(path: String): Http2OutgoingRequest {
        Http2OutgoingRequest("GET",
            encodeHttp2RequestFields("GET", "http", "example.test", path, []), true)
    }

    private func resourceKey(): HttpResourceKey {
        HttpResourceKey(HttpOrigin.parse("http://example.test/"), HttpRoute(H2StreamResourceKeyAssembly()))
    }

    private func resourceGroup(streamLimit: Int64): HttpAdmissionGroup {
        let ample = HttpResourceCaps(4, 4, 4)
        let streams = HttpResourceCaps(streamLimit, streamLimit, streamLimit)
        HttpAdmissionGroup(HttpResourcePolicy(ample, ample, streams, 4), 0)
    }

    @TestCase
    func pooledStreamChargeSurvivesPeerEndAndCapacityRefusalDoesNotConsumeAnId(): Unit {
        let group = resourceGroup(1)
        let fixture = ConnectionFixture(true)
        fixture.connection.resourceKey = Some(resourceKey())
        try {
            fixture.start()
            fixture.handshake()
            @Expect(fixture.connection.permitsIdleReclaim())

            let first = fixture.inScope({ =>
                fixture.connection.tryOpenPooledRequest(request("/first"), IOOptions(), group: Some(group))
                    .getOrThrow()
            })
            let firstHead = fixture.nextFrame(1u8)
            @Expect(firstHead.header.streamId.value, first.id.value)
            @Expect(group.resourceSnapshot().getOrThrow().total.reservedStreams, 0)
            @Expect(group.resourceSnapshot().getOrThrow().total.activeStreams, 1)
            @Expect(!fixture.connection.permitsIdleReclaim())

            let refused = @AssertThrows[IOException](fixture.inScope({ =>
                fixture.connection.tryOpenPooledRequest(request("/denied"), IOOptions(), group: Some(group))
                    .getOrThrow()
            }))
            @Expect(refused.kind, IOErrorKind.Busy)
            @Expect(refused.transferred, 0)
            @Expect(group.resourceSnapshot().getOrThrow().total.activeStreams, 1)

            fixture.respondScoped(first.id, 204, [])
            @Expect(fixture.inScope({ => first.awaitResponse() }).status, 204)
            // Peer END_STREAM retires wire state, not the consumer's stream lease.
            @Expect(group.resourceSnapshot().getOrThrow().total.activeStreams, 1)
            @Expect(fixture.connection.permitsIdleReclaim())

            fixture.inScope({ => first.close() })
            fixture.inScope({ => first.close() })
            @Expect(group.resourceSnapshot().getOrThrow().total.activeStreams, 0)
            @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())

            let next = fixture.inScope({ =>
                fixture.connection.tryOpenPooledRequest(request("/after-refusal"), IOOptions(), group: Some(group))
                    .getOrThrow()
            })
            @Expect(next.id.value, 3u32)
            let nextHead = fixture.nextFrame(1u8)
            @Expect(nextHead.header.streamId.value, next.id.value)
            fixture.inScope({ => next.close() })
            @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
        } finally { fixture.close() }
    }

    @TestCase
    func failedUnpublishedHeadersReturnTheirStreamReservation(): Unit {
        let group = resourceGroup(3)
        let fixture = ConnectionFixture(true, connectionLimits: Http2ConnectionLimits(maxPendingWrites: 1u32))
        fixture.connection.resourceKey = Some(resourceKey())
        try {
            fixture.start()
            fixture.handshake()
            fixture.pauseWriter()

            let first = fixture.inScope({ =>
                fixture.connection.tryOpenPooledRequest(request("/queued"), IOOptions(), group: Some(group))
                    .getOrThrow()
            })
            fixture.awaitWriter()
            // The writer has already claimed the first batch. Fill the one pending slot.
            let second = fixture.inScope({ =>
                fixture.connection.tryOpenPooledRequest(request("/pending"), IOOptions(), group: Some(group))
                    .getOrThrow()
            })
            @Expect(group.resourceSnapshot().getOrThrow().total.activeStreams, 2)

            let _ = @AssertThrows[Http2WriteQueueFullException](fixture.inScope({ =>
                fixture.connection.tryOpenPooledRequest(request("/unpublished"), IOOptions(), group: Some(group))
            }))
            let afterFailure = group.resourceSnapshot().getOrThrow().total
            @Expect(afterFailure.activeStreams, 2)
            @Expect(afterFailure.reservedStreams, 0)
            @Expect(afterFailure.highWaterStreams, 3)

            // If the failed attempt retained its permit, this retry would be
            // refused by the group instead of reaching the still-full writer.
            let _ = @AssertThrows[Http2WriteQueueFullException](fixture.inScope({ =>
                fixture.connection.tryOpenPooledRequest(request("/retry"), IOOptions(), group: Some(group))
            }))
            let afterRetry = group.resourceSnapshot().getOrThrow().total
            @Expect(afterRetry.activeStreams, 2)
            @Expect(afterRetry.reservedStreams, 0)
            @Expect(afterRetry.highWaterStreams, 3)

            fixture.resumeWriter()
            let firstHead = fixture.nextFrame(1u8)
            @Expect(firstHead.header.streamId.value, first.id.value)
            @Expect(fixture.nextFrame(1u8).header.streamId.value, second.id.value)
            fixture.respondScoped(second.id, 204, [])
            @Expect(fixture.inScope({ => second.awaitResponse() }).status, 204)
            fixture.inScope({ => second.close() })
            fixture.respondScoped(first.id, 204, [])
            @Expect(fixture.inScope({ => first.awaitResponse() }).status, 204)
            fixture.inScope({ => first.close() })
            @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
        } finally {
            fixture.resumeWriter()
            fixture.close()
        }
    }

    @TestCase
    func failedCutoffDetachAfterCommitRetiresTheUnpublishedMeteredView(): Unit {
        let group = resourceGroup(1)
        let clock = BufferClock()
        let fixture = ConnectionFixture(true, clock: clock)
        fixture.connection.resourceKey = Some(resourceKey())
        let failure = IllegalStateException("cutoff detach")
        let seen = [-1]
        try {
            fixture.start()
            fixture.handshake()
            clock.detached = { =>
                seen[0] = group.resourceSnapshot().getOrThrow().total.activeStreams
                throw failure
            }
            let outgoing = Http2OutgoingRequest("GET", request("/detach").fields, true,
                writeTimeout: Some(Duration.second))
            let error = @AssertThrows[IllegalStateException](fixture.inScope({ =>
                fixture.connection.tryOpenPooledRequest(outgoing, IOOptions(), group: Some(group))
            }))
            @Expect(refEq(error, failure))
            @Expect(seen[0], 1)
            @Expect(clock.time.pending, 0)
            @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
            clock.detached = { => () }
            let next = fixture.inScope({ =>
                fixture.connection.tryOpenPooledRequest(request("/after"), IOOptions(), group: Some(group))
                    .getOrThrow()
            })
            @Expect(next.id.value, 3u32)
            fixture.inScope({ => next.close() })
            @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
        } finally { fixture.close() }
    }

    @TestCase
    func standaloneAndWaiterOnlyStreamOpeningsRemainUnmetered(): Unit {
        let group = HttpAdmissionGroup(0)
        let fixture = ConnectionFixture(true)
        fixture.connection.resourceKey = Some(resourceKey())
        try {
            fixture.start()
            fixture.handshake()
            let pooled = fixture.inScope({ =>
                fixture.connection.tryOpenPooledRequest(request("/waiter-only"), IOOptions(), group: Some(group))
                    .getOrThrow()
            })
            @Expect(group.resourceSnapshot().isNone())
            let _ = fixture.nextFrame(1u8)
            fixture.respondScoped(pooled.id, 204, [])
            @Expect(fixture.inScope({ => pooled.awaitResponse() }).status, 204)
            fixture.inScope({ => pooled.close() })

            let direct = fixture.inScope({ =>
                fixture.connection.openRequest("GET", "http", "example.test", "/direct",
                    endStreamOnHeaders: true)
            })
            @Expect(group.resourceSnapshot().isNone())
            fixture.inScope({ => direct.close() })
        } finally { fixture.close() }
    }
}
