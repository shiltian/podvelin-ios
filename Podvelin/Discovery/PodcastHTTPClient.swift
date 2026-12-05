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
    let transfer = Transfer(startingAt: url, limit: limit)
    let task = session.dataTask(with: request)
    task.delegate = transfer
    do {
      let (data, response) = try await transfer.run(task)
      return Response(data: data, http: response, canonicalURL: transfer.canonicalURL)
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

/// A request's transfer: it follows redirects over HTTPS only, and collects the body in the
/// pieces the session delivers, stopping once it's larger than the limit.
private final class Transfer: NSObject, URLSessionDataDelegate, Sendable {
  private struct State {
    var canonicalURL: URL
    var redirects = 0
    var usesTemporaryRedirect = false
    var response: HTTPURLResponse?
    var data = Data()
    /// Why the transfer was stopped, when it was stopped on purpose.
    var failure: PodcastServiceError?
    var continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>?
  }

  private let limit: Int
  private let state: Mutex<State>

  init(startingAt url: URL, limit: Int) {
    self.limit = limit
    state = Mutex(State(canonicalURL: url))
  }

  var canonicalURL: URL { state.withLock { $0.canonicalURL } }

  func run(_ task: URLSessionDataTask) async throws -> (Data, HTTPURLResponse) {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        state.withLock { $0.continuation = continuation }
        task.resume()
      }
    } onCancel: {
      task.cancel()
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? {
    guard let url = PodcastURL.https(request.url?.absoluteString, upgradingHTTP: false) else {
      return nil
    }
    return state.withLock { state in
      guard state.redirects < 8 else { return nil }
      state.redirects += 1
      if response.statusCode == 301 || response.statusCode == 308 {
        if !state.usesTemporaryRedirect { state.canonicalURL = url }
      } else {
        state.usesTemporaryRedirect = true
      }
      return request
    }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
  ) async -> URLSession.ResponseDisposition {
    state.withLock { state in
      guard let response = response as? HTTPURLResponse else {
        state.failure = .unavailable
        return .cancel
      }
      // Not Modified answers a request that names what the client already has.
      let accepted =
        response.statusCode == 304
        || (200..<300).contains(response.statusCode) && response.statusCode != 206
      guard accepted else {
        state.failure = .httpStatus(response.statusCode)
        return .cancel
      }
      guard response.expectedContentLength <= Int64(limit) else {
        state.failure = .responseTooLarge
        return .cancel
      }
      state.response = response
      return .allow
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let fits = state.withLock { state in
      guard state.data.count + data.count <= limit else {
        state.failure = .responseTooLarge
        return false
      }
      // A body that arrives in one piece is kept as delivered, not copied.
      if state.data.isEmpty { state.data = data } else { state.data.append(data) }
      return true
    }
    if !fits { dataTask.cancel() }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    let (continuation, result) = state.withLock { state in
      defer { state.continuation = nil }
      let result: Result<(Data, HTTPURLResponse), any Error> =
        if let failure = state.failure {
          .failure(failure)
        } else if let error {
          .failure(error)
        } else if let response = state.response {
          .success((state.data, response))
        } else {
          .failure(PodcastServiceError.unavailable)
        }
      return (state.continuation, result)
    }
    continuation?.resume(with: result)
  }
}
