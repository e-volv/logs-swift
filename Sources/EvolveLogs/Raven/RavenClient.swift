import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// e-volv Raven product analytics on iOS and macOS, owned by `LogsClient`
/// (`client.raven`) and mirrored by the `Raven` statics. Events wait on a
/// disk queue of their own (`queueDirectory/raven/`) and leave in batches of
/// at most 500 events and 512 KB, every 30 s, at 50 queued events, on
/// background and on `flush()`. Fail-silent: nothing here throws into the
/// app, and a disabled client is a no-op that warns once.
public final class RavenClient {
    let enabled: Bool
    private let options: RavenOptions
    private let identity: RavenIdentity?
    private let queue: RavenQueue?
    private let transport: RavenTransport?
    private let session = RavenSession()
    private let redact: (String) -> Bool
    /// Guarded by `lock`. Device type and screen are filled on the main
    /// thread: UIKit answers them nowhere else, and the React Native bridge
    /// builds the client on its own background queue.
    private var context: [String: Any]
    private var contextComplete = false
    private let appVersion: String
    private let appBuild: String

    private let lock = NSLock()
    /// Held across building and appending one emit's files, so a
    /// `$session_start` is always stored ahead of the events of its session.
    private let emitLock = NSLock()
    private let flushLock = NSLock()
    private let flushQueue = DispatchQueue(label: "io.e-volv.raven.flush")
    private var pending = 0
    private var localDropped = 0
    private var rejectedByServer = false
    private var timer: DispatchSourceTimer?
    private var warned = Set<String>()

    // Flags alignment: set when the SDK owns the flags targeting key (the
    // app's initial context named none).
    private var flagsProvider: (() -> Flags?)?
    private var flagsBaseContext: [String: Any]?
    private var pendingFlagsIdentify: Task<Void, Never>?

    /// Test hook (RavenTestHooks): how retries wait.
    nonisolated(unsafe) static var sleeper: ((Double) -> Void)?

    // MARK: - construction

    private init(disabledBecause reason: String?) {
        enabled = false
        options = RavenOptions()
        identity = nil
        queue = nil
        transport = nil
        redact = { _ in false }
        context = [:]
        appVersion = ""
        appBuild = ""
        if let reason { warned.insert("disabled"); Diag.warn(reason) }
    }

    static func disabled(_ reason: String? = nil) -> RavenClient {
        RavenClient(disabledBecause: reason)
    }

    init?(
        options: RavenOptions,
        logsURL: String,
        key: String,
        appID: String,
        installID: String,
        session: URLSession,
        queueDirectory: URL,
        redact: @escaping (String) -> Bool
    ) {
        let trackURL = options.url.flatMap { URL(string: $0) }
            ?? RavenOptions.trackURL(fromLogsURL: logsURL)
        guard let trackURL else {
            Diag.warn("e-volv Raven is off: the logs url does not end in /logs, so the track url cannot be derived. Set RavenOptions.url.")
            return nil
        }
        guard let queue = RavenQueue(
            directory: queueDirectory.appendingPathComponent("raven", isDirectory: true),
            maxEvents: options.maxQueueEvents,
            maxAge: options.maxEventAgeSeconds
        ) else {
            Diag.warn("e-volv Raven is off: its queue directory could not be created.")
            return nil
        }
        let defaults = options.storage
            ?? UserDefaults(suiteName: RavenOptions.suiteName)
            ?? .standard
        let bundle = RavenContext.bundleVersion()
        enabled = true
        self.options = options
        identity = RavenIdentity(defaults: defaults)
        self.queue = queue
        transport = RavenTransport(
            url: trackURL,
            key: key,
            appID: appID,
            installID: installID,
            session: session
        )
        self.redact = redact
        appVersion = options.appVersion ?? bundle.version
        appBuild = options.appBuild ?? bundle.build
        context = RavenContext.make(appVersion: appVersion, appBuild: appBuild, bundleID: appID)
        if Thread.isMainThread {
            contextComplete = true
        } else {
            DispatchQueue.main.async { [weak self] in self?.completeContext() }
        }
    }

    /// Reads the main-thread-only context fields. Main thread only.
    private func completeContext() {
        lock.lock()
        let done = contextComplete
        lock.unlock()
        if done { return }
        let facts = RavenContext.uiFacts()
        lock.lock()
        if !contextComplete {
            RavenContext.apply(facts, to: &context)
            contextComplete = true
        }
        lock.unlock()
    }

