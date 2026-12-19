import Foundation
@_spi(RavenTesting) @testable import EvolveLogs
import XCTest

final class RavenIdentityTests: XCTestCase {
    var harness: RavenHarness!

    override func setUp() {
        harness = RavenHarness()
        Stub.reset()
        RavenTestHooks.resetClock()
    }

    override func tearDown() {
        harness.cleanUp()
        RavenTestHooks.setSleeper(nil)
    }

    func testAnonIdIsAStableULIDAndResetKeepsTheInstallID() throws {
        let first = harness.client()
        let anon = try XCTUnwrap(first.raven.anonId())
        XCTAssertEqual(anon.count, 26)
        XCTAssertTrue(ULID.isValid(anon))
        first.shutdown()

        let second = harness.client()
        XCTAssertEqual(second.raven.anonId(), anon)
        let install = second.installID
        second.raven.reset()
        let next = try XCTUnwrap(second.raven.anonId())
        XCTAssertNotEqual(next, anon)
        XCTAssertEqual(second.raven.distinctId(), next)
        XCTAssertEqual(second.installID, install)
    }

    func testIdentifyPersistsAcrossAFreshClient() {
        let first = harness.client()
        first.raven.identify("u_42")
        first.shutdown()
        XCTAssertEqual(harness.client().raven.distinctId(), "u_42")
    }

    func testLogoutThenLoginAsSomeoneElseSharesNothing() throws {
        let client = harness.client()
        client.raven.identify("alice")
        client.raven.track("alice_event")
        client.raven.reset()
        client.raven.identify("bob")
        client.raven.track("bob_event")
        client.raven.flush()
        let events = trackedEvents()
        let bob = try XCTUnwrap(events.first { $0["event"] as? String == "bob_event" })
        let alice = try XCTUnwrap(events.first { $0["event"] as? String == "alice_event" })
        XCTAssertEqual(bob["distinctId"] as? String, "bob")
        XCTAssertNotEqual(bob["anonId"] as? String, alice["anonId"] as? String)
        XCTAssertNotEqual(bob["sessionId"] as? String, alice["sessionId"] as? String)
        let afterReset = events.drop { $0["event"] as? String != "bob_event" }
        XCTAssertFalse(afterReset.contains { $0["distinctId"] as? String == "alice" })
    }

    func testRavenOffCreatesNoQueueAndNoIdentity() {
        let client = harness.client(ravenEnabled: false)
        client.raven.track("ignored")
        XCTAssertNil(client.raven.anonId())
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.ravenDirectory.path))
        XCTAssertNil(harness.storage.string(forKey: "anonId"))
    }

    func testAServerKeyNeverEnablesRaven() {
        let client = harness.client(key: "evk_server_secret")
        XCTAssertNil(client.raven.anonId())
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.ravenDirectory.path))
    }

    func testACustomLogsURLThatIsNotLogsDisablesRaven() {
        let client = harness.client(url: "https://proxy.example.test/ingest")
        XCTAssertNil(client.raven.anonId())
    }

    func testOptOutPersistsClearsTheQueueAndWritesNoIdentifier() {
        let client = harness.client()
        client.raven.track("queued")
        client.raven.optOut()
        XCTAssertEqual(queuedEvents(harness.ravenDirectory).count, 0)
        client.shutdown()

        // A fresh install that opts out before anything else stores nothing.
        let fresh = RavenHarness()
        defer { fresh.cleanUp() }
        let other = fresh.client()
        other.raven.optOut()
        other.raven.reset()
        other.raven.identify("u_1")
        XCTAssertNil(fresh.storage.string(forKey: "anonId"))
        XCTAssertNil(fresh.storage.string(forKey: "distinctId"))

        let again = harness.client()
        again.raven.track("while_out")
        again.raven.flush()
        XCTAssertTrue(trackedEvents().isEmpty)
        again.raven.optIn()
        again.raven.track("back")
        again.raven.flush()
        XCTAssertEqual(trackedEvents().compactMap { $0["event"] as? String }, ["$session_start", "back"])
    }
}

final class RavenQueueTests: XCTestCase {
    override func setUp() { RavenTestHooks.resetClock() }

