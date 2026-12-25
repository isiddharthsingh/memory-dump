import Foundation
import Testing

@testable import MemoryDump

@Suite(.serialized) struct OfflineSyncTests {
  @Test func aManifestFromBeforeTheLibrarysFileStillReads() throws {
    let json = #"{"items":["79D14C05-0D65-4993-A998-D39D993620AE","ready"],"wiki":{},"chats":[],"itemsUntil":"2026-12-01T00:00:00Z"}"#
    let manifest = try JSONDecoder().decode(OfflineSync.Manifest.self, from: Data(json.utf8))
    #expect(manifest.items.count == 1)
    #expect(manifest.libraryIsWhole == nil)
  }

  @Test func aNewSaveIsFetchedWithoutTheRestOfTheLibrary() async throws {
    let (server, phone) = try await synced(saves: 450)
    let new = server.save(at: server.newest + 60)
    #expect(await phone.sync())
    #expect(server.asked == ["/items/changes", "/items?limit=25", "/items/\(new.lower)", "/wiki", "/chats"])
    #expect(try await phone.offlineLibrary() == server.library())
    #expect(await phone.sync())
    #expect(server.asked == ["/items/changes", "/wiki", "/chats"])
  }

  @Test func aFirstSyncKeepsTheWholeLibraryInTheServersOrder() async throws {
    let server = FakeServer()
    for i in 0..<450 { server.save(at: Double(i)) }
    let phone = Phone(server)
    #expect(await phone.sync())
    #expect(server.asked.filter { $0.hasPrefix("/items?") }.count == 4)
    #expect(try await phone.offlineLibrary() == server.library())
  }

  @Test func everyKindOfChangeReachesTheOfflineLibrary() async throws {
    let (server, phone) = try await synced(saves: 120)
    let ids = server.library().map(\.id)
    server.change(ids[3]) { $0.title = "Renamed on the first page" }
    server.change(ids[60]) { $0.doneAt = "2026-11-01T09:00:00Z" }
    server.change(ids[119]) { $0.status = "ready" }
    server.delete(ids[10])
    server.delete(ids[80])
    let pending = server.save(at: server.newest + 60, status: "pending")
    for _ in 0..<30 { server.save(at: server.newest + 1) }
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())