    /// The flags context for an app-supplied initial context: when the app
    /// named no key, the Raven distinct id becomes the `targetingKey` (with
    /// `anonymous` until `identify`), so experiments join on one id.
    func flagsContext(for initial: [String: Any]) -> [String: Any] {
        guard enabled, options.syncFlagsIdentity, let identity else { return initial }
        if initial["key"] != nil || initial["targetingKey"] != nil || initial["kind"] != nil {
            lock.lock(); flagsBaseContext = nil; lock.unlock()
            return initial
        }
        lock.lock(); flagsBaseContext = initial; lock.unlock()
        var context = initial
        context["targetingKey"] = identity.distinctId()
        if !identity.isIdentified { context["anonymous"] = true }
        return context
    }

    func attachFlags(_ provider: @escaping () -> Flags?) {
        lock.lock()
        flagsProvider = provider
        lock.unlock()
    }

    /// A cold start: a new session, `$app_installed` / `$app_updated` /
    /// `$app_open` when lifecycle capture is on, the flush timer and the
    /// opt-in screen swizzle.
    func start() {
        guard enabled, let identity else { return }
        let previous = identity.lastVersion
        // Installs that predate build tracking stored no build: the version
        // alone decides for them, once, and the build is stored from now on.
        let previousBuild = identity.lastBuild ?? (previous == appVersion ? appBuild : nil)
        let updated = previous != nil && (previous != appVersion || previousBuild != appBuild)
        if options.trackLifecycle {
            if previous == nil {
                emit("$app_installed", ["$version": appVersion, "$build": appBuild])
            } else if updated {
                emit("$app_updated", [
                    "$previousVersion": previous ?? "",
                    "$version": appVersion,
                    "$build": appBuild,
                ])
            }
            emit("$app_open", ["$coldStart": true])
        }
        identity.setLastVersion(appVersion, build: appBuild)
        startTimer()
        #if os(iOS)
            if options.trackScreens, options.swizzleViewControllers {
                RavenScreenSwizzle.install()
            }
        #endif
    }

    // MARK: - public surface

