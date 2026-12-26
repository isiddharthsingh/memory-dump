import Foundation
import Testing

@testable import MemoryDump

@Suite(.serialized) struct OfflineSyncTests {
  @Test func aManifestFromBeforeTheLibrarysFileStillReads() throws {
    let json = #"{"items":["79D14C05-0D65-4993-A998-D39D993620AE","ready"],"wiki":{},"chats":[],"itemsUntil":"2026-12-01T00:00:00Z"}"#
    let manifest = try JSONDecoder().decode(OfflineSync.Manifest.self, from: Data(json.utf8))
    #expect(manifest.items.count == 1)
    #expect(manifest.library == nil)
  }

  @Test func aNewSaveIsFetchedWithoutTheRestOfTheLibrary() async throws {
    let (server, phone) = try await synced(saves: 450)
    let new = server.save(at: server.newest + 60)
    #expect(await phone.sync())
    #expect(server.asked == ["/items/changes", "/items/\(new.lower)", "/items?limit=25", "/wiki", "/chats"])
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
      if !fromAnOldInstall { #expect(ids.contains(before[5].id) == (stops == 0), "after \(stops) answers") }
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
    #expect(try await phone.offlineLibrary() == server.library())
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

  @Test func aCorrectionThatFailsIsTriedAgain() async throws {
    let (server, phone) = try await synced(saves: 60)
    server.lose(server.library()[40].id)
    server.save(at: server.newest + 60)
    server.refusing = "/items?limit=\(LibraryModel.maxPage)"
    #expect(await phone.sync())
    server.refusing = nil
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
  }

  @Test func theWeeklyDownloadFetchesAndRemovesWhatTheChangesLeftOut() async throws {
    let (server, phone) = try await synced(saves: 60)
    let lost = server.library()[40].id
    server.lose(lost)
    let new = server.save(at: server.newest + 60)
    server.changeUnannounced(new) { $0.changed = 0 }
    try phone.editManifest { $0.library!.downloadedAt = .now - 8 * 24 * 60 * 60 }
    #expect(await phone.sync())
    #expect(try await phone.offlineLibrary() == server.library())
    #expect(phone.saves.read("/items/\(new.lower)", user: phone.user) != nil)
    #expect(phone.saves.read("/items/\(lost.lower)", user: phone.user) == nil)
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
    let new = "/items/\(server.save(at: server.newest + 60).lower)"
    server.onAnswer = { if $0 == new { phone.signIn(UUID()) } }
    #expect(await phone.sync() == false)
    #expect(server.asked == ["/items/changes", new])
    #expect(phone.saves.read(SavedResponses.libraryKey, user: phone.user) == library)
  }

  @Test(arguments: [false, true]) func signingOutDuringASyncLeavesTheNextOneNothingToMiss(asSomeoneElse: Bool) async throws {
    let server = FakeServer()
    for i in 0..<60 { server.save(at: Double(i)) }
    let phone = Phone(server)
    let next = asSomeoneElse ? UUID() : phone.user
    var second: Task<Bool, Never>?
    server.onAnswer = {
      guard second == nil, $0 == "/items/\(server.library()[30].id.lower)" else { return }
      OfflineSync.stop()
      phone.saves.clear()
      phone.signIn(next)
      second = Task { await OfflineSync.run(using: phone.api) }
    }
    #expect(await phone.sync() == false)
    #expect(await second?.value == true)
    #expect(try await phone.offlineLibrary() == server.library())
    #expect(server.library().allSatisfy { phone.saves.read("/items/\($0.id.lower)", user: next) != nil })
  }

  @Test func aSaveDeletedInTheAppLeavesTheOfflineLibraryAtOnce() async throws {
    let (server, phone) = try await synced(saves: 60)
    let ids = server.library().map(\.id)
    for id in [ids[0], ids[24], ids[40]] { try await phone.api.deleteItem(id) }
    #expect(try await phone.offlineLibrary() == server.library())
    #expect(await phone.sync())
    #expect(phone.saves.deletedSaves(user: phone.user).isEmpty)
    #expect(try await phone.offlineLibrary() == server.library())
  }

  @Test func theListIsDownloadedAgainForNewFieldsAndEveryWeek() async throws {
    let (server, phone) = try await synced(saves: 60)
    for outdate: (inout OfflineSync.Library) -> Void in [
      { $0.shape = "id: UUID" }, { $0.downloadedAt = .now - 8 * 24 * 60 * 60 },
    ] {
      server.changeUnannounced(server.library()[40].id) { $0.title = "Changed by hand \(UUID())" }
      #expect(await phone.sync())
      #expect(try await phone.offlineLibrary() != server.library())
      try phone.editManifest { outdate(&$0.library!) }
      #expect(await phone.sync())
      #expect(server.asked.filter { $0.hasPrefix("/items/") } == ["/items/changes"])
      #expect(try await phone.offlineLibrary() == server.library())
      #expect(await phone.sync())
      #expect(server.asked == ["/items/changes", "/wiki", "/chats"])
    }
  }

  @Test func theShapeOfARowChangesWithItsFields() {
    struct Row { let id: UUID; var title: String? }
    struct WithAField { let id: UUID; var title: String?; var mood: String? }
    struct WithAType { let id: UUID; var title: ItemStatus? }
    let shapes = [ItemSummary.shape(of: Row(id: UUID())), ItemSummary.shape(of: WithAField(id: UUID())), ItemSummary.shape(of: WithAType(id: UUID()))]
    #expect(Set(shapes).count == 3)
    #expect(ItemSummary.shape(of: Row(id: UUID(), title: "Other")) == shapes[0])
    #expect(ItemSummary.shape.hasSuffix("kind: Optional<String>, doneAt: Optional<Date>, remindAt: Optional<Date>"))
  }

  @Test func theVersionBeforeDownloadsItsPagesAgainAfterThisOne() async throws {
    let server = FakeServer()
    for i in 0..<60 { server.save(at: Double(i)) }
    let phone = Phone(server)
    try await phone.syncAsBefore()
    #expect(await phone.sync())
    try phone.editManifest { #expect($0.itemsUntil == nil && $0.items.count == 60) }
  }

  @Test(arguments: 0..<12) func anyOrderOfEventsLeavesTheServersLibrary(seed: UInt64) async throws {
    try await RandomLife(seed: seed).run(events: 25)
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
  /// Called wherever a run may stop the app.
  var moment: (() -> Void)?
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
    if FileManager.default.fileExists(atPath: saves.root.path(percentEncoded: false)) {
      try FileManager.default.copyItem(at: saves.root, to: root)
    }
    return Phone(server, user: user, root: root)
  }

  /// What the Library shows without a server, scrolled to its end: a page that isn't full is the last, as there.
  func offlineLibrary() async throws -> [ItemSummary] {
    server.off = true
    defer { server.off = false }
    var page = try await api.libraryPage(limit: LibraryModel.pageSize).items
    var rows = page
    while page.count == LibraryModel.pageSize, let last = page.last {
      guard let more = try? await api.libraryRows(limit: LibraryModel.pageSize, after: last) else { break }
      page = more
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

  func editManifest(_ edit: (inout OfflineSync.Manifest) -> Void) throws {
    var manifest = try JSONDecoder().decode(
      OfflineSync.Manifest.self, from: #require(saves.read("offline-sync", user: user)))
    edit(&manifest)
    saves.write(try JSONEncoder().encode(manifest), "offline-sync", user: user)
  }

  func hasPage(after id: UUID) -> Bool {
    saves.read("/items?before=\(id.lower)&limit=25", user: user) != nil
  }
}

/// A phone and its server through events in a random order, looked at offline after each. The seed repeats a run.
private final class RandomLife: RandomNumberGenerator {
  private var state: UInt64
  private let server = FakeServer()
  private var phone: Phone
  /// On the phone since its last whole sync.
  private var known: Set<UUID> = []
  /// Deletes the phone was told of.
  private var gone: Set<UUID> = []
  private var log: [String] = []

  init(seed: UInt64) {
    state = seed
    phone = Phone(server)
  }

  func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }

  private func roll(_ range: Range<Int>) -> Int {
    var me = self
    return Int.random(in: range, using: &me)
  }

  private func anySave() -> UUID? {
    server.ids.isEmpty ? nil : server.ids[roll(0..<server.count)]
  }

  func run(events: Int) async throws {
    for i in 0..<roll(0..<90) { server.save(at: Double(i)) }
    if roll(0..<4) > 0 { try await sync() }
    for _ in 0..<events {
      try await event()
      await look()
    }
    server.failing = []
    try await sync()
    await look()
  }

  private func event() async throws {
    switch roll(0..<24) {
    case 0..<9: changeTheServer()
    case 9, 10:
      guard let id = anySave() else { return }
      log.append("delete in the app")
      try await phone.api.deleteItem(id)
      gone.insert(id)
    case 11:
      log.append("scroll")
      try await scroll()
    case 12:
      log.append("a month away")
      server.forgetsChanges = true
    case 13:
      log.append("a save's own answer fails, or all work again")
      guard server.failing.isEmpty, let id = anySave() else { return server.failing = [] }
      server.failing = [id]
      server.change(id) { $0.title = "Failing \(self.next())" }
    case 14:
      log.append("lost or damaged file")
      if roll(0..<2) == 0 {
        phone.saves.remove(SavedResponses.libraryKey, user: phone.user)
      } else {
        phone.saves.write(Data("[{".utf8), SavedResponses.libraryKey, user: phone.user)
      }
      known = []
    case 15:
      log.append("restored server")
      if let id = anySave() { server.lose(id) }
      server.save(at: server.newest + 1)
    case 16, 17: try await sync()
    case 18..<21: try await sync(killedAt: roll(1..<16))
    default: try await sync(answers: roll(0..<10))
    }
  }

  private func changeTheServer() {
    let id = anySave()
    switch roll(0..<8) {
    case 0..<3:
      log.append("new")
      for _ in 0..<(roll(0..<8) == 0 ? 30 : roll(1..<4)) {
        server.save(at: server.newest + [0, 0.000001, 1][roll(0..<3)], status: ["ready", "pending"][roll(0..<2)])
      }
    case 3, 4:
      guard let id else { return }
      log.append("edit")
      server.change(id) { $0.title = "Edited \(self.next())" }
    case 5:
      guard let id else { return }
      log.append("another status")
      server.change(id) { $0.status = $0.status == "pending" ? "processing" : "ready" }
    default:
      guard let id else { return }
      log.append("delete elsewhere")
      server.delete(id)
    }
  }

  private func scroll() async throws {
    var last = try await phone.api.libraryPage(limit: LibraryModel.pageSize).items.last
    for _ in 0..<roll(0..<4) {
      guard let row = last else { return }
      last = try await phone.api.libraryRows(limit: LibraryModel.pageSize, after: row).last
    }
  }

  /// All of a sync, one the connection leaves after some answers, or one the app is killed in.
  private func sync(answers: Int? = nil, killedAt kill: Int? = nil) async throws {
    let disturbed = roll(0..<3) == 0 ? roll(1..<9) : nil
    log.append("sync, answers \(answers.map(String.init) ?? "all"), killed \(kill.map(String.init) ?? "no"), disturbed \(disturbed.map(String.init) ?? "no")")
    var (moments, answered) = (0, 0)
    var copy: Phone?
    var told: Set<UUID> = []
    var meanwhile: Task<Void, Never>?
    phone.moment = { [self] in
      moments += 1
      guard moments == kill else { return }
      copy = try! phone.copy()
      if answered > 1 || phone.saves.deletedSaves(user: phone.user).isSuperset(of: server.told) { told = server.told }
      server.answersLeft = 0
    }
    server.onAnswer = { [self] _ in
      answered += 1
      phone.moment?()
      guard answered == disturbed else { return }
      changeTheServer()
      if kill == nil, answers == nil, let id = anySave() {
        meanwhile = Task { [self] in
          if (try? await phone.api.deleteItem(id)) != nil { gone.insert(id) }
          try? await scroll()
        }
      }
    }
    server.told = []
    server.answersLeft = answers
    let finished = await phone.sync()
    phone.moment = nil
    server.onAnswer = nil
    await meanwhile?.value
    server.answersLeft = nil
    if let copy {
      phone = copy
      gone.formUnion(told)
      return
    }
    gone.formUnion(server.told)
    guard finished else {
      #expect(answers != nil, "\(log)")
      return
    }
    server.forgetsChanges = false
    if (disturbed ?? .max) <= answered {
      await look()
      #expect(await phone.sync(), "\(log)")
    }
    #expect(try await phone.offlineLibrary() == server.library(), "\(log)")
    known = Set(server.ids)
  }

  private func look() async {
    // Nothing to open before the first sync.
    let rows = (try? await phone.offlineLibrary()) ?? []
    let ids = Set(rows.map(\.id))
    #expect(ids.count == rows.count, "\(log)")
    #expect(zip(rows, rows.dropFirst()).allSatisfy { $0.isListedBefore($1) }, "\(log)")
    #expect(known.intersection(server.ids).isSubset(of: ids), "\(log)")
    if await phone.saves.library(user: phone.user) != nil { #expect(ids.isDisjoint(with: gone), "\(log)") }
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
  /// The start of the requests it answers with an error.
  var refusing: String?
  /// The deletes in its last answer about changes.
  var told: Set<UUID> = []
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

  var ids: [UUID] { saves.map(\.id) }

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

  /// As a migration does that leaves updated_at alone.
  func changeUnannounced(_ id: UUID, _ edit: (inout Save) -> Void) {
    edit(&saves[saves.firstIndex { $0.id == id }!])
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

  func answer(_ url: URL, _ method: String) -> (status: Int, body: Any)? {
    let path = String(url.path().trimmingPrefix("/v1"))
    let query = Dictionary(
      (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
      uniquingKeysWith: { a, _ in a })
    guard !off, answersLeft != 0 else { return nil }
    answersLeft? -= 1
    let name = path == "/items" ? path + "?" + (url.query() ?? "") : path
    asked.append(name)
    defer { onAnswer?(name) }
    if let refusing, name.hasPrefix(refusing) { return (500, ["detail": "Internal Server Error"]) }
    switch path {
    case "/items/changes":
      let since = query["since"].flatMap(Int.init)
      let full = since == nil || forgetsChanges
      if !full { told = Set(deleted.filter { $0.changed > since! }.map(\.id)) }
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
      if method == "DELETE" {
        delete(id)
        return (200, [:])
      }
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
    let (url, method) = (request.url!, request.httpMethod!)
    let name = request.value(forHTTPHeaderField: Self.header) ?? ""
    let answer: (status: Int, body: Data, count: Int)? = DispatchQueue.main.sync {
      MainActor.assumeIsolated {
        guard let server = FakeServer.all[name] else { return nil }
        return server.answer(url, method).map {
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
