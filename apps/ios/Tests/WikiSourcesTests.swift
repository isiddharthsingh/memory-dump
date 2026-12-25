import Foundation
import Testing

@testable import MemoryDump

private final class FakeServer: WikiSource {
  let sources: [UUID]
  var saved: Set<UUID> = []
  var hasSavedPage = false
  var failing: Set<UUID> = []
  var isSilent = false
  var asked: [UUID] = []
  var running = 0
  var mostAtOnce = 0

  init(sources count: Int) {
    sources = (0..<count).map { _ in UUID() }
  }

  var page: TopicPageDetail {
    TopicPageDetail(
      id: UUID(), slug: "bread", title: "Bread", backlinks: nil, sourceItemIds: sources, version: 1, updatedAt: .now,
      bodyMd: "")
  }

  func item(_ id: UUID, title: String) -> ItemDetail {
    ItemDetail(
      id: id, url: "https://example.com", source: "web", status: .ready, title: title, summary: nil, thumbnailUrl: nil,
      tags: nil, error: nil, createdAt: .now, rawText: nil, people: nil, handles: nil, brandsProducts: nil,
      topics: nil, shareText: nil)
  }

  func wikiPage(_ slug: String) async throws -> TopicPageDetail {
    while isSilent { try await Task.sleep(for: .milliseconds(1)) }
    return page
  }

  func wiki(limit: Int) async throws -> [TopicPageSummary] { [] }

  func item(_ id: UUID) async throws -> ItemDetail {
    asked.append(id)
    running += 1
    mostAtOnce = max(mostAtOnce, running)
    defer { running -= 1 }
    try await Task.sleep(for: .milliseconds(20))
    if failing.remove(id) != nil { throw URLError(.timedOut) }
    return item(id, title: "latest")
  }
}

private struct Phone: WikiSource {
  let server: FakeServer

  func wikiPage(_ slug: String) async throws -> TopicPageDetail {
    guard server.hasSavedPage else { throw APIError.notSaved }
    return server.page
  }

  func wiki(limit: Int) async throws -> [TopicPageSummary] { throw APIError.notSaved }

  func item(_ id: UUID) async throws -> ItemDetail {
    guard server.saved.contains(id) else { throw APIError.notSaved }
    return server.item(id, title: "stored")
  }
}

@Suite(.timeLimit(.minutes(1))) struct WikiSourcesTests {
  private func titles(_ model: WikiPageModel) -> [String?] { model.order.map { model.sources[$0]?.title } }

  @Test func storedSourcesShowWithTheStoredPageAndThenGiveWay() async throws {
    let server = FakeServer(sources: 3)
    server.hasSavedPage = true
    server.saved = Set(server.sources)
    server.isSilent = true
    let model = WikiPageModel(slug: "bread", api: server, phone: Phone(server: server))
    let load = Task { await model.load() }
    while model.page == nil { await Task.yield() }
    #expect(titles(model) == ["stored", "stored", "stored"])

    server.isSilent = false
    await load.value
    #expect(titles(model) == ["latest", "latest", "latest"])
    await model.load()
    #expect(server.asked.count == 3)
  }

  @Test func sourcesThatAreNotOnThePhoneAreAskedForFirst() async throws {
    let server = FakeServer(sources: 6)
    server.saved = Set(server.sources.dropLast())
    let model = WikiPageModel(slug: "bread", api: server, phone: Phone(server: server))
    await model.load()
    #expect(server.asked == [server.sources[5]] + server.sources.dropLast())
    #expect(server.mostAtOnce == 1)
  }

  @Test func theOnesThatFailAreAskedForAgain() async throws {
    let server = FakeServer(sources: 4)
    let failing = [server.sources[1], server.sources[3]]
    server.failing = Set(failing)
    let model = WikiPageModel(slug: "bread", api: server, phone: Phone(server: server))
    await model.load()
    #expect(server.asked == server.sources + failing)
    #expect(model.sources.count == 4)
  }
}