    server.change(pending) { $0.status = "ready" }
    #expect(await phone.sync())
    let library = try await phone.offlineLibrary()
    #expect(library == server.library())
    #expect(library.first { $0.id == pending }?.status == .ready)
  }

  @Test func savesMadeAtTheSameMomentKeepTheServersOrder() async throws {
    let server = FakeServer()
    for _ in 0..<40 { server.save(at: 100) }
    for _ in 0..<40 { server.save(at: 100.000001) }
    let phone = Phone(server)
    #expect(await phone.sync())
    for _ in 0..<5 { server.save(at: 100) }
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
  }

  @Test func readsOnFromARowTheLibraryDoesNotHave() async throws {
    let (server, phone) = try await synced(saves: 100)
    let before = server.library()
    for _ in 0..<40 { server.save(at: server.newest + 1) }
    _ = try await phone.api.libraryPage(limit: 25)
    #expect(try await phone.offlineLibrary() == Array(server.library().prefix(25)) + before)
  }

  @Test func afterAMonthAwayTheListReplacesTheLibrary() async throws {
    let (server, phone) = try await synced(saves: 120)
    let ids = server.library().map(\.id)
    server.delete(ids[70])
    server.change(ids[90]) { $0.title = "Renamed while away" }
    server.save(at: server.newest + 60)
    server.forgetsChanges = true
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
    #expect(phone.saves.read("/items/\(ids[70].lower)", user: phone.user) == nil)
  }

  @Test func aSaveWhoseDetailsCantBeReadDoesNotStartTheSyncOver() async throws {
    let (server, phone) = try await synced(saves: 60)
    let odd = server.save(at: server.newest + 60)
    server.change(odd) { $0.keeps = [["kind": "tool"]] }
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
    #expect(await phone.sync())
    #expect(server.asked == ["/items/changes", "/wiki", "/chats"])
  }

  @Test func anInstallFromBeforeTheLibrarysFileKeepsItsCopyAndFetchesNoSaveAgain() async throws {
    let server = FakeServer()
    for i in 0..<120 { server.save(at: Double(i)) }
    let phone = Phone(server)
    _ = try await phone.savePagesAsBefore()
    server.save(at: server.newest + 60)
    try await phone.syncAsBefore()
    _ = try await phone.api.listItems(limit: 25, source: "web")
    _ = try await phone.api.listItems(limit: 25, before: server.library()[24].id, source: "web")
    let old = server.library()
    #expect(phone.hasPage(after: old[24].id) && phone.hasPage(after: old[25].id))

    #expect(try await phone.offlineLibrary() == old)
    server.off = true
    #expect(await phone.sync() == false)
    #expect(try await phone.offlineLibrary() == old)

    server.save(at: server.newest + 60)
    server.delete(old[49].id)
    #expect(await phone.sync())
    #expect(server.asked.filter { $0.hasPrefix("/items/") }.count == 2)
    #expect(try await phone.offlineLibrary() == server.library())
    #expect(!old.contains { phone.hasPage(after: $0.id) })
    #expect(phone.saves.read("/items?limit=25&source=web", user: phone.user) != nil)
    #expect(phone.saves.read("/items?before=\(old[24].id.lower)&limit=25&source=web", user: phone.user) != nil)
  }

  @Test(arguments: [false, true]) func aSyncStoppedAnywhereLeavesAWholeLibrary(fromAnOldInstall: Bool) async throws {
    let server = FakeServer()
    for i in 0..<250 { server.save(at: Double(i)) }
    let phone = Phone(server)
    if fromAnOldInstall { try await phone.syncAsBefore() } else { #expect(await phone.sync()) }
    let before = server.library()
    server.delete(before[5].id)
    server.delete(before[230].id)
    server.change(before[100].id) { $0.title = "Renamed" }
    for _ in 0..<3 { server.save(at: server.newest + 1) }
    let after = server.library()

    var stops = 0
    while true {
      let copy = try phone.copy()
      server.answersLeft = stops
      let finished = await copy.sync()
      server.answersLeft = nil
      let ids = try await copy.offlineLibrary().map(\.id)
      #expect(Set(ids).count == ids.count)
      #expect(Set(before.map(\.id)).intersection(after.map(\.id)).isSubset(of: ids), "after \(stops) answers")
      #expect(ids.contains(before[5].id) == ids.contains(before[230].id), "after \(stops) answers")
      if finished { break }
      #expect(await copy.sync())
      #expect(try await copy.offlineLibrary() == after)
      stops += 1
    }
    #expect(stops > 7)
  }

  @Test func aLibraryThatCantBeWrittenIsTriedAgain() async throws {
    let (server, phone) = try await synced(saves: 60)
    let before = server.library()
    let file = phone.saves.file(SavedResponses.libraryKey, phone.user).path(percentEncoded: false)
    server.delete(before[40].id)
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file)
    defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file) }
    #expect(await phone.sync() == false)
    #expect(try await phone.offlineLibrary() == before)
    #expect(phone.saves.read("/items/\(before[40].id.lower)", user: phone.user) != nil)
    try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file)
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
  }

  @Test func aDamagedLibraryIsFetchedAgain() async throws {
    let (server, phone) = try await synced(saves: 60)
    phone.saves.write(Data("[{".utf8), SavedResponses.libraryKey, user: phone.user)
    server.save(at: server.newest + 60)
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
  }

  @Test(arguments: [false, true]) func aLostLibraryIsReplacedByTheServersListNotThePhonesCopies(damaged: Bool) async throws {
    let (server, phone) = try await synced(saves: 60)
    let renamed = server.library()[40].id
    server.change(renamed) { $0.title = "Renamed while away" }
    server.forgetsChanges = true
    #expect(await phone.sync())
    server.forgetsChanges = false
    if damaged {
      phone.saves.write(Data("[{".utf8), SavedResponses.libraryKey, user: phone.user)
    } else {
      phone.saves.remove(SavedResponses.libraryKey, user: phone.user)
    }

    server.save(at: server.newest + 60)
    server.answersLeft = 2
    #expect(await phone.sync() == false)
    server.answersLeft = nil
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
  }

  @Test func aDamagedLibraryIsFetchedAgainWhenNothingChanged() async throws {
    let (server, phone) = try await synced(saves: 60)
    phone.saves.write(Data("[{".utf8), SavedResponses.libraryKey, user: phone.user)
    #expect(try await phone.offlineLibrary().count == 25)
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
  }

  @Test func aSaveWhoseOwnAnswerFailsStillReachesTheOfflineLibrary() async throws {
    let (server, phone) = try await synced(saves: 60)
    let broken = server.save(at: server.newest + 60)
    for _ in 0..<30 { server.save(at: server.newest + 1) }
    server.failing = [broken]
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
  }

  @Test func aSaveDeletedDuringTheSyncIsNotPutBack() async throws {
    let (server, phone) = try await synced(saves: 60)
    let deleted = server.library()[40].id
    server.change(deleted) { $0.title = "Renamed, then deleted" }
    server.failing = [server.save(at: server.newest + 60)]
    server.onAnswer = { if $0 == "/items/\(deleted.lower)" { server.delete(deleted) } }
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
  }

  @Test func aRowTheChangesLeftOutIsCorrectedByTheCount() async throws {
    let (server, phone) = try await synced(saves: 60)
    let ids = server.library().map(\.id)
    server.lose(ids[40])
    server.lose(ids[50])
    server.save(at: server.newest + 60)
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
    #expect(await phone.sync())
    #expect(server.asked == ["/items/changes", "/wiki", "/chats"])
  }

  @Test func pagesSavedWhileTheLibraryWasLostAreRemoved() async throws {
    let (server, phone) = try await synced(saves: 60)
    phone.saves.remove(SavedResponses.libraryKey, user: phone.user)
    let rows = server.library()
    _ = try await phone.api.libraryRows(limit: LibraryModel.pageSize, after: rows[24])
    #expect(phone.hasPage(after: rows[24].id))
    #expect(await phone.sync())
    #expect(!phone.hasPage(after: rows[24].id))
  }

  @Test func aPageOfTheFilterBeforeIsNotAddedToTheNewOne() async throws {
    let (server, phone) = try await synced(saves: 60)
    let model = LibraryModel(api: phone.api)
    await model.reload()
    server.onAnswer = { if $0.contains("before=") { model.filter = .source("web") } }
    await model.loadMore()
    #expect(model.items == Array(server.library().prefix(25)))
  }

  @Test func rowsPastTheFirstPageStayOnScreenWhenTheServerGoesAway() async throws {
    let (server, phone) = try await synced(saves: 60)
    let earlier = LibraryModel(api: phone.api)
    await earlier.reload()
    await earlier.loadMore()
    await earlier.reload()
    server.delete(server.library()[10].id)
    server.save(at: server.newest + 60)
    let model = LibraryModel(api: phone.api)
    await model.reload()
    await model.loadMore()
    server.off = true
    await model.reload()
    #expect(model.items == Array(server.library().prefix(50)))
    await model.loadMore()
    #expect(model.items.count > 50)
  }

  @Test func theOfflineCountIsTheSyncs() async throws {
    let (server, phone) = try await synced(saves: 60)
    server.save(at: server.newest + 60)
    #expect(await phone.sync())
    server.off = true
    #expect(try await phone.api.libraryPage(limit: LibraryModel.pageSize).count == 61)
  }

  @Test func anOldInstallBackAfterAMonthKeepsNoOldPages() async throws {
    let server = FakeServer()
    for i in 0..<60 { server.save(at: Double(i)) }
    let phone = Phone(server)
    try await phone.syncAsBefore()
    let old = server.library()
    server.delete(old[24].id)
    server.forgetsChanges = true
    #expect(await phone.sync())
    #expect(!old.contains { phone.hasPage(after: $0.id) })
  }

  @Test func anotherAccountSigningInStopsTheSync() async throws {
    let (server, phone) = try await synced(saves: 60)
    let library = phone.saves.read(SavedResponses.libraryKey, user: phone.user)
    server.save(at: server.newest + 60)
    server.onAnswer = { if $0 == "/items?limit=25" { phone.signIn(UUID()) } }
    #expect(await phone.sync() == false)
    #expect(server.asked == ["/items/changes", "/items?limit=25"])
    #expect(phone.saves.read(SavedResponses.libraryKey, user: phone.user) == library)
  }

  private func synced(saves count: Int) async throws -> (FakeServer, Phone) {
    let server = FakeServer()
    for i in 0..<count { server.save(at: Double(i), status: i == 0 ? "processing" : "ready") }
    let phone = Phone(server)
    #expect(await phone.sync())
    return (server, phone)
  }
}

