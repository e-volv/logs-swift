import Foundation

/// The Raven person on this device: the anonymous id (a ULID minted once),
/// the identified distinct id, and the opt-out flag, in the UserDefaults
/// suite `io.e-volv.raven`. Separate from the install id (Observer's
/// `x-evolve-install-id`), which `reset()` never touches: the install id is
/// the per-install quota claim the ingest checks.
///
/// While opted out nothing new is written: an id that has to exist (the
/// flags subject, a caller asking for `anonId()`) lives in memory only.
final class RavenIdentity {
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var memoryAnon: String?
    private var memoryDistinct: String?

    private enum Key {
        static let anon = "anonId"
        static let distinct = "distinctId"
        static let optedOut = "optedOut"
        static let lastVersion = "lastVersion"
        static let lastBuild = "lastBuild"
        static let lastBackgroundAt = "lastBackgroundAt"
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var optedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Key.optedOut)
    }

    func setOptedOut(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if value {
            defaults.set(true, forKey: Key.optedOut)
        } else {
            defaults.removeObject(forKey: Key.optedOut)
        }
    }

    func anonId() -> String {
        lock.lock()
        defer { lock.unlock() }
        return anonLocked()
    }

    private func anonLocked() -> String {
        if let stored = defaults.string(forKey: Key.anon), !stored.isEmpty { return stored }
        if let memoryAnon { return memoryAnon }
        let minted = ULID.make()
        if defaults.bool(forKey: Key.optedOut) {
            memoryAnon = minted
        } else {
            defaults.set(minted, forKey: Key.anon)
        }
        return minted
    }

    func distinctId() -> String {
        lock.lock()
        defer { lock.unlock() }
        if let stored = defaults.string(forKey: Key.distinct), !stored.isEmpty { return stored }
        if let memoryDistinct { return memoryDistinct }
        return anonLocked()
    }

    /// Whether a distinct id other than the anonymous one is set.
    var isIdentified: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.string(forKey: Key.distinct) != nil || memoryDistinct != nil
    }

    func setDistinctId(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        if defaults.bool(forKey: Key.optedOut) {
            memoryDistinct = id
        } else {
            defaults.set(id, forKey: Key.distinct)
        }
    }

    /// A new anonymous id and no distinct id: the next person on this
    /// device shares nothing with the previous one.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: Key.anon)
        defaults.removeObject(forKey: Key.distinct)
        memoryAnon = nil
        memoryDistinct = nil
        _ = anonLocked()
    }

    var lastVersion: String? {
        defaults.string(forKey: Key.lastVersion)
    }

    /// The build last seen; nil on installs that predate build tracking.
    var lastBuild: String? {
        defaults.string(forKey: Key.lastBuild)
    }

    /// Records the version and build this launch ran. Not written while
    /// opted out, so a later `optIn` on a fresh install still reports the
    /// install.
    func setLastVersion(_ version: String, build: String) {
        if optedOut { return }
        defaults.set(version, forKey: Key.lastVersion)
        defaults.set(build, forKey: Key.lastBuild)
    }

    var lastBackgroundAt: Date? {
        get {
            let seconds = defaults.double(forKey: Key.lastBackgroundAt)
            return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
        }
        set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: Key.lastBackgroundAt)
            } else {
                defaults.removeObject(forKey: Key.lastBackgroundAt)
            }
        }
    }
}

/// The Raven session: a new id on every cold start and on a foreground
/// after more than 30 minutes in the background, independent of the
/// Observer session (one per foreground epoch). `$session_start` is emitted
/// lazily, before the first event of a session.
final class RavenSession {
    static let timeoutSeconds: TimeInterval = 30 * 60
    private(set) var id = ULID.make()
    private(set) var needsStart = true

    func rotate() {
        id = ULID.make()
        needsStart = true
    }

    func markStarted() {
        needsStart = false
    }
}
