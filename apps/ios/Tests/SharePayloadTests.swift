import Foundation
import Testing
import UniformTypeIdentifiers

@testable import MemoryDump

@Suite(.serialized) struct SharePayloadTests {
  private let folder = FileManager.default.temporaryDirectory.appending(path: "share-\(UUID().uuidString)")

  private func file(_ name: String, bytes: Int = 10) throws -> NSItemProvider {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: name)
    try Data(repeating: 7, count: bytes).write(to: url)
    let provider = try #require(NSItemProvider(contentsOf: url))
    provider.suggestedName = url.deletingPathExtension().lastPathComponent
    return provider
  }

  private func share(_ attachments: [NSItemProvider]) async throws -> SharePayload {
    let item = NSExtensionItem()
    item.attachments = attachments
    return try await SharePayload.extract(from: [item])
  }

  private func enqueue(_ attachments: [NSItemProvider]) async throws -> (entries: [QueuedShare], lost: [Error]) {
    guard case .files(let files, let note) = try await share(attachments) else {
      Issue.record("not read as files")
      return ([], [])
    }
    return try await SharePayload.enqueue(files, note: note)
  }

  private func queued(_ title: String) -> Bool { ShareQueue.pending().contains { $0.title == title } }

  private func inbox() throws -> Set<URL> {
    try Set(FileManager.default.contentsOfDirectory(at: ShareQueue.inbox, includingPropertiesForKeys: nil))
  }

  private func isTooLarge(_ error: Error) -> Bool {
    if case ShareError.tooLarge = error { true } else { false }
  }

  @Test func everySharedPhotoAndPDFIsQueuedWithTheNote() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let note = NSItemProvider(object: "from the trip" as NSString)
    let (entries, lost) = try await enqueue([file("a.png"), file("b.jpeg"), note, file("c.pdf")])
    defer { entries.forEach(ShareQueue.remove) }
    #expect(entries.map(\.title) == ["a.png", "b.jpeg", "c.pdf"])
    #expect(entries.map(\.note) == Array(repeating: "from the trip", count: 3))
    #expect(lost.isEmpty)
    #expect(Set(ShareQueue.pending().map(\.id)).isSuperset(of: entries.map(\.id)))
    let types = entries.map { if case .file(_, let type) = $0.kind { type } else { "" } }
    #expect(types == ["image/png", "image/jpeg", "application/pdf"])
  }

  @Test func aFileThatIsTooLargeLosesOnlyItself() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (entries, lost) = try await enqueue(
      [file("a.png"), file("big.png", bytes: ShareQueue.maxFileBytes + 1), file("c.png")])
    defer { entries.forEach(ShareQueue.remove) }
    #expect(entries.map(\.title) == ["a.png", "c.png"])
    #expect(lost.count == 1 && lost.allSatisfy(isTooLarge))
  }

  @Test func aShareWhoseOnlyFileIsTooLargeSaysSo() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let big = try file("big.png", bytes: ShareQueue.maxFileBytes + 1)
    await #expect { _ = try await enqueue([big]) } throws: { isTooLarge($0) }
  }

  @Test(.timeLimit(.minutes(1))) func cancellingWhileAFileLoadsQueuesNoneOfThem() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let before = try inbox()
    let (loading, started) = AsyncStream.makeStream(of: Void.self)
    let endless = NSItemProvider()
    endless.registerFileRepresentation(for: .png) { _ in
      started.finish()
      return Progress(totalUnitCount: 1)
    }
    let first = try file("cancelled.png")
    let sharing = Task { try await enqueue([first, endless]) }
    for await _ in loading {}
    #expect(queued("cancelled.png"))
    sharing.cancel()
    await #expect(throws: CancellationError.self) { try await sharing.value }
    #expect(!queued("cancelled.png"))
    #expect(try inbox() == before)
  }

  @Test func aVideoAmongPhotosCountsAsLost() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (entries, lost) = try await enqueue([file("a.png"), file("clip.mov"), file("b.png")])
    defer { entries.forEach(ShareQueue.remove) }
    #expect(entries.map(\.title) == ["a.png", "b.png"])
    #expect(lost.map(\.localizedDescription) == ["Videos can’t be saved."])
  }

  @Test func aLinkWithoutAFileIsStillALink() async throws {
    let url = URL(string: "https://example.com/post")!
    guard case .link(url, _, _) = try await share([NSItemProvider(object: url as NSURL)]) else {
      Issue.record("not read as a link")
      return
    }
  }

  @Test func sendingSeveralStopsOnceTheServerCantBeReached() async throws {
    let entries = try (0..<4).map {
      try ShareQueue.enqueueLink(URL(string: "https://example.com/\($0)")!, note: nil, title: "\($0)")
    }
    defer { entries.forEach(ShareQueue.remove) }
    var tried: [String?] = []
    let result = await ShareQueue.sendAll(entries) { entry in
      tried.append(entry.title)
      return switch entry.title {
      case "0": .sent
      case "1": .refused(APIError.http(422, "no"))
      default: .waiting(URLError(.timedOut))
      }
    }
    #expect(tried == ["0", "1", "2"])
    #expect(result.sent == 1)
    #expect(result.refused.map(\.share.id) == [entries[1].id])
    #expect((result.waiting as? URLError)?.code == .timedOut)
  }

  @Test func whatHoldsUpTheQueueIsTheReasonGiven() async throws {
    let entries = try (0..<2).map {
      try ShareQueue.enqueueLink(URL(string: "https://example.com/held/\($0)")!, note: nil, title: "\($0)")
    }
    defer { entries.forEach(ShareQueue.remove) }
    let result = await ShareQueue.sendAll(entries) {
      .waiting($0.title == "0" ? APIError.http(500, "") : APIError.signedOut)
    }
    #expect(result.waiting as? APIError == .signedOut)
  }
}
