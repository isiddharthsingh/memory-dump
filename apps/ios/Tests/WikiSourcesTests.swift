import Foundation
import Testing

@testable import MemoryDump

private final class FakeServer: WikiSource {
  let sources: [UUID]
  var saved: Set<UUID> = []
  var hasSavedPage = false
  var failing: Set<UUID> = []
  var gone: Set<UUID> = []
  var isSilent = false
  var isOffline = false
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
    if gone.contains(id) { throw APIError.http(404, "") }
    if isOffline, !saved.contains(id) { throw URLError(.cannotConnectToHost) }
    return item(id, title: isOffline ? "stored" : "latest")
  }

  func addCorrection(_ slug: String, text: String) async throws -> TopicPageDetail { page }

  func removeCorrection(_ slug: String, id: UUID) async throws -> TopicPageDetail { page }
}

private struct Phone: WikiSource {
  let server: FakeServer
  let isOffline = false

  func wikiPage(_ slug: String) async throws -> TopicPageDetail {
    guard server.hasSavedPage else { throw APIError.notSaved }
    return server.page
  }

  func wiki(limit: Int) async throws -> [TopicPageSummary] { throw APIError.notSaved }

  func item(_ id: UUID) async throws -> ItemDetail {
    guard server.saved.contains(id) else { throw APIError.notSaved }
    return server.item(id, title: "stored")
  }

  func addCorrection(_ slug: String, text: String) async throws -> TopicPageDetail { throw APIError.notSaved }

  func removeCorrection(_ slug: String, id: UUID) async throws -> TopicPageDetail { throw APIError.notSaved }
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

  @Test func aSourceTheServerNoLongerHasIsAskedForOnce() async throws {
    let server = FakeServer(sources: 3)
    server.gone = [server.sources[0]]
    let model = WikiPageModel(slug: "bread", api: server, phone: Phone(server: server))
    await model.load()
    await model.load()
    #expect(server.asked == server.sources)
  }

  @Test func storedCopiesGivenOfflineAreAskedForAgain() async throws {
    let server = FakeServer(sources: 3)
    server.saved = Set(server.sources)
    server.isOffline = true
    let model = WikiPageModel(slug: "bread", api: server, phone: Phone(server: server))
    await model.load()
    #expect(titles(model) == ["stored", "stored", "stored"])

    server.isOffline = false
    await model.load()
    #expect(titles(model) == ["latest", "latest", "latest"])
  }

  @Test func twoLoadsAtOnceStillAskForOneSourceAtATime() async throws {
    let server = FakeServer(sources: 4)
    server.saved = Set(server.sources)
    let model = WikiPageModel(slug: "bread", api: server, phone: Phone(server: server))
    async let first: Void = model.load()
    async let second: Void = model.load()
    _ = await (first, second)
    #expect(server.asked == server.sources)
    #expect(server.mostAtOnce == 1)
  }

  @Test func leavingThePageStopsTheAsking() async throws {
    let server = FakeServer(sources: 5)
    let model = WikiPageModel(slug: "bread", api: server, phone: Phone(server: server))
    let load = Task { await model.load() }
    while server.asked.isEmpty { await Task.yield() }
    load.cancel()
    await load.value
    #expect(server.asked.count == 1)

    await model.load()
    #expect(model.sources.count == 5)
  }

  @Test func leavingBeforeThePageArrivesIsNotAnError() async throws {
    let server = FakeServer(sources: 1)
    server.isSilent = true
    let model = WikiPageModel(slug: "bread", api: server, phone: Phone(server: server))
    let load = Task { await model.load() }
    await Task.yield()
    load.cancel()
    await load.value
    #expect(model.error == nil)
  }
}
