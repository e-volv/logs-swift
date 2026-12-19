import Foundation

struct RavenAttribution {
    static let keys = [
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content",
        "gclid", "fbclid", "msclkid", "ttclid", "li_fat_id",
    ]

    static func parse(_ raw: String) -> (event: [String: Any], initial: [String: Any], last: [String: Any]) {
        guard let components = URLComponents(string: raw) else { return ([:], [:], [:]) }
        var event: [String: Any] = [:]
        var initial: [String: Any] = [:]
        var last: [String: Any] = [:]
        for item in components.queryItems ?? [] where keys.contains(item.name) {
            let value = String((item.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(255))
            if value.isEmpty { continue }
            event["$\(item.name)"] = value
            initial["$initial_\(item.name)"] = value
            last["$last_touch_\(item.name)"] = value
        }
        return (event, initial, last)
    }
}
