import Foundation
import Synchronization

struct PodcastHTTPClient: Sendable {
  struct Response: Sendable {
    let data: Data
    let http: HTTPURLResponse
    let canonicalURL: URL
  }

  let session: URLSession

  init(session: URLSession? = nil) {
    if let session {
      self.session = session
    } else {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.httpShouldSetCookies = false
      configuration.urlCache = nil
      configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
      configuration.timeoutIntervalForRequest = 15
      configuration.timeoutIntervalForResource = 45
      self.session = URLSession(configuration: configuration)
    }
  }

  func fetch(_ request: URLRequest, limit: Int) async throws -> Response {
    guard let url = request.url else { throw PodcastServiceError.invalidURL }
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
      guard (200..<300).contains(response.statusCode) else {
        throw PodcastServiceError.httpStatus(response.statusCode)
      }
      guard response.expectedContentLength <= Int64(limit) else {
        throw PodcastServiceError.feedTooLarge
      }

      var data = Data()
      if response.expectedContentLength > 0 {
        data.reserveCapacity(Int(min(response.expectedContentLength, Int64(limit))))
      }
      for try await byte in bytes {
        guard data.count < limit else { throw PodcastServiceError.feedTooLarge }
        data.append(byte)
      }
      try Task.checkCancellation()
      return Response(data: data, http: response, canonicalURL: redirects.canonicalURL)
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as URLError
      where error.code == .notConnectedToInternet || error.code == .networkConnectionLost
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