private final class Phone {
  let server: FakeServer
  let user: UUID
  let saves: SavedResponses
  let api: APIClient
  private let store: SessionStore

  init(_ server: FakeServer, user: UUID = UUID(), root: URL? = nil) {
    self.server = server
    self.user = user
    saves = SavedResponses(root: root ?? FileManager.default.temporaryDirectory.appending(path: "sync-\(UUID())"))
    store = SessionStore(key: "test-sync-\(UUID())")
    api = APIClient(saves: saves, store: store, http: server.session)
    signIn(user)
  }

  isolated deinit {
    store.clear()
    saves.clear()
  }

  func signIn(_ user: UUID) {
    store.save(
      Session(accessToken: "a", refreshToken: "r", user: User(id: user, email: "e@x.com", displayName: nil, createdAt: .now)))
  }

  func sync() async -> Bool {
    server.asked = []
    return await OfflineSync.run(using: api)
  }

  /// The same phone, as it would be if the app were killed now.
  func copy() throws -> Phone {
    let root = FileManager.default.temporaryDirectory.appending(path: "sync-\(UUID())")
    try FileManager.default.copyItem(at: saves.root, to: root)
    return Phone(server, user: user, root: root)
  }

  /// What the Library shows without a server, scrolled to its end.
  func offlineLibrary() async throws -> [ItemSummary] {
    server.off = true
    defer { server.off = false }
    var rows = try await api.libraryPage(limit: LibraryModel.pageSize).items
    while let last = rows.last {
      guard let more = try? await api.libraryRows(limit: LibraryModel.pageSize, after: last), !more.isEmpty else { break }
      rows += more
    }
    return rows
  }

