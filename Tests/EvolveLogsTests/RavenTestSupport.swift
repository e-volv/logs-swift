import EvolveLogsC
import Foundation
@_spi(RavenTesting) @testable import EvolveLogs
import XCTest

/// A Raven-enabled client over a throwaway queue directory and identity
/// suite, talking to the `StubURLProtocol` ingest.
struct RavenHarness {
    let directory: URL
    let suiteName: String
    let storage: UserDefaults

    init() {
        directory = tempQueueDir()
        suiteName = "io.e-volv.raven.tests.\(UUID().uuidString)"
        storage = UserDefaults(suiteName: suiteName)!
    }

    func client(
        version: String = "1.0.0",
        build: String = "100",
        configure: (inout RavenOptions) -> Void = { _ in },
        flags: FlagsOptions? = nil,
        key: String = "evk_pub_test",
        url: String = "https://stub.evolv.test/api/public/v1/logs",
        ravenEnabled: Bool = true
    ) -> LogsClient {
        var raven = RavenOptions(enabled: ravenEnabled, trackLifecycle: false, trackScreens: false)
        raven.flushAt = 10_000
        raven.flushIntervalSeconds = 3600
        raven.storage = storage
        raven.appVersion = version
        raven.appBuild = build
        configure(&raven)
        var options = EvolveLogsOptions(
            key: key,
            url: url,
            service: "raven-tests",
            appID: "com.test.app",
            installIDStore: FileInstallIDStore(url: directory.appendingPathComponent("install-id")),
            queueDirectory: directory,
            captureCrashes: false,
            urlSessionInstrumentation: false,
            session: stubSession(),
            enableSessionEvents: false,
            raven: raven
        )
        if let flags {
            options.flags = flags
        } else {
            var off = FlagsOptions()
            off.enabled = false
            options.flags = off
        }
        return LogsClient(options: options)
    }

    var ravenDirectory: URL { directory.appendingPathComponent("raven") }

    func cleanUp() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Requests the stub recorded on the track route, gunzipped.
func trackRequests() -> [[String: Any]] {
    Stub.recorded
        .filter { $0.url.path.hasSuffix("/track") }
        .compactMap { request -> [String: Any]? in
            var body = request.body
            if request.headers["Content-Encoding"] == "gzip" {
                let bound = body.count * 64 + 65_536
                let out = UnsafeMutableRawBufferPointer.allocate(byteCount: bound, alignment: 1)
                defer { out.deallocate() }
                let n = body.withUnsafeBytes { raw -> Int in
                    Int(evolve_gunzip(
                        raw.bindMemory(to: UInt8.self).baseAddress,
                        body.count,
                        out.bindMemory(to: UInt8.self).baseAddress,
                        bound
                    ))
                }
                guard n > 0 else { return nil }
                body = Data(out[..<n])
            }
            return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        }
}

func trackedEvents() -> [[String: Any]] {
    trackRequests().flatMap { $0["batch"] as? [[String: Any]] ?? [] }
}

/// Queues `responses` in order; the last one repeats.
func stubResponses(_ responses: [(Int, [String: String])]) {
    Stub.lock.lock()
    Stub.responses = responses.map { ($0.0, $0.1, nil) }
    Stub.requests = []
    Stub.lock.unlock()
}

final class SleepRecorder {
    private let lock = NSLock()
    private var values: [Double] = []

    func install() {
        RavenTestHooks.setSleeper { [self] seconds in
            lock.lock()
            values.append(seconds)
            lock.unlock()
        }
    }

    var recorded: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
