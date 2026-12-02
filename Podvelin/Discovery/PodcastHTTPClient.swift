import Foundation
import Synchronization

/// Requests the directory's and publishers' resources: over HTTPS only, redirects included,
/// and within a size limit. A client with a cache keeps responses as their caching headers
/// allow, and when the server can't be reached it answers from the cache however old the
/// copy is.
struct PodcastHTTPClient: Sendable {
  struct Response: Sendable {
    let data: Data
    let http: HTTPURLResponse
    let canonicalURL: URL
  }

  let session: URLSession

  /// Without a cache every request reaches the server, as feed requests do with the
  /// validators the store keeps.
  init(configuration: URLSessionConfiguration = .ephemeral, cache: URLCache? = nil) {
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = cache
    configuration.requestCachePolicy =
      cache == nil ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 45
    session = URLSession(configuration: configuration)
  }

  func fetch(_ request: URLRequest, limit: Int) async throws -> Response {
    do {
      return try await load(request, limit: limit)
    } catch let error as PodcastServiceError
      where error.isUnreachable && session.configuration.urlCache != nil
    {
      var kept = request
      kept.cachePolicy = .returnCacheDataDontLoad
      guard let response = try? await load(kept, limit: limit) else { throw error }
      return response
    }
  }

  private func load(_ request: URLRequest, limit: Int) async throws -> Response {
    guard let url = request.url, PodcastURL.isPublicHTTPS(url) else {
      throw PodcastServiceError.invalidURL
    }
    let redirects = HTTPSRedirects(startingAt: url)
    do {
      let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
      defer { bytes.task.cancel() }
      guard let response = response as? HTTPURLResponse else {
        throw PodcastServiceError.unavailable
      }
      if response.statusCode == 304 {
        return Response(data: Data(), http: response, canonicalURL: redirects.canonicalURL)
      }
      guard (200..<300).contains(response.statusCode), response.statusCode != 206 else {
        throw PodcastServiceError.httpStatus(response.statusCode)
      }
      guard response.expectedContentLength <= Int64(limit) else {
        throw PodcastServiceError.responseTooLarge
      }

      var data = Data()
      if response.expectedContentLength > 0 {
        data.reserveCapacity(Int(min(response.expectedContentLength, Int64(limit))))
      }
      for try await byte in bytes {
        guard data.count < limit else { throw PodcastServiceError.responseTooLarge }
        data.append(byte)
      }
      try Task.checkCancellation()
      return Response(data: data, http: response, canonicalURL: redirects.canonicalURL)
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as URLError
      where [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed].contains(error.code)
    {
      throw PodcastServiceError.offline
    } catch is URLError {
      throw PodcastServiceError.unavailable
    }
  }
}

private final class HTTPSRedirects: NSObject, URLSessionTaskDelegate {
  private struct State {
    var canonicalURL: URL
    var count = 0
    var usesTemporaryRedirect = false
  }

  private let state: Mutex<State>

  init(startingAt url: URL) { state = Mutex(State(canonicalURL: url)) }

  var canonicalURL: URL { state.withLock { $0.canonicalURL } }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? {
    guard let url = PodcastURL.https(request.url?.absoluteString, upgradingHTTP: false) else {
      return nil
    }
    return state.withLock { state in
      guard state.count < 8 else { return nil }
      state.count += 1
      if response.statusCode == 301 || response.statusCode == 308 {
        if !state.usesTemporaryRedirect { state.canonicalURL = url }
      } else {
        state.usesTemporaryRedirect = true
      }
      return request
    }
  }
}
