import CryptoKit
import Foundation

enum PodcastURL {
  static func https(
    _ value: String?, relativeTo base: URL? = nil, upgradingHTTP: Bool = true
  ) -> URL? {
    guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
      let url = URL(string: value, relativeTo: base)?.absoluteURL,
      var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let host = components.host, !host.isEmpty,
      components.user == nil, components.password == nil,
      let scheme = components.scheme?.lowercased(),
      scheme == "https" || (scheme == "http" && upgradingHTTP)
    else { return nil }

    components.scheme = "https"
    components.host = host.lowercased()
    if components.port == 443 || (scheme == "http" && components.port == 80) {
      components.port = nil
    }
    components.fragment = nil
    return components.url
  }

  /// Whether a URL is HTTPS with a host and no credentials, as everything the app requests
  /// must be.
  static func isPublicHTTPS(_ url: URL) -> Bool {
    url.scheme?.lowercased() == "https" && url.host?.isEmpty == false && url.user == nil
      && url.password == nil
  }

  static func digest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}
