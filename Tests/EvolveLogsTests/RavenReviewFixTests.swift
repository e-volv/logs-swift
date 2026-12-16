import Foundation
@_spi(RavenTesting) @testable import EvolveLogs
import XCTest

/// The fixes from the mobile SDK review (findings 6, 7, 8, 12).
final class RavenReviewFixTests: XCTestCase {
    private var harness: RavenHarness!
    private let realFacts = RavenContext.uiFacts

    override func setUp() {
        harness = RavenHarness()
        Stub.reset()
        RavenTestHooks.resetClock()
    }

    override func tearDown() {
        RavenContext.uiFacts = realFacts
        harness.cleanUp()
        RavenTestHooks.resetClock()
    }

    private func names() -> [String] { trackedEvents().compactMap { $0["event"] as? String } }

    // Finding 8
    func testABuildOnlyStoreUpdateIsReported() {
        harness.client(version: "1.0.0", build: "100", configure: { $0.trackLifecycle = true }).shutdown()
        harness.client(version: "1.0.0", build: "101", configure: { $0.trackLifecycle = true }).shutdown()
        harness.client(version: "1.0.0", build: "101", configure: { $0.trackLifecycle = true }).shutdown()
        let updated = trackedEvents().filter { $0["event"] as? String == "$app_updated" }
        XCTAssertEqual(updated.count, 1)
        let props = updated.first?["props"] as? [String: Any]
        XCTAssertEqual(props?["$previousVersion"] as? String, "1.0.0")
        XCTAssertEqual(props?["$build"] as? String, "101")
    }

    func testAnInstallWhileOptedOutIsReportedAfterOptIn() {
        harness.storage.set(true, forKey: "optedOut")
        let first = harness.client(configure: { $0.trackLifecycle = true })
        first.raven.optIn()
        first.shutdown()
        XCTAssertNil(harness.storage.string(forKey: "lastVersion"))
        harness.client(configure: { $0.trackLifecycle = true }).shutdown()
        XCTAssertEqual(names().filter { $0 == "$app_installed" }.count, 1)
    }

    // Finding 12
    func testNoEventIsStoredAheadOfItsSessionStart() {
        let client = harness.client()
        DispatchQueue.concurrentPerform(iterations: 8) { n in
            for _ in 0 ..< 20 { client.raven.track("t\(n)") }
        }
        client.raven.flush()
        let events = names()
        XCTAssertEqual(events.first, "$session_start")
        XCTAssertEqual(events.filter { $0 == "$session_start" }.count, 1)
        XCTAssertEqual(events.count, 161)
        client.shutdown()
    }

    // Finding 6
    func testAClientBuiltOffTheMainThreadReadsTheUIFactsOnTheMainThread() {
        let readOnMain = expectation(description: "UI facts read on the main thread")
        readOnMain.assertForOverFulfill = false
        RavenContext.uiFacts = {
            XCTAssertTrue(Thread.isMainThread)
            readOnMain.fulfill()
            return ("tablet", ["w": 1024, "h": 1366, "density": 2.0])
        }
        var client: LogsClient!
        DispatchQueue.global().sync {
            client = self.harness.client()
        }
        wait(for: [readOnMain], timeout: 5)
        DispatchQueue.global().sync {
            client.raven.track("from_background")
        }
        client.raven.flush()
        let event = trackedEvents().first { $0["event"] as? String == "from_background" }
        let context = event?["context"] as? [String: Any]
        XCTAssertEqual((context?["device"] as? [String: Any])?["type"] as? String, "tablet")
        XCTAssertEqual((context?["screen"] as? [String: Any])?["w"] as? Int, 1024)
        client.shutdown()
    }

    // Finding 7
    func testThePrivacyManifestDeclaresLinkedInteractionAndTheDeviceId() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/EvolveLogs/PrivacyInfo.xcprivacy")
        let data = try Data(contentsOf: url)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        let types = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        func entry(_ name: String) -> [String: Any]? {
            types.first { $0["NSPrivacyCollectedDataType"] as? String == name }
        }
        XCTAssertEqual(entry("NSPrivacyCollectedDataTypeProductInteraction")?["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
        XCTAssertEqual(entry("NSPrivacyCollectedDataTypeDeviceID")?["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
        XCTAssertEqual(entry("NSPrivacyCollectedDataTypeDeviceID")?["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
        XCTAssertEqual(entry("NSPrivacyCollectedDataTypeUserID")?["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
    }
}
