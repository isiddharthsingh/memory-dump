import Foundation
import Network
import Synchronization
import Testing

@testable import MemoryDump

@Suite(.timeLimit(.minutes(1))) struct PictureLoadingTests {
  /// Answers everything but pictures, which it leaves waiting.
  private nonisolated final class SilentPictures: Sendable {
    let url: URL
    private let listener: NWListener
    private let open = Mutex<[NWConnection]>([])

    init() async throws {
      let listener = try NWListener(using: .tcp, on: .any)
      self.listener = listener
      let ready = AsyncStream<UInt16> { found in
        listener.stateUpdateHandler = { if $0 == .ready { found.yield(listener.port!.rawValue) } }
        listener.newConnectionHandler = { _ in }
        listener.start(queue: .global())
      }
      var port: UInt16 = 0
      for await found in ready { port = found; break }
      url = URL(string: "http://127.0.0.1:\(port)")!
      listener.newConnectionHandler = { [weak self] connection in
        self?.open.withLock { $0.append(connection) }
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
          guard let data, !String(decoding: data, as: UTF8.self).contains("/thumbnail") else { return }
          connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8), completion: .idempotent)
        }
      }
    }

    var connections: Int { open.withLock { $0.count } }

    func stop() {
      listener.cancel()
      open.withLock { for connection in $0 { connection.cancel() } }
    }
  }

  @Test func aSaveOpensWhilePicturesHoldEveryConnectionTheyCan() async throws {
    let server = try await SilentPictures()
    defer { server.stop() }
    let url = server.url
    let pictures = (0..<12).map { n in
      Task { try await APIClient.pictures.data(from: url.appending(path: "\(n)/thumbnail")) }
    }
    defer { for picture in pictures { picture.cancel() } }
    while server.connections < 6 { try await Task.sleep(for: .milliseconds(5)) }

    let save = URLRequest(url: url.appending(path: "save"), timeoutInterval: 3)
    let (body, _) = try await APIClient.session.data(for: save)
    #expect(String(decoding: body, as: UTF8.self) == "ok")
  }

  /// Work that ends when told to, and what has started so far.
  private final class Work {
    let queue: NewestFirstQueue<Int>
    private var started: [Int] = []
    private var running: [Int: CheckedContinuation<Void, any Error>] = [:]

    init(atOnce: Int) {
      queue = NewestFirstQueue(atOnce: atOnce)
    }

    func ask(_ numbers: ClosedRange<Int>) async {
      for n in numbers {
        let asked = AsyncStream.makeStream(of: Void.self)
        Task {
          asked.continuation.finish()
          try await queue.run(n) {
            started.append(n)
            try await withCheckedThrowingContinuation { running[n] = $0 }
          }
        }
        for await _ in asked.stream {}
      }
    }

    func end(_ n: Int, throwing error: (any Error)? = nil) throws {
      let ending = try #require(running[n])
      running[n] = nil
      if let error { ending.resume(throwing: error) } else { ending.resume() }
    }

    /// What has started once `count` have.
    func started(_ count: Int) async throws -> [Int] {
      for _ in 0..<1000 where started.count < count { try await Task.sleep(for: .milliseconds(2)) }
      return started
    }
  }

  @Test func theNewestWaitingPictureGoesNext() async throws {
    let work = Work(atOnce: 2)
    await work.ask(1...5)
    #expect(try await work.started(2) == [1, 2])
    try work.end(1)
    #expect(try await work.started(3) == [1, 2, 5])
    await work.ask(6...6)
    try work.end(2)
    #expect(try await work.started(4) == [1, 2, 5, 6])
    try work.end(5)
    try work.end(6)
    #expect(try await work.started(6) == [1, 2, 5, 6, 4, 3])
    try work.end(4)
    try work.end(3)
  }

  @Test func aWaitingPictureAskedForAgainGoesNext() async throws {
    let work = Work(atOnce: 1)
    await work.ask(1...5)
    #expect(try await work.started(1) == [1])
    work.queue.askAgain(2)
    work.queue.askAgain(1)
    try work.end(1)
    #expect(try await work.started(2) == [1, 2])
    try work.end(2)
    #expect(try await work.started(3) == [1, 2, 5])
    try work.end(5)
    #expect(try await work.started(4) == [1, 2, 5, 4])
    try work.end(4)
    #expect(try await work.started(5) == [1, 2, 5, 4, 3])
    try work.end(3)
  }

  @Test func aPictureThatFailsMakesRoomForTheNext() async throws {
    let work = Work(atOnce: 1)
    await work.ask(1...2)
    #expect(try await work.started(1) == [1])
    try work.end(1, throwing: URLError(.timedOut))
    #expect(try await work.started(2) == [1, 2])
    try work.end(2, throwing: URLError(.networkConnectionLost))
    await work.ask(3...3)
    #expect(try await work.started(3) == [1, 2, 3])
    try work.end(3)
  }
}
