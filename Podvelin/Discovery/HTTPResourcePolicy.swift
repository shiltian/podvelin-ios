import Foundation

struct HTTPResourcePolicy {
  let expires: Date
  let allowsStorage: Bool
  let allowsStale: Bool

  init(headers: [String: String], storedAt: Date, defaultFreshness: TimeInterval) {
    let directives = (headers["cache-control"] ?? "").lowercased().split(separator: ",").map {
      $0.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
    }
    let names = Set(directives.compactMap(\.first))
    let maxAge = directives.first { $0.first == "max-age" && $0.count == 2 }
      .flatMap { TimeInterval($0[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))) }
    let responseDate = Self.httpDate(headers["date"]) ?? storedAt
    let expiryLifetime = Self.httpDate(headers["expires"])?.timeIntervalSince(responseDate)
    let age = max(0, headers["age"].flatMap(TimeInterval.init) ?? 0)
    let currentAge = max(age, storedAt.timeIntervalSince(responseDate))
    let lifetime = min(
      defaultFreshness, (maxAge ?? expiryLifetime ?? defaultFreshness) - currentAge)
    allowsStorage = !names.contains("no-store")
    allowsStale = allowsStorage && !names.contains("no-cache") && !names.contains("must-revalidate")
    expires = storedAt.addingTimeInterval(names.contains("no-cache") ? 0 : max(0, lifetime))
  }

  static func headers(from response: HTTPURLResponse) -> [String: String] {
    let fields = ["cache-control", "date", "expires", "age", "etag", "last-modified"]
    return fields.reduce(into: [:]) { headers, field in
      headers[field] = response.value(forHTTPHeaderField: field)
    }
  }

  static func revalidatedHeaders(_ previous: [String: String], by response: HTTPURLResponse)
    -> [String: String]
  {
    var headers = previous
    headers.removeValue(forKey: "age")
    headers.removeValue(forKey: "date")
    return headers.merging(self.headers(from: response)) { _, latest in latest }
  }

  static func canReuseAfter(_ error: Error) -> Bool {
    guard let error = error as? URLError else { return false }
    switch error.code {
    case .notConnectedToInternet, .timedOut, .cannotFindHost, .cannotConnectToHost,
      .networkConnectionLost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
      return true
    default:
      return false
    }
  }

  private static func httpDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    return formatter.date(from: value)
  }
}
