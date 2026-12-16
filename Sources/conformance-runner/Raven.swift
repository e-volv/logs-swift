@_spi(RavenTesting) import EvolveLogs
import Foundation

/*
 * The Raven half of the Swift conformance runner (runner-protocol.md, Raven
 * suite and Raven mobile verbs). It plays raven.fixture.json (the client
 * fixture, run with --raven-mobile) and raven-mobile.fixture.json through
 * LogsClient.raven, drives lifecycle and the clock through RavenTestHooks,
 * flushes and exits 0. It never reads `expected`.
 */

func runAsync(_ body: @escaping () async -> Void) {
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        await body()
        semaphore.signal()
    }
    semaphore.wait()
}

func runRaven(fixture: [String: Any], stubURL: String) -> Never {
    guard let initOpts = fixture["init"] as? [String: Any],
          let key = initOpts["key"] as? String,
          let calls = fixture["calls"] as? [[String: Any]]
    else {
        fail("cannot read the Raven fixture", 2)
    }
    let track = initOpts["track"] as? [String: Any] ?? [:]
    let autocapture = track["autocapture"] as? Bool ?? true
    let flagsInit = initOpts["flags"] as? [String: Any]

    // Every run gets its own storage: a throwaway queue directory and
    // identity suite, so a run never sees a previous run's person.
    let runID = UUID().uuidString
    let queueDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("evolve-raven-conformance-\(runID)")
    let suiteName = "io.e-volv.raven.conformance.\(runID)"
    guard let storage = UserDefaults(suiteName: suiteName) else {
        fail("cannot create the identity suite", 2)
    }
    // Retries wait at most 50 ms: the failure runs prove retrying, not
    // waiting.
    RavenTestHooks.setSleeper { Thread.sleep(forTimeInterval: min($0, 0.05)) }

    func makeClient(version: String, build: String) -> LogsClient {
        var raven = RavenOptions(
            enabled: true,
            trackLifecycle: autocapture,
            trackScreens: autocapture
        )
        raven.storage = storage
        raven.appVersion = version
        raven.appBuild = build
        // The periodic flush would split batches nondeterministically.
        raven.flushIntervalSeconds = 3600
        var options = EvolveLogsOptions(
            key: key,
            url: stubURL,
            service: "raven-conformance",
            appID: "com.evolv.conformance",
            installIDStore: FileInstallIDStore(url: queueDirectory.appendingPathComponent("install-id")),
            queueDirectory: queueDirectory,
            captureCrashes: false,
            urlSessionInstrumentation: false,
            enableSessionEvents: false,
            enableSessionID: false,
            raven: raven
        )
        var flags = FlagsOptions()
        if let bootstrap = flagsInit?["bootstrap"] as? [String: [String: Any]] {
            var values: [String: Evaluation] = [:]
            for (flagKey, entry) in bootstrap {
                values[flagKey] = Evaluation(
                    value: jsonValue(entry["value"]),
                    variant: entry["variant"] as? String,
                    reason: entry["reason"] as? String ?? "STATIC"
                )
            }
            flags.bootstrap = values
            flags.cacheEnabled = false
            flags.pollIntervalSeconds = 3600
        } else {
            flags.enabled = false
        }
        options.flags = flags
        return EvolveLogs.initialize(options)
    }

    var client: LogsClient? = calls.first?["do"] as? String == "coldStart"
        ? nil
        : makeClient(version: "1.0.0", build: "100")

    func current(_ index: Int) -> LogsClient {
        guard let client else { fail("call \(index): no client before coldStart", 1) }
        return client
    }

    for (index, call) in calls.enumerated() {
        guard let verb = call["do"] as? String else { fail("call \(index): missing verb", 1) }
        switch verb {
        case "coldStart":
            client?.shutdown()
            client = makeClient(
                version: call["version"] as? String ?? "1.0.0",
                build: call["build"] as? String ?? "100"
            )
        case "track":
            var props = call["props"] as? [String: Any] ?? [:]
            if let many = call["manyProps"] as? Int {
                props = Dictionary(uniqueKeysWithValues: (0 ..< many).map { ("key_\($0)", $0 as Any) })
            } else if let long = call["longString"] as? Int {
                props = ["value": String(repeating: "x", count: long)]
            }
            current(index).raven.track(call["event"] as? String ?? "", props: props)
        case "screen":
            current(index).raven.screen(call["name"] as? String ?? "", props: call["props"] as? [String: Any] ?? [:])
        case "identify":
            current(index).raven.identify(call["id"] as? String ?? "", traits: call["traits"] as? [String: Any] ?? [:])
        case "setPersonProperties":
            current(index).raven.setPersonProperties(call["props"] as? [String: Any] ?? [:])
        case "setOnce":
            current(index).raven.setOnce(call["props"] as? [String: Any] ?? [:])
        case "alias":
            current(index).raven.alias(call["previousId"] as? String ?? "")
        case "reset":
            current(index).raven.reset()
        case "optOut":
            current(index).raven.optOut()
        case "optIn":
            current(index).raven.optIn()
        case "flush":
            current(index).raven.flush()
        case "background":
            RavenTestHooks.background(current(index))
        case "foreground":
            RavenTestHooks.foreground(current(index))
        case "advanceClock":
            RavenTestHooks.advanceClock(milliseconds: call["ms"] as? Int ?? 0)
        case "flagExposure":
            let active = current(index)
            let flagKey = call["flagKey"] as? String ?? ""
            runAsync {
                await RavenTestHooks.awaitFlagsIdentity(active)
                _ = active.flags.bool(flagKey, default: false)
                await active.flags.flushExposures()
            }
        default:
            fail("call \(index): unknown Raven verb \(verb)", 1)
        }
    }

    client?.raven.flush()
    let left = ((try? FileManager.default.contentsOfDirectory(
        atPath: queueDirectory.appendingPathComponent("raven").path
    )) ?? []).filter { $0.hasPrefix("queue-") && $0.hasSuffix(".json") }
    UserDefaults.standard.removePersistentDomain(forName: suiteName)
    try? FileManager.default.removeItem(at: queueDirectory)
    if !left.isEmpty { fail("flush left \(left.count) Raven event(s) on the disk queue", 1) }
    exit(0)
}

func jsonValue(_ any: Any?) -> JSONValue {
    switch any {
    case nil, is NSNull: return .null
    case let number as NSNumber:
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
        return .number(number.doubleValue)
    case let string as String: return .string(string)
    case let array as [Any]: return .array(array.map(jsonValue))
    case let dict as [String: Any]: return .object(dict.mapValues(jsonValue))
    default: return .null
    }
}