  func savePagesAsBefore() async throws -> [ItemSummary] {
    try await APIClient.everyPage(limit: 25) { before in try await api.listItems(limit: 25, before: before) }
  }

  /// How the app synced when each page of the library was a file.
  func syncAsBefore() async throws {
    var manifest = OfflineSync.Manifest()
    manifest.itemsUntil = try await api.itemChanges(since: nil).until
    for item in try await savePagesAsBefore() { manifest.items[item.id] = try await api.item(item.id).status }
    saves.write(try JSONEncoder().encode(manifest), "offline-sync", user: user)
  }

  func hasPage(after id: UUID) -> Bool {
    saves.read("/items?before=\(id.lower)&limit=25", user: user) != nil
  }
}

/// The server's lists, saves and change feed, in memory.
private final class FakeServer {
  struct Save {
    let id: UUID
    let at: TimeInterval
    var status: String
    var title: String?
    var doneAt: String?
    var keeps: [[String: String]] = []
    var changed: Int

    var row: [String: Any] {
      [
        "id": id.lower, "url": "https://example.com/\(id.lower)", "source": "web", "status": status,
        "title": title ?? NSNull(), "summary": NSNull(), "thumbnail_url": NSNull(), "tags": ["a", "b"],
        "error": NSNull(), "created_at": FakeServer.time(at), "kind": "other", "done_at": doneAt ?? NSNull(),
        "remind_at": NSNull(),
      ]
    }
  }

  static var all: [String: FakeServer] = [:]

  let session: URLSession
  var asked: [String] = []
  var off = false
  var answersLeft: Int?
  var forgetsChanges = false
  var failing: Set<UUID> = []
  var onAnswer: ((String) -> Void)?
  private var saves: [Save] = []
  private var deleted: [(id: UUID, at: TimeInterval, changed: Int)] = []
  private var clock = 0

  init() {
    let name = UUID().uuidString
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [FakeConnection.self]
    config.httpAdditionalHeaders = [FakeConnection.header: name]
    session = URLSession(configuration: config)
    Self.all[name] = self
  }