    func testOneThousandAndOneEventsKeepTheNewestThousand() throws {
        let dir = tempQueueDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = try XCTUnwrap(RavenQueue(directory: dir, maxEvents: 1000, maxAge: 604_800))
        for i in 0 ..< 1001 {
            queue.append(Data("{\"ts\":\"\(RavenClock.iso(Date()))\",\"n\":\(i)}".utf8))
        }
        XCTAssertEqual(queue.count, 1000)
        XCTAssertEqual(queue.dropped, 1)
        let first = try XCTUnwrap(queue.nextBatch(now: Date()).first)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: first.data) as? [String: Any])
        XCTAssertEqual(obj["n"] as? Int, 1)
    }

    func testEventsPastSevenDaysAreDroppedAtDrainAndCounted() throws {
        let dir = tempQueueDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = try XCTUnwrap(RavenQueue(directory: dir, maxEvents: 1000, maxAge: 604_800))
        let old = Date().addingTimeInterval(-8 * 86400)
        queue.append(Data("{\"ts\":\"\(RavenClock.iso(old))\",\"n\":0}".utf8))
        queue.append(Data("{\"ts\":\"\(RavenClock.iso(Date().addingTimeInterval(-3 * 86400)))\",\"n\":1}".utf8))
        let batch = queue.nextBatch(now: Date())
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(queue.dropped, 1)
    }

    func testATempFileLeftByAKillMidWriteIsIgnored() throws {
        let dir = tempQueueDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = try XCTUnwrap(RavenQueue(directory: dir, maxEvents: 1000, maxAge: 604_800))
        try Data("{\"ts\":".utf8).write(to: dir.appendingPathComponent(".dat.nosync1234.queue-000000000001-x.json.tmp"))
        queue.append(Data("{\"ts\":\"\(RavenClock.iso(Date()))\"}".utf8))
        XCTAssertEqual(queue.nextBatch(now: Date()).count, 1)
        XCTAssertEqual(queue.dropped, 0)
    }

    func testAnAppOfflineForThreeDaysSendsItsEventsOnceWithTheSameIds() throws {
        let harness = RavenHarness()
        defer { harness.cleanUp() }
        stubResponses([(503, [:])])
        let sleeps = SleepRecorder()
        sleeps.install()
        defer { RavenTestHooks.setSleeper(nil) }
        let offline = harness.client()
        offline.raven.track("while_offline")
        offline.raven.flush()
        let firstIDs = Set(trackedEvents().compactMap { $0["id"] as? String })
        XCTAssertEqual(queuedEvents(harness.ravenDirectory).count, 2)

        RavenTestHooks.advanceClock(milliseconds: 3 * 86_400_000)
        stubResponses([(202, [:])])
        let reopened = harness.client()
        reopened.raven.flush()
        let sent = trackedEvents()
        XCTAssertEqual(Set(sent.compactMap { $0["id"] as? String }), firstIDs)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(queuedEvents(harness.ravenDirectory).count, 0)
    }
}

final class RavenTransportTests: XCTestCase {
    var harness: RavenHarness!
    var sleeps: SleepRecorder!

    override func setUp() {
        harness = RavenHarness()
        sleeps = SleepRecorder()
        sleeps.install()
        RavenTestHooks.resetClock()
    }

    override func tearDown() {
        harness.cleanUp()
        RavenTestHooks.setSleeper(nil)
    }

    func testSixHundredEventsLeaveAsFiveHundredAndOneHundred() {
        Stub.reset()
        let client = harness.client()
        for i in 0 ..< 599 { client.raven.track("e", props: ["i": i]) }
        client.raven.flush()
        XCTAssertEqual(trackRequests().map { ($0["batch"] as? [Any])?.count ?? 0 }, [500, 100])
        XCTAssertNotNil(trackRequests().first?["sentAt"] as? String)
    }

    func testA413SplitsTheBatchInHalfAndRetries() {
        stubResponses([(413, [:]), (202, [:]), (202, [:])])
        let client = harness.client()
        for _ in 0 ..< 499 { client.raven.track("e") }
        client.raven.flush()
        XCTAssertEqual(trackRequests().map { ($0["batch"] as? [Any])?.count ?? 0 }, [500, 250, 250])
        XCTAssertEqual(client.ravenDroppedCount, 0)
    }

