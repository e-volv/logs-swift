import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// One POST to `/api/public/v1/track`: the same identity headers as the
/// logs transport, a gzipped `{sentAt, batch}` body. Retry policy lives in
/// `RavenClient.deliver`, so a test can drive every branch.
final class RavenTransport {
    let url: URL
    let key: String
    let appID: String
    let installID: String
    let session: URLSession

    init(url: URL, key: String, appID: String, installID: String, session: URLSession) {
        self.url = url
        self.key = key
        self.appID = appID
        self.installID = installID
        self.session = session
    }

    func post(_ body: Data) -> Transport.Result {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = Constants.deliveryTimeoutSeconds
        request.setValue("Bearer \(key)", forHTTPHeaderField: "authorization")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(appID, forHTTPHeaderField: "x-evolve-app-id")
        request.setValue(installID, forHTTPHeaderField: "x-evolve-install-id")
        let gzipped = Transport.gzip(body)
        if gzipped != body {
            request.setValue("gzip", forHTTPHeaderField: "content-encoding")
        }
        request.httpBody = gzipped

        var status = 0
        var retryAfter: String?
        let semaphore = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse {
                status = http.statusCode
                retryAfter = http.value(forHTTPHeaderField: "Retry-After")
            }
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + Constants.deliveryTimeoutSeconds + 5)
        return Transport.Result(status: status, retryAfter: retryAfter)
    }
}

/// Raven retry delays: `retry-after` (seconds or an HTTP date) when the
/// server sent one, capped at 30 s and never negative; otherwise full
/// jitter over an exponential backoff from 1 s to 30 s.
enum RavenBackoff {
    static func delaySeconds(attempt: Int, retryAfter: String?, now: Date = Date()) -> Double {
        if let parsed = parseRetryAfter(retryAfter, now: now) {
            return min(RavenCaps.backoffMaxSeconds, max(0, parsed))
        }
        let ceiling = min(
            RavenCaps.backoffMaxSeconds,
            RavenCaps.backoffBaseSeconds * pow(2, Double(max(0, attempt - 1)))
        )
        return Double.random(in: 0 ... ceiling)
    }

    static func parseRetryAfter(_ header: String?, now: Date = Date()) -> Double? {
        guard let raw = header?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if let seconds = Double(raw) { return seconds.isFinite ? seconds : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: raw) else { return nil }
        return date.timeIntervalSince(now)
    }
}