    /// Records a customer event. Names starting with `$` are reserved and
    /// dropped (with one warning); names over 200 characters are cut.
    public func track(_ event: String, props: [String: Any] = [:]) {
        guard ready() else { return }
        let name = event.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            warnOnce("empty", "e-volv Raven: dropped an event with an empty name.")
            return
        }
        if name.hasPrefix("$") {
            warnOnce("reserved", "e-volv Raven: event names starting with $ are reserved; dropped \(name).")
            return
        }
        emit(String(name.prefix(RavenCaps.maxNameLength)), props)
    }

    /// Records revenue or a refund when `amount` is negative.
    public func revenue(
        amount: Double,
        currency: String,
        productId: String? = nil,
        quantity: Double? = nil,
        props: [String: Any] = [:]
    ) {
        guard ready(), amount.isFinite else { return }
        let code = currency.uppercased()
        guard code.count == 3, code.allSatisfy(\.isLetter) else { return }
        var merged = props
        merged["$amount"] = amount
        merged["$currency"] = code
        if let productId { merged["$product_id"] = productId }
        if let quantity { merged["$quantity"] = quantity }
        emit("$revenue", merged)
    }

    /// Records a `$screen` event: `name` plus the caller's props.
    public func screen(_ name: String, props: [String: Any] = [:]) {
        guard ready() else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var merged = props
        merged["name"] = String(trimmed.prefix(RavenCaps.maxNameLength))
        emit("$screen", merged)
    }

    /// Captures campaign and click ids from an app deep link.
    public func handleDeepLink(_ url: String) {
        guard ready() else { return }
        let attribution = RavenAttribution.parse(url)
        guard !attribution.event.isEmpty else { return }
        if !attribution.initial.isEmpty {
            emit("$set_once", ["$set_once": attribution.initial])
        }
        emit("$set", ["$set": attribution.last])
        emit("$deep_link", attribution.event.merging(["$url": url]) { current, _ in current })
    }

    /// Names the person: later events carry `distinctId`, the previous
    /// anonymous events join through `$identify`. Repeating the same id
    /// with no traits does nothing.
    public func identify(_ distinctId: String, traits: [String: Any] = [:]) {
        guard ready(), let identity else { return }
        let id = distinctId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        if identity.distinctId() == id, traits.isEmpty { return }
        let anon = identity.anonId()
        identity.setDistinctId(id)
        emit("$identify", ["$anonId": anon, "$set": traits])
        syncFlags(targetingKey: id, anonymous: false)
    }

    public func setPersonProperties(_ props: [String: Any]) {
        guard ready() else { return }
        emit("$set", ["$set": props])
    }

    public func setOnce(_ props: [String: Any]) {
        guard ready() else { return }
        emit("$set_once", ["$set_once": props])
    }

    /// Links a previous id (one from before this SDK, say) to the current
    /// distinct id: `$alias { $previousId }` (wire protocol v1).
    public func alias(_ previousId: String) {
        guard ready() else { return }
        let id = previousId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        emit("$alias", ["$previousId": id])
    }

    /// Logout: a new anonymous id and a new session for whoever is next.
    /// The install id is never touched.
    public func reset() {
        guard enabled, let identity else { return warnDisabled() }
        identity.reset()
        lock.lock()
        session.rotate()
        lock.unlock()
        syncFlags(targetingKey: identity.anonId(), anonymous: true)
    }

    /// Stops collection, persists across launches, and clears what is
    /// queued. Nothing new is stored until `optIn()`.
    public func optOut() {
        guard enabled, let identity else { return warnDisabled() }
        identity.setOptedOut(true)
        queue?.removeAll()
        lock.lock(); pending = 0; lock.unlock()
    }

    public func optIn() {
        guard enabled, let identity else { return warnDisabled() }
        identity.setOptedOut(false)
    }

    /// Sends what is queued now. Blocks until delivered or given up.
    public func flush() {
        guard enabled else { return warnDisabled() }
        flushNow(closing: false)
    }

    /// The current distinct id (the anonymous id until `identify`), or nil
    /// when Raven is off.
    public func distinctId() -> String? {
        guard enabled else { return nil }
        return identity?.distinctId()
    }

    /// The anonymous id, or nil when Raven is off.
    public func anonId() -> String? {
        guard enabled else { return nil }
        return identity?.anonId()
    }

    /// Events dropped: past the queue or age cap, refused by the server, or
    /// impossible to encode.
    public var droppedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return localDropped + (queue?.dropped ?? 0)
    }

    // MARK: - lifecycle

    /// The app went to the background: `$app_background`, the time it left
    /// (for the 30 minute rule), and a flush.
    func handleBackground(flush: (@escaping () -> Void) -> Void) {
        guard enabled, let identity else { return }
        if options.trackLifecycle { emit("$app_background", [:]) }
        identity.lastBackgroundAt = RavenClock.now()
        flush { [weak self] in self?.flushNow(closing: false) }
    }

    /// The app came back: a new session after more than 30 minutes away,
    /// then `$app_open { $coldStart: false }`.
    func handleForeground() {
        guard enabled, let identity else { return }
        if let left = identity.lastBackgroundAt,
           RavenClock.now().timeIntervalSince(left) > RavenSession.timeoutSeconds {
            lock.lock()
            session.rotate()
            lock.unlock()
        }
        identity.lastBackgroundAt = nil
        if options.trackLifecycle { emit("$app_open", ["$coldStart": false]) }
    }

    /// Stops the timer and sends what is queued, briefly: two attempts at
    /// most, waits of a second at most, so shutdown never hangs.
    func shutdown() {
        guard enabled else { return }
        lock.lock()
        timer?.cancel()
        timer = nil
        lock.unlock()
        flushNow(closing: true)
    }

    func awaitFlagsIdentity() async {
        lock.lock()
        let task = pendingFlagsIdentify
        lock.unlock()
        await task?.value
    }

    // MARK: - internals

    private func ready() -> Bool {
        guard enabled, let identity else {
            warnDisabled()
            return false
        }
        return !identity.optedOut
    }

    private func warnDisabled() {
        warnOnce("disabled", "e-volv Raven is off: set EvolveLogsOptions.raven = RavenOptions(enabled: true) to collect product analytics.")
    }

    private func warnOnce(_ id: String, _ message: String) {
        lock.lock()
        let first = warned.insert(id).inserted
        lock.unlock()
        if first { Diag.warn(message) }
    }

    private func emit(_ name: String, _ props: [String: Any]) {
        guard enabled, let identity, let queue, !identity.optedOut else { return }
        if Thread.isMainThread { completeContext() }
        emitLock.lock()
        defer { emitLock.unlock() }
        let now = RavenClock.now()
        lock.lock()
        var files: [Data] = []
        if session.needsStart, name != "$session_start" {
            session.markStarted()
            if let start = build("$session_start", [:], now, identity) { files.append(start) }
        }
        if let event = build(name, props, now, identity) {
            files.append(event)
        } else {
            localDropped += 1
        }
        pending += files.count
        let shouldFlush = pending >= max(1, options.flushAt)
        lock.unlock()
        for file in files { queue.append(file) }
        if shouldFlush { flushQueue.async { [weak self] in self?.flushNow(closing: false) } }
    }

    /// Called with `lock` held.
    private func build(_ name: String, _ props: [String: Any], _ now: Date, _ identity: RavenIdentity) -> Data? {
        let cleaned = RavenProps.clean(props, redact: redact)
        if cleaned.truncated {
            if warned.insert("truncated").inserted {
                Diag.warn("e-volv Raven: properties were truncated, redacted or dropped to fit the wire limits.")
            }
        }
        let event: [String: Any] = [
            "id": ULID.make(now: now),
            "ts": RavenClock.iso(now),
            "event": name,
            "distinctId": identity.distinctId(),
            "anonId": identity.anonId(),
            "sessionId": session.id,
            "props": cleaned.props,
            "context": context,
        ]
        guard JSONSerialization.isValidJSONObject(event) else { return nil }
        return try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func syncFlags(targetingKey: String, anonymous: Bool) {
        guard options.syncFlagsIdentity else { return }
        lock.lock()
        let base = flagsBaseContext
        let provider = flagsProvider
        lock.unlock()
        guard let base, let flags = provider?() else { return }
        var context = base
        context["targetingKey"] = targetingKey
        if anonymous { context["anonymous"] = true }
        let task = Task { _ = await flags.identify(context) }
        lock.lock()
        pendingFlagsIdentify = task
        lock.unlock()
    }

    private func startTimer() {
        let interval = max(1, options.flushIntervalSeconds)
        let timer = DispatchSource.makeTimerSource(queue: flushQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.flushNow(closing: false) }
        timer.resume()
        lock.lock()
        self.timer = timer
        lock.unlock()
    }

    func flushNow(closing: Bool) {
        guard enabled, let queue else { return }
        flushLock.lock()
        defer { flushLock.unlock() }
        lock.lock()
        pending = 0
        lock.unlock()
        while true {
            lock.lock()
            let rejected = rejectedByServer
            lock.unlock()
            if rejected { return }
            let files = queue.nextBatch(now: RavenClock.now())
            if files.isEmpty { return }
            if !deliver(files, closing: closing) { return }
        }
    }

    /// Delivers one batch. Returns false to stop draining (kept on disk for
    /// later), true when the batch left the queue (sent or dropped).
    private func deliver(_ files: [(name: String, data: Data)], closing: Bool) -> Bool {
        guard let transport, let queue else { return false }
        let maxAttempts = closing ? 2 : RavenCaps.maxAttempts
        var attempt = 0
        while true {
            let result = transport.post(envelope(files))
            switch result.status {
            case 200 ..< 300:
                queue.remove(files.map(\.name))
                return true
            case 413:
                if files.count == 1 {
                    queue.drop(files.map(\.name))
                    warnOnce("413", "e-volv Raven: an event over the request limit was dropped.")
                    return true
                }
                let middle = (files.count + 1) / 2
                guard deliver(Array(files.prefix(middle)), closing: closing) else { return false }
                return deliver(Array(files.suffix(files.count - middle)), closing: closing)
            case 401, 403:
                lock.lock()
                rejectedByServer = true
                lock.unlock()
                warnOnce("rejected", "e-volv Raven: the key was refused (\(result.status)); analytics is off until the next launch. Events stay queued.")
                return false
            case 429, 0, 500 ..< 600:
                attempt += 1
                if attempt >= maxAttempts {
                    Diag.warn("e-volv Raven: \(files.count) event(s) not delivered (status \(result.status)); kept on disk.")
                    return false
                }
                var delay = RavenBackoff.delaySeconds(attempt: attempt, retryAfter: result.retryAfter)
                if closing { delay = min(delay, 1) }
                (RavenClient.sleeper ?? { Thread.sleep(forTimeInterval: $0) })(delay)
            default:
                // Any other client error will never succeed: drop and count.
                queue.drop(files.map(\.name))
                warnOnce("status-\(result.status)", "e-volv Raven: the server refused a batch (\(result.status)); dropped.")
                return true
            }
        }
    }

    private func envelope(_ files: [(name: String, data: Data)]) -> Data {
        var body = Data("{\"sentAt\":\"\(RavenClock.iso(RavenClock.now()))\",\"batch\":[".utf8)
        for (index, file) in files.enumerated() {
            if index > 0 { body.append(UInt8(ascii: ",")) }
            body.append(file.data)
        }
        body.append(contentsOf: Array("]}".utf8))
        return body
    }
}