  var count: Int { saves.count }

  var newest: TimeInterval { saves.map(\.at).max() ?? 0 }

  @discardableResult func save(at: TimeInterval, status: String = "ready") -> UUID {
    clock += 1
    let id = UUID()
    saves.append(Save(id: id, at: at, status: status, title: "Save \(clock)", changed: clock))
    saves.sort { ($0.at, $0.id.uuidString) > ($1.at, $1.id.uuidString) }
    return id
  }

  func change(_ id: UUID, _ edit: (inout Save) -> Void) {
    clock += 1
    let i = saves.firstIndex { $0.id == id }!
    edit(&saves[i])
    saves[i].changed = clock
  }

  func delete(_ id: UUID) {
    clock += 1
    let i = saves.firstIndex { $0.id == id }!
    deleted.append((id, saves.remove(at: i).at, clock))
  }

  /// A save the changes never name, as when the database is restored from a backup made before it.
  func lose(_ id: UUID) {
    saves.removeAll { $0.id == id }
  }

  func library() -> [ItemSummary] {
    try! JSONDecoder.api.decode([ItemSummary].self, from: JSONSerialization.data(withJSONObject: saves.map(\.row)))
  }

  func answer(_ url: URL) -> (status: Int, body: Any)? {
    let path = String(url.path().trimmingPrefix("/v1"))
    let query = Dictionary(
      (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
      uniquingKeysWith: { a, _ in a })
    guard !off, answersLeft != 0 else { return nil }
    answersLeft? -= 1
    let name = path == "/items" ? path + "?" + (url.query() ?? "") : path
    asked.append(name)
    defer { onAnswer?(name) }
    switch path {
    case "/items/changes":
      let since = query["since"].flatMap(Int.init)
      let full = since == nil || forgetsChanges
      return (200, [
        "full": full, "until": String(clock),
        "changed": full ? [] : saves.filter { $0.changed > since! }.map(\.id.lower),
        "deleted": full ? [] : deleted.filter { $0.changed > since! }.map(\.id.lower),
      ])
    case "/items":
      var rows = saves[...]
      if let before = query["before"].flatMap(UUID.init) {
        guard let at = saves.first(where: { $0.id == before })?.at ?? deleted.first(where: { $0.id == before })?.at
        else { return (404, ["detail": "Unknown cursor"]) }
        rows = rows.drop { ($0.at, $0.id.uuidString) >= (at, before.uuidString) }
      }
      return (200, rows.prefix(Int(query["limit"]!)!).map(\.row))
    case "/wiki", "/chats": return (200, [])
    default:
      guard let id = UUID(uuidString: url.lastPathComponent), let save = saves.first(where: { $0.id == id })
      else { return (404, ["detail": "Item not found"]) }
      guard !failing.contains(id) else { return (500, ["detail": "Internal Server Error"]) }
      return (200, save.row.merging(["raw_text": "Text", "keeps": save.keeps]) { a, _ in a })
    }
  }

  static func time(_ at: TimeInterval) -> String {
    let whole = Date(timeIntervalSince1970: 1_793_000_000 + at.rounded(.down)).ISO8601Format()
    let micros = Int(((at - at.rounded(.down)) * 1_000_000).rounded())
    return micros == 0 ? whole : whole.dropLast() + String(format: ".%06dZ", micros)
  }
}

private nonisolated final class FakeConnection: URLProtocol {
  static let header = "X-Fake-Server"

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    let (url, name) = (request.url!, request.value(forHTTPHeaderField: Self.header) ?? "")
    let answer: (status: Int, body: Data, count: Int)? = DispatchQueue.main.sync {
      MainActor.assumeIsolated {
        guard let server = FakeServer.all[name] else { return nil }
        return server.answer(url).map {
          ($0.status, try! JSONSerialization.data(withJSONObject: $0.body), server.count)
        }
      }
    }
    guard let answer else {
      client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
      return
    }
    let response = HTTPURLResponse(
      url: url, statusCode: answer.status, httpVersion: "HTTP/1.1",
      headerFields: ["X-Item-Count": String(answer.count)])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: answer.body)
    client?.urlProtocolDidFinishLoading(self)
  }
}
