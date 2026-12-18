import Accelerate
import Foundation

/// Count 20 ms frames above -50 dBFS so a stray hotkey press doesn't finalize room noise.
enum SpeechActivity {
  static let minSpeechMs = 250

  static func voicedSamples(_ chunk: [Float], sampleRate: Int) -> Int {
    let frame = sampleRate / 50
    var voiced = 0
    chunk.withUnsafeBufferPointer { buf in
      for start in stride(from: 0, to: buf.count, by: frame) {
        let n = min(frame, buf.count - start)
        var rms: Float = 0
        vDSP_rmsqv(buf.baseAddress! + start, 1, &rms, vDSP_Length(n))
        if rms > 0.003 { voiced += n }
      }
    }
    return voiced
  }
}

struct SocketFailure: Error, Sendable {
  let message: String
}

protocol RealtimeTransport: AnyObject, Sendable {
  func start(_ receive: @escaping @Sendable (Result<String, SocketFailure>) -> Void)
  func send(_ message: [String: Any])
  func close()
}

/// One ordered JSON stream for either provider. Accept both binary and text WebSocket messages.
final class RealtimeSocket: RealtimeTransport, @unchecked Sendable {
  /// Reuse the URLSession (and TLS state) across dictations, with a fresh socket for each.
  static func connectionPool() -> @Sendable (URLRequest) -> any RealtimeTransport {
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 120
    c.waitsForConnectivity = false
    c.networkServiceType = .responsiveData
    let session = URLSession(configuration: c)
    return { RealtimeSocket(task: session.webSocketTask(with: $0)) }
  }

  private let task: URLSessionWebSocketTask
  private var onEvent: (@Sendable (Result<String, SocketFailure>) -> Void)?

  init(task: URLSessionWebSocketTask) {
    self.task = task
  }

  deinit {
    task.cancel(with: .goingAway, reason: nil)
  }

  func start(_ onEvent: @escaping @Sendable (Result<String, SocketFailure>) -> Void) {
    self.onEvent = onEvent
    task.priority = URLSessionTask.highPriority
    task.resume()
    receive()
  }

  func send(_ message: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
    task.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
      if let error, let self { self.onEvent?(.failure(self.connectionError(error))) }
    }
  }

  func close() {
    task.cancel(with: .normalClosure, reason: nil)
  }

  private func receive() {
    task.receive { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(.string(let s)):
        self.onEvent?(.success(s))
        self.receive()
      case .success(.data(let d)):
        self.onEvent?(.success(String(decoding: d, as: UTF8.self)))
        self.receive()
      case .success:
        self.receive()
      case .failure(let error):
        self.onEvent?(.failure(self.connectionError(error)))
      }
    }
  }

  /// A rejected handshake (bad key, no access) surfaces as a generic socket error; name the HTTP status instead.
  private func connectionError(_ error: Error) -> SocketFailure {
    if let http = task.response as? HTTPURLResponse, http.statusCode != 101 {
      return SocketFailure(message: "HTTP \(http.statusCode)")
    }
    return SocketFailure(message: error.localizedDescription)
  }
}
