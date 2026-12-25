import Foundation
import Testing

@testable import MemoryDump

private final class FakeServer: ReaderSource {
  let id = UUID()
  var savedItems: [UUID: ItemDetail] = [:]
  var savedPages: Set<String> = []
  let savedRelated: RelatedResponse
  var latest: RelatedResponse?
  var isSilent = false
  var asked = 0

  init(saved: [ItemSummary], topics: [TopicPageSummary] = [], related: [ItemSummary]? = nil) {
    savedRelated = RelatedResponse(inWiki: topics, related: saved)
    latest = related.map { RelatedResponse(inWiki: [], related: $0) }
    for save in saved { savedItems[save.id] = detail(save.id) }
    savedItems[id] = detail(id)
  }

  func detail(_ id: UUID) -> ItemDetail {
    ItemDetail(
      id: id, url: "https://example.com", source: "web", status: .ready, title: nil, summary: nil, thumbnailUrl: nil,
      tags: nil, error: nil, createdAt: .now, rawText: nil, people: nil, handles: nil, brandsProducts: nil,
      topics: nil, shareText: nil)
  }

  func item(_ id: UUID) async throws -> ItemDetail {
    while isSilent { try await Task.sleep(for: .milliseconds(1)) }
    return detail(id)
  }

  func related(_ id: UUID) async throws -> RelatedResponse {
    asked += 1
    guard let latest else { throw URLError(.networkConnectionLost) }
    return latest
  }

  func wikiPage(_ slug: String) async throws -> TopicPageDetail { throw URLError(.networkConnectionLost) }
}

private struct Phone: ReaderSource {
  let server: FakeServer

  func item(_ id: UUID) async throws -> ItemDetail {
    guard let item = server.savedItems[id] else { throw APIError.notSaved }
    return item
  }

  func related(_ id: UUID) async throws -> RelatedResponse { server.savedRelated }

  func wikiPage(_ slug: String) async throws -> TopicPageDetail {
    guard server.savedPages.contains(slug) else { throw APIError.notSaved }
    return TopicPageDetail(
      id: UUID(), slug: slug, title: slug, backlinks: nil, sourceItemIds: nil, version: 1, updatedAt: .now,
      bodyMd: "")
  }
}

@Suite(.timeLimit(.minutes(1))) struct RelatedFromPhoneTests {
  private func saves(_ titles: String...) -> [ItemSummary] {
    titles.map {
      ItemSummary(
        id: UUID(), url: "https://example.com", source: "web", status: .ready, title: $0, summary: nil,
        thumbnailUrl: nil, tags: nil, error: nil, createdAt: .now)
    }
  }

  private func topics(_ slugs: String...) -> [TopicPageSummary] {
    slugs.map {
      TopicPageSummary(
        id: UUID(), slug: $0, title: $0, backlinks: nil, sourceItemIds: nil, version: 1, updatedAt: .now)
    }
  }

  private func titles(_ model: ItemReaderModel) -> [String?]? { model.related?.related.map(\.title) }

  @Test func theStoredListShowsBeforeTheServerAnswersAndThenGivesWay() async throws {
    let server = FakeServer(saved: saves("a", "b"), related: saves("c"))
    server.isSilent = true
    let model = ItemReaderModel(id: server.id, api: server, phone: Phone(server: server))
    let load = Task { await model.load() }
    while model.item == nil { await Task.yield() }
    #expect(titles(model) == ["a", "b"])
    while server.asked == 0 { await Task.yield() }
    #expect(titles(model) == ["a", "b"])

    server.isSilent = false
    await load.value
    #expect(titles(model) == ["c"])
    await model.load()
    #expect(server.asked == 1)
  }

  @Test func aListWithASaveThatLeftThePhoneWaitsForTheServer() async throws {
    let list = saves("a", "deleted")
    let server = FakeServer(saved: list, related: [list[0]])
    server.savedItems[list[1].id] = nil
    server.isSilent = true
    let model = ItemReaderModel(id: server.id, api: server, phone: Phone(server: server))
    let load = Task { await model.load() }
    while model.item == nil { await Task.yield() }
    #expect(model.related == nil)

    server.isSilent = false
    await load.value
    #expect(titles(model) == ["a"])
  }

  @Test func aListWithATopicThatLeftThePhoneWaitsForTheServer() async throws {
    let server = FakeServer(saved: saves("a"), topics: topics("kept", "merged"), related: saves("a"))
    server.savedPages = ["kept"]
    server.isSilent = true
    let model = ItemReaderModel(id: server.id, api: server, phone: Phone(server: server))
    let load = Task { await model.load() }
    while model.item == nil { await Task.yield() }
    #expect(model.related == nil)

    server.isSilent = false
    await load.value
    #expect(model.related?.inWiki.isEmpty == true)
  }

  @Test func withoutTheServerOnlyWhatIsStillOnThePhoneShows() async throws {
    let list = saves("a", "deleted")
    let server = FakeServer(saved: list, topics: topics("kept", "merged"))
    server.savedItems[list[1].id] = nil
    server.savedPages = ["kept"]
    let model = ItemReaderModel(id: server.id, api: server, phone: Phone(server: server))
    await model.load()
    #expect(titles(model) == ["a"])
    #expect(model.related?.inWiki.map(\.slug) == ["kept"])

    server.latest = RelatedResponse(inWiki: [], related: saves("c"))
    await model.load()
    #expect(titles(model) == ["c"])
  }

  @Test func theStoredListStaysWhenTheServersFailsAndIsAskedForAgain() async throws {
    let server = FakeServer(saved: saves("a", "b"))
    let model = ItemReaderModel(id: server.id, api: server, phone: Phone(server: server))
    await model.load()
    #expect(titles(model) == ["a", "b"])
    server.latest = RelatedResponse(inWiki: [], related: saves("c"))
    await model.load()
    #expect(titles(model) == ["c"])
  }

  @Test func theFiveCardsAreTheServersFiveAndTheOnesOnScreenDoNotMove() async throws {
    let old = saves("a", "b", "c", "d", "e", "f"), new = saves("new")
    let server = FakeServer(saved: old, related: [old[4], new[0], old[0], old[1], old[3], old[2]])
    let model = ItemReaderModel(id: server.id, api: server, phone: Phone(server: server))
    await model.load()
    #expect(titles(model) == ["a", "b", "new", "d", "e"])
  }

  @Test func placesAreKept() {
    struct Card: Identifiable { let id: Int }
    func merged(_ latest: [Int], _ shown: [Int]) -> [Int] {
      latest.map(Card.init).keepingPlaces(of: shown.map(Card.init)).map(\.id)
    }
    #expect(merged([3, 1, 2], []) == [3, 1, 2])
    #expect(merged([3, 1, 2], [1, 2, 3]) == [1, 2, 3])
    #expect(merged([4, 3, 1], [1, 2, 3]) == [1, 4, 3])
    #expect(merged([3], [1, 2, 3]) == [3])
    #expect(merged([4, 1, 5], [1]) == [1, 4, 5])
    #expect(merged([], [1]) == [])
  }
}