    func testA429HonoursRetryAfterAndRetriesWithTheSameIds() {
        stubResponses([(429, ["Retry-After": "2"]), (202, [:])])
        let client = harness.client()
        client.raven.track("e")
        client.raven.flush()
        XCTAssertEqual(sleeps.recorded, [2])
        let batches = trackRequests().map { ($0["batch"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }
        XCTAssertEqual(batches.count, 2)
        XCTAssertEqual(batches[0], batches[1])
    }

    func testRetryAfterIsCappedAndParsedSafely() {
        XCTAssertEqual(RavenBackoff.delaySeconds(attempt: 1, retryAfter: "120"), 30)
        XCTAssertEqual(RavenBackoff.delaySeconds(attempt: 1, retryAfter: "-5"), 0)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let header = formatter.string(from: now.addingTimeInterval(5))
        XCTAssertEqual(RavenBackoff.delaySeconds(attempt: 1, retryAfter: header, now: now), 5, accuracy: 1)
        let jitter = RavenBackoff.delaySeconds(attempt: 3, retryAfter: "soon")
        XCTAssertTrue((0 ... 4).contains(jitter))
    }

    func testFiveFailedAttemptsKeepTheEventsOnDisk() {
        stubResponses([(503, [:])])
        let client = harness.client()
        client.raven.track("e")
        client.raven.flush()
        XCTAssertEqual(trackRequests().count, 5)
        XCTAssertEqual(sleeps.recorded.count, 4)
        XCTAssertEqual(queuedEvents(harness.ravenDirectory).count, 2)
    }

    func testARefusedKeyStopsSendingAndKeepsTheEvents() {
        stubResponses([(401, [:])])
        let client = harness.client()
        client.raven.track("a")
        client.raven.flush()
        client.raven.track("b")
        client.raven.flush()
        XCTAssertEqual(trackRequests().count, 1)
        XCTAssertEqual(queuedEvents(harness.ravenDirectory).count, 3)
    }

    func testABadRequestIsDroppedNotRetried() {
        stubResponses([(400, [:])])
        let client = harness.client()
        client.raven.track("a")
        client.raven.flush()
        XCTAssertEqual(trackRequests().count, 1)
        XCTAssertEqual(client.ravenDroppedCount, 2)
        XCTAssertEqual(queuedEvents(harness.ravenDirectory).count, 0)
    }

    func testTrackPostsToTheDerivedTrackURLWithTheIdentityHeaders() throws {
        Stub.reset()
        let client = harness.client()
        client.raven.track("e")
        client.raven.flush()
        let request = try XCTUnwrap(Stub.recorded.first { $0.url.path.hasSuffix("/track") })
        XCTAssertEqual(request.url.absoluteString, "https://stub.evolv.test/api/public/v1/track")
        XCTAssertEqual(request.headers["Authorization"], "Bearer evk_pub_test")
        XCTAssertEqual(request.headers["x-evolve-install-id"], client.installID)
    }
}

final class RavenEventTests: XCTestCase {
    var harness: RavenHarness!

    override func setUp() {
        harness = RavenHarness()
        Stub.reset()
        RavenTestHooks.resetClock()
    }

    override func tearDown() { harness.cleanUp() }

    private func sent(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(trackedEvents().first { $0["event"] as? String == name })
    }

    func testPropsAreCappedTruncatedRedactedAndCleaned() throws {
        let client = harness.client()
        let many = Dictionary(uniqueKeysWithValues: (0 ..< 300).map { ("k\($0)", $0 as Any) })
        client.raven.track("many", props: many)
        // 5 KB of a 3-byte character: the cut must land on a boundary.
        client.raven.track("long", props: ["v": String(repeating: "€", count: 1700)])
        client.raven.track("mixed", props: [
            "password": "hunter2",
            "nested": ["access_token": "t", "ok": 1],
            "nan": Double.nan,
            "inf": Double.infinity,
            "flag": true,
            "when": Date(timeIntervalSince1970: 0),
        ])
        client.raven.flush()

        XCTAssertEqual((try sent("many")["props"] as? [String: Any])?.count, 255)
        let long = try XCTUnwrap((try sent("long")["props"] as? [String: Any])?["v"] as? String)
        XCTAssertTrue(long.hasSuffix(RavenCaps.truncatedSuffix))
        XCTAssertEqual(long.dropLast(RavenCaps.truncatedSuffix.count).utf8.count, 1023)
        let mixed = try XCTUnwrap(try sent("mixed")["props"] as? [String: Any])
        XCTAssertEqual(mixed["password"] as? String, "[redacted]")
        XCTAssertEqual((mixed["nested"] as? [String: Any])?["access_token"] as? String, "[redacted]")
        XCTAssertNil(mixed["nan"])
        XCTAssertNil(mixed["inf"])
        XCTAssertEqual(mixed["flag"] as? Bool, true)
        XCTAssertEqual(mixed["when"] as? String, "1970-01-01T00:00:00.000Z")
    }

    func testReservedEmptyAndLongNames() throws {
        let client = harness.client()
        client.raven.track("$foo")
        client.raven.track("   ")
        client.raven.track(String(repeating: "n", count: 250))
        client.raven.flush()
        let names = trackedEvents().compactMap { $0["event"] as? String }
        XCTAssertFalse(names.contains("$foo"))
        XCTAssertEqual(names.last?.count, 200)
    }

    func testContextNamesTheLibraryAndCarriesNoAdvertisingIdOrAddress() throws {
        let client = harness.client(version: "2.3.4", build: "77")
        client.raven.track("e")
        client.raven.flush()
        let context = try XCTUnwrap(try sent("e")["context"] as? [String: Any])
        XCTAssertEqual((context["library"] as? [String: Any])?["name"] as? String, "e-volv-logs-swift")
        XCTAssertNotNil((context["os"] as? [String: Any])?["name"] as? String)
        XCTAssertEqual((context["app"] as? [String: Any])?["version"] as? String, "2.3.4")
        XCTAssertEqual((context["app"] as? [String: Any])?["build"] as? String, "77")
        let text = String(data: try JSONSerialization.data(withJSONObject: context), encoding: .utf8)!.lowercased()
        for banned in ["idfa", "advertising", "\"ip\"", "carrier", "location"] {
            XCTAssertFalse(text.contains(banned), banned)
        }
    }

    func testULIDsAreValidAndSortInMintOrder() {
        let now = Date()
        let ids = (0 ..< 2000).map { _ in ULID.make(now: now) }
        XCTAssertTrue(ids.allSatisfy(ULID.isValid))
        XCTAssertEqual(ids, ids.sorted())
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testScreenRecordsNamePlusProps() throws {
        let client = harness.client()
        client.raven.screen("Checkout", props: ["step": 2])
        client.raven.flush()
        let props = try XCTUnwrap(try sent("$screen")["props"] as? [String: Any])
        XCTAssertEqual(props["name"] as? String, "Checkout")
        XCTAssertEqual(props["step"] as? Int, 2)
    }

    func testRevenueUsesCanonicalProperties() throws {
        let client = harness.client()
        client.raven.revenue(
            amount: -12.5,
            currency: "usd",
            productId: "pro",
            quantity: 1,
            props: ["coupon": "launch"]
        )
        client.raven.flush()
        let props = try XCTUnwrap(try sent("$revenue")["props"] as? [String: Any])
        XCTAssertEqual(props["$amount"] as? Double, -12.5)
        XCTAssertEqual(props["$currency"] as? String, "USD")
        XCTAssertEqual(props["$product_id"] as? String, "pro")
        XCTAssertEqual(props["$quantity"] as? Double, 1)
        XCTAssertEqual(props["coupon"] as? String, "launch")
    }
}

final class RavenLifecycleTests: XCTestCase {
    var harness: RavenHarness!

    override func setUp() {
        harness = RavenHarness()
        Stub.reset()
        RavenTestHooks.resetClock()
    }

    override func tearDown() {
        harness.cleanUp()
        RavenTestHooks.resetClock()
    }

    private func lifecycle(_ version: String) -> LogsClient {
        harness.client(version: version, configure: { $0.trackLifecycle = true })
    }

    private func names() -> [String] { trackedEvents().compactMap { $0["event"] as? String } }

    func testInstallThenUpdateEachFireOnce() {
        lifecycle("1.0.0").shutdown()
        lifecycle("1.0.0").shutdown()
        lifecycle("1.1.0").shutdown()
        lifecycle("1.1.0").shutdown()
        let events = trackedEvents()
        XCTAssertEqual(names().filter { $0 == "$app_installed" }.count, 1)
        let updated = events.filter { $0["event"] as? String == "$app_updated" }
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual((updated.first?["props"] as? [String: Any])?["$previousVersion"] as? String, "1.0.0")
        XCTAssertEqual(names().filter { $0 == "$app_open" }.count, 4)
        XCTAssertEqual(Set(events.compactMap { $0["sessionId"] as? String }).count, 4)
    }

    func testTwentyNineMinutesKeepsTheSessionThirtyOneRotatesIt() {
        let client = lifecycle("1.0.0")
        RavenTestHooks.background(client)
        RavenTestHooks.advanceClock(milliseconds: 29 * 60_000)
        RavenTestHooks.foreground(client)
        client.raven.track("after_29")
        RavenTestHooks.background(client)
        RavenTestHooks.advanceClock(milliseconds: 31 * 60_000)
        RavenTestHooks.foreground(client)
        client.raven.track("after_31")
        client.raven.flush()
        let events = trackedEvents()
        func session(_ name: String) -> String? {
            events.first { $0["event"] as? String == name }?["sessionId"] as? String
        }
        let starts = events.filter { $0["event"] as? String == "$session_start" }
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(session("after_29"), starts[0]["sessionId"] as? String)
        XCTAssertEqual(session("after_31"), starts[1]["sessionId"] as? String)
        XCTAssertNotEqual(session("after_29"), session("after_31"))
    }

    func testAColdStartIsAlwaysANewSession() {
        let first = lifecycle("1.0.0")
        first.raven.track("one")
        first.shutdown()
        let second = lifecycle("1.0.0")
        second.raven.track("two")
        second.raven.flush()
        let ids = trackedEvents()
            .filter { ["one", "two"].contains($0["event"] as? String ?? "") }
            .compactMap { $0["sessionId"] as? String }
        XCTAssertEqual(Set(ids).count, 2)
    }
}

final class RavenFlagsTests: XCTestCase {
    var harness: RavenHarness!

    override func setUp() {
        harness = RavenHarness()
        Stub.respond(404, body: "{}")
        RavenTestHooks.resetClock()
    }

    override func tearDown() { harness.cleanUp() }

    private func flagsOptions(initial: [String: Any] = [:]) -> FlagsOptions {
        var flags = FlagsOptions()
        flags.bootstrap = ["checkout.new": Evaluation(value: .bool(true), variant: "on", reason: "RULE:0")]
        flags.cacheEnabled = false
        flags.pollIntervalSeconds = 3600
        flags.initialContext = initial
        return flags
    }

    private func subjects(_ client: LogsClient) -> [String?] {
        client.flags.exposures.drain().map { $0["subject"] as? String }
    }

    func testExposuresJoinOnTheRavenDistinctId() async throws {
        let client = harness.client(flags: flagsOptions())
        let anon = try XCTUnwrap(client.raven.anonId())
        _ = client.flags.bool("checkout.new", default: false)
        let before = client.flags.exposures.drain()
        XCTAssertEqual(before.first?["subject"] as? String, anon)
        XCTAssertEqual(before.first?["anonymous"] as? Bool, true)

        client.raven.identify("u_1")
        await RavenTestHooks.awaitFlagsIdentity(client)
        _ = client.flags.bool("checkout.new", default: false)
        XCTAssertEqual(subjects(client), ["u_1"])

        client.raven.reset()
        await RavenTestHooks.awaitFlagsIdentity(client)
        _ = client.flags.bool("checkout.new", default: false)
        XCTAssertEqual(subjects(client), [client.raven.anonId()])
    }

    func testAnAppSuppliedKeyIsNeverOverridden() async {
        let client = harness.client(flags: flagsOptions(initial: ["key": "app-user"]))
        client.raven.identify("u_1")
        await RavenTestHooks.awaitFlagsIdentity(client)
        _ = client.flags.bool("checkout.new", default: false)
        XCTAssertEqual(subjects(client), ["app-user"])
    }

    func testSyncOffLeavesFlagsAlone() {
        let client = harness.client(configure: { $0.syncFlagsIdentity = false }, flags: flagsOptions())
        _ = client.flags.bool("checkout.new", default: false)
        XCTAssertEqual(subjects(client), [nil])
    }
}
