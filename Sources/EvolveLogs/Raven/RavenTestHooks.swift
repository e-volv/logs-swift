import Foundation

/// Conformance and test controls (runner-protocol.md, Raven mobile verbs).
/// SPI, never public API: `@_spi(RavenTesting) import EvolveLogs`.
@_spi(RavenTesting) public enum RavenTestHooks {
    /// Moves the Raven clock forward.
    public static func advanceClock(milliseconds: Int) {
        RavenClock.advance(seconds: TimeInterval(milliseconds) / 1000)
    }

    public static func resetClock() {
        RavenClock.reset()
    }

    /// What `didEnterBackground` drives, without UIKit; the flush runs
    /// synchronously so the run is deterministic.
    public static func background(_ client: LogsClient) {
        client.raven.handleBackground { $0() }
    }

    /// What `willEnterForeground` drives, without UIKit.
    public static func foreground(_ client: LogsClient) {
        client.raven.handleForeground()
    }

    /// Waits for the flags re-identify that `identify` / `reset` started.
    public static func awaitFlagsIdentity(_ client: LogsClient) async {
        await client.raven.awaitFlagsIdentity()
    }

    /// How retries wait (seconds); nil restores `Thread.sleep`.
    public static func setSleeper(_ sleeper: ((Double) -> Void)?) {
        RavenClient.sleeper = sleeper
    }
}
