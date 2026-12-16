import Foundation
#if canImport(UIKit)
    import UIKit
#endif

/// The numbers of wire protocol v1 (plan 54), identical in every SDK.
enum RavenCaps {
    static let maxBatch = 500
    static let maxBytes = 512 * 1024
    static let maxKeys = 255
    static let maxValueBytes = 1024
    static let maxNameLength = 200
    static let maxAttempts = 5
    static let backoffBaseSeconds: Double = 1
    static let backoffMaxSeconds: Double = 30
    static let truncatedSuffix = "…[truncated]"
    static let libraryName = "e-volv-logs-swift"
}

/// Monotonic ULIDs: 48 bits of milliseconds and 80 random bits in
/// Crockford base32. Two ids minted in one millisecond increment the random
/// part, so ids sort in mint order.
enum ULID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastMillis: UInt64 = 0
    nonisolated(unsafe) private static var lastRandom = [UInt8](repeating: 0, count: 10)

    static func make(now: Date = RavenClock.now()) -> String {
        lock.lock()
        defer { lock.unlock() }
        var millis = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        if millis <= lastMillis {
            millis = lastMillis
            increment()
        } else {
            lastMillis = millis
            for i in 0 ..< 10 { lastRandom[i] = UInt8.random(in: 0 ... 255) }
        }
        var out = [Character]()
        out.reserveCapacity(26)
        for i in stride(from: 9, through: 0, by: -1) {
            out.append(alphabet[Int((millis >> UInt64(i * 5)) & 31)])
        }
        // 80 random bits, read 5 at a time from the most significant end.
        for digit in 0 ..< 16 {
            var value = 0
            for bit in 0 ..< 5 {
                let index = digit * 5 + bit
                let byte = lastRandom[index / 8]
                let set = (byte >> (7 - UInt8(index % 8))) & 1
                value = (value << 1) | Int(set)
            }
            out.append(alphabet[value])
        }
        return String(out)
    }

    private static func increment() {
        var i = 9
        while i >= 0 {
            if lastRandom[i] == 255 {
                lastRandom[i] = 0
                i -= 1
            } else {
                lastRandom[i] += 1
                return
            }
        }
        // 80 bits exhausted inside one millisecond: borrow the next one.
        lastMillis += 1
    }

    static func isValid(_ text: String) -> Bool {
        text.count == 26 && text.allSatisfy { alphabet.contains($0) }
    }
}

/// Property cleaning: redaction (the shared backstop plus `redactKeys`, at
/// every depth), 255 top-level keys, 1 KB strings on a UTF-8 boundary,
/// non-finite numbers and non-JSON values dropped. Never throws.
enum RavenProps {
    static func clean(
        _ props: [String: Any],
        redact: (String) -> Bool
    ) -> (props: [String: Any], truncated: Bool) {
        var truncated = false
        let keys = props.keys.sorted()
        if keys.count > RavenCaps.maxKeys { truncated = true }
        var out: [String: Any] = [:]
        for key in keys.prefix(RavenCaps.maxKeys) {
            if let value = cleanValue(props[key] as Any, key: key, redact: redact, depth: 0, truncated: &truncated) {
                out[key] = value
            }
        }
        return (out, truncated)
    }

    private static func cleanValue(
        _ value: Any,
        key: String?,
        redact: (String) -> Bool,
        depth: Int,
        truncated: inout Bool
    ) -> Any? {
        if let key, redact(key) { return Constants.redacted }
        if depth > 16 {
            truncated = true
            return nil
        }
        switch value {
        case is NSNull:
            return NSNull()
        case let string as String:
            let cut = truncate(string)
            if cut != string { truncated = true }
            return cut
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
            let double = number.doubleValue
            guard double.isFinite else {
                truncated = true
                return nil
            }
            return number
        case let date as Date:
            return RavenClock.iso(date)
        case let url as URL:
            return truncate(url.absoluteString)
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            for (childKey, child) in dict {
                if let next = cleanValue(child, key: childKey, redact: redact, depth: depth + 1, truncated: &truncated) {
                    out[childKey] = next
                }
            }
            return out
        case let array as [Any]:
            return array.compactMap {
                cleanValue($0, key: nil, redact: redact, depth: depth + 1, truncated: &truncated)
            }
        default:
            truncated = true
            return nil
        }
    }

    /// Cuts a string to 1 KB of UTF-8 on a scalar boundary and marks it.
    static func truncate(_ string: String) -> String {
        guard string.utf8.count > RavenCaps.maxValueBytes else { return string }
        var bytes = 0
        var scalars = String.UnicodeScalarView()
        for scalar in string.unicodeScalars {
            let size = String(scalar).utf8.count
            if bytes + size > RavenCaps.maxValueBytes { break }
            scalars.append(scalar)
            bytes += size
        }
        return String(scalars) + RavenCaps.truncatedSuffix
    }
}

/// The `context` object of every event. No IDFA, no IP address, no
/// location, no carrier: the hardware model string, the OS, the app and
/// the screen size only.
enum RavenContext {
    static func make(appVersion: String, appBuild: String, bundleID: String) -> [String: Any] {
        var context: [String: Any] = [
            "library": ["name": RavenCaps.libraryName, "version": Constants.sdkVersion],
            "os": ["name": osName(), "version": osVersion()],
            "device": ["model": hardwareModel(), "type": deviceType()],
            "app": ["version": appVersion, "build": appBuild, "bundleId": bundleID],
            "locale": Locale.current.identifier,
            "timezone": TimeZone.current.identifier,
        ]
        if Thread.isMainThread {
            apply(uiFacts(), to: &context)
        }
        return context
    }

    /// Fills the main-thread-only fields into [context].
    static func apply(_ facts: (type: String, screen: [String: Any]?), to context: inout [String: Any]) {
        var device = context["device"] as? [String: Any] ?? [:]
        device["type"] = facts.type
        context["device"] = device
        if let screen = facts.screen { context["screen"] = screen }
    }

    static func osName() -> String {
        #if os(iOS)
            return "iOS"
        #elseif os(macOS)
            return "macOS"
        #else
            return "unknown"
        #endif
    }

    static func osVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// `hw.machine` (`iPhone15,2`); the simulator reports the modelled
    /// device through its environment.
    static func hardwareModel() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return simulated
        }
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }

    /// The UI facts (device type, screen) that UIKit only answers on the
    /// main thread. Test hook: replaced by RavenTestHooks to observe which
    /// thread reads them.
    nonisolated(unsafe) static var uiFacts: () -> (type: String, screen: [String: Any]?) = {
        (deviceType(), screen())
    }

    static func deviceType() -> String {
        #if os(iOS)
            if Thread.isMainThread {
                return UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "phone"
            }
            return "phone"
        #else
            return "desktop"
        #endif
    }

    static func screen() -> [String: Any]? {
        #if os(iOS)
            guard Thread.isMainThread else { return nil }
            let bounds = UIScreen.main.bounds
            return [
                "w": Int(bounds.width),
                "h": Int(bounds.height),
                "density": Double(UIScreen.main.scale),
            ]
        #else
            return nil
        #endif
    }

    static func bundleVersion() -> (version: String, build: String) {
        let info = Bundle.main.infoDictionary ?? [:]
        return (
            info["CFBundleShortVersionString"] as? String ?? "0",
            info["CFBundleVersion"] as? String ?? "0"
        )
    }
}
