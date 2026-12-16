import Foundation

/// e-volv Raven product analytics options (docs/RAVEN-SDK.md, Mobile). Off
/// by default: with `enabled` false no Raven queue directory is created, no
/// identity is minted and every Raven call is a no-op that warns once.
public struct RavenOptions {
    /// Turns Raven on. Default false.
    public var enabled: Bool
    /// `$app_installed`, `$app_updated`, `$app_open` and `$app_background`.
    public var trackLifecycle: Bool
    /// Screen autocapture. The SwiftUI `.ravenScreen("Name")` modifier and
    /// `Raven.screen` always work; this gates the automatic paths.
    public var trackScreens: Bool
    /// Opt-in `UIViewController.viewDidAppear` swizzle (iOS). Off by
    /// default: swizzling changes UIKit behaviour app-wide, so it is a
    /// decision for the app, not the SDK.
    public var swizzleViewControllers: Bool
    /// The periodic flush, in seconds. Default 30.
    public var flushIntervalSeconds: Double
    /// Flush as soon as this many events are queued. Default 50.
    public var flushAt: Int
    /// Queue cap; the oldest events drop first. Default 1000.
    public var maxQueueEvents: Int
    /// Events older than this at drain time are dropped. Default 7 days.
    public var maxEventAgeSeconds: Double
    /// Keep the flags `targetingKey` on the Raven distinct id, so Raven
    /// experiments join exposures and events on one id. Default true. Only
    /// applies while the app's flags context names no key of its own.
    public var syncFlagsIdentity: Bool
    /// The track endpoint. Default: the logs `url` with its last path
    /// segment `logs` swapped for `track`.
    public var url: String?

    /// Test hook: the identity store (a throwaway suite). Apps use the
    /// default suite `io.e-volv.raven`.
    @_spi(RavenTesting) public var storage: UserDefaults?
    /// Test hook: the app version a cold start reports (a conformance
    /// runner has no bundle).
    @_spi(RavenTesting) public var appVersion: String?
    /// Test hook: the app build a cold start reports.
    @_spi(RavenTesting) public var appBuild: String?

    public init(
        enabled: Bool = false,
        trackLifecycle: Bool = true,
        trackScreens: Bool = true,
        swizzleViewControllers: Bool = false,
        flushIntervalSeconds: Double = 30,
        flushAt: Int = 50,
        maxQueueEvents: Int = 1000,
        maxEventAgeSeconds: Double = 604_800,
        syncFlagsIdentity: Bool = true,
        url: String? = nil
    ) {
        self.enabled = enabled
        self.trackLifecycle = trackLifecycle
        self.trackScreens = trackScreens
        self.swizzleViewControllers = swizzleViewControllers
        self.flushIntervalSeconds = flushIntervalSeconds
        self.flushAt = flushAt
        self.maxQueueEvents = maxQueueEvents
        self.maxEventAgeSeconds = maxEventAgeSeconds
        self.syncFlagsIdentity = syncFlagsIdentity
        self.url = url
    }

    /// The default identity suite (UserDefaults, not the Keychain: Keychain
    /// items survive an uninstall, and people who delete an app expect it
    /// to forget them).
    static let suiteName = "io.e-volv.raven"

    /// The track URL for a logs URL, or nil when it does not end in `/logs`
    /// (a custom proxy cannot be rewritten safely; posting analytics to the
    /// logs endpoint would be worse than not sending them).
    static func trackURL(fromLogsURL logsURL: String) -> URL? {
        guard var components = URLComponents(string: logsURL) else { return nil }
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        guard path.hasSuffix("/logs") else { return nil }
        components.path = String(path.dropLast("logs".count)) + "track"
        return components.url
    }
}
