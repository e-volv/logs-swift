import Foundation

/// The clock every Raven timestamp, session decision and age check reads.
/// Wall time plus an offset only `RavenTestHooks` moves, so a conformance
/// run can step past the 30 minute session rule without waiting.
enum RavenClock {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var offset: TimeInterval = 0

    static func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return Date().addingTimeInterval(offset)
    }

    static func advance(seconds: TimeInterval) {
        lock.lock()
        offset += seconds
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        offset = 0
        lock.unlock()
    }

    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    private static let formatterLock = NSLock()

    static func iso(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return formatter.string(from: date)
    }

    static func parse(_ text: String) -> Date? {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return formatter.date(from: text)
    }
}
