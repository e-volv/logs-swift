import Foundation

/// The Raven disk queue: single-event files in `queueDirectory/raven/`
/// (the logs `DiskQueue` format, so a kill mid-write never yields a torn
/// file), capped at `maxQueueEvents` with the oldest dropped first, and
/// at `maxEventAgeSeconds` measured at drain time. Every drop is counted.
final class RavenQueue {
    let directory: URL
    private let disk: DiskQueue
    private let maxAge: TimeInterval
    private let lock = NSLock()
    private var droppedTotal = 0
    private let maxEvents: Int
    /// Files on disk, tracked in memory: `track` runs on the app's thread,
    /// and listing a 1000-file directory per call (what `DiskQueue.append`
    /// does to enforce its caps) would cost milliseconds each time.
    private var fileCount: Int
    private var counter: UInt64
    private let suffix = UUID().uuidString.prefix(8)

    init?(directory: URL, maxEvents: Int, maxAge: TimeInterval) {
        self.directory = directory
        // Reads and removals go through DiskQueue (same file format, same
        // corrupt-file handling); appends are done here, without its scan.
        guard let disk = try? DiskQueue(directory: directory, byteCap: Int.max, maxFiles: Int.max) else {
            return nil
        }
        self.disk = disk
        self.maxAge = maxAge
        self.maxEvents = max(1, maxEvents)
        let names = Self.names(in: directory)
        fileCount = names.count
        counter = names.compactMap { name -> UInt64? in
            UInt64(name.dropFirst("queue-".count).prefix(while: \.isNumber))
        }.max() ?? 0
    }

    private static func names(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix("queue-") && $0.hasSuffix(".json") }
            .sorted()
    }

    var dropped: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedTotal
    }

    private func countDrop(_ n: Int) {
        guard n > 0 else { return }
        lock.lock()
        droppedTotal += n
        lock.unlock()
    }

    /// Writes one event file atomically (temp then rename, so a kill
    /// mid-write never leaves a torn file) and evicts the oldest past the
    /// event cap.
    func append(_ data: Data) {
        lock.lock()
        counter &+= 1
        let name = String(format: "queue-%012llu-%@.json", counter, String(suffix))
        try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
        fileCount += 1
        var evict = 0
        if fileCount > maxEvents { evict = fileCount - maxEvents }
        lock.unlock()
        guard evict > 0 else { return }
        let oldest = Array(Self.names(in: directory).prefix(evict))
        disk.remove(oldest)
        lock.lock()
        fileCount -= oldest.count
        droppedTotal += oldest.count
        lock.unlock()
    }

    private func forget(_ n: Int) {
        lock.lock()
        fileCount = max(0, fileCount - n)
        lock.unlock()
    }

    /// The next batch: at most 500 events and 512 KB with room for the
    /// envelope, oldest first; events past the age cap are removed and
    /// counted instead of returned.
    func nextBatch(now: Date) -> [(name: String, data: Data)] {
        while true {
            var corrupt = 0
            let files = disk.peek(
                maxEvents: RavenCaps.maxBatch,
                maxBytes: RavenCaps.maxBytes - 1024
            ) { corrupt += $0 }
            countDrop(corrupt)
            forget(corrupt)
            if files.isEmpty { return [] }
            var stale: [String] = []
            var fresh: [(name: String, data: Data)] = []
            for file in files {
                if let ts = Self.timestamp(file.data), now.timeIntervalSince(ts) > maxAge {
                    stale.append(file.name)
                } else {
                    fresh.append(file)
                }
            }
            if !stale.isEmpty {
                disk.remove(stale)
                countDrop(stale.count)
                forget(stale.count)
            }
            if !fresh.isEmpty || stale.isEmpty { return fresh }
        }
    }

    func remove(_ names: [String]) {
        disk.remove(names)
        forget(names.count)
    }

    func drop(_ names: [String]) {
        disk.remove(names)
        countDrop(names.count)
        forget(names.count)
    }

    /// Opt-out: everything queued goes.
    func removeAll() {
        disk.remove(Self.names(in: directory))
        lock.lock()
        fileCount = 0
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return fileCount
    }

    private static func timestamp(_ data: Data) -> Date? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ts = obj["ts"] as? String
        else { return nil }
        return RavenClock.parse(ts)
    }
}
