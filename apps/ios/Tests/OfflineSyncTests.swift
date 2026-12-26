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

/// What the Library lists from the phone's own rows: here, so that no other sync runs meanwhile.
extension OfflineSyncTests {
  nonisolated static let filters: [LibraryModel.Filter] = [
    .all, .source("youtube"), .kind("place"), .tag("b"), .tag("caf\u{e9}"), .reminders,
  ]

  @Test(arguments: filters) func aFilterNeverOpenedListsTheServersRowsWithoutIt(filter: LibraryModel.Filter) async throws {
    let (server, phone) = try await mixed(saves: 240)
    let online = LibraryModel(filter: filter, api: phone.api)
    try await scrollToTheEnd(online)
    #expect(!online.items.isEmpty)

    let fresh = try phone.copy()
    fresh.forgetPages()
    server.off = true
    let away = LibraryModel(filter: filter, api: fresh.api)
    try await scrollToTheEnd(away)
    #expect(away.items == online.items)
    #expect(away.error == nil)
  }

  @Test func aFilterNeverOpenedDoesNotWaitForASilentServer() async throws {
    let (server, phone) = try await mixed(saves: 60)
    server.silent = true
    let model = LibraryModel(api: phone.api)
    let opening = Task { await model.setFilter(.source("youtube")) }
    try await until { model.loaded }
    #expect(model.items == Array(server.library().filter { $0.source == "youtube" }.prefix(25)))
    server.silent = false
    await opening.value
  }

  @Test func aSmartListStaysWithTheServer() async throws {
    let (server, phone) = try await mixed(saves: 60)
    server.off = true
    let model = LibraryModel(filter: .list(UUID()), api: phone.api)
    await model.reload()
    #expect(model.items.isEmpty)
    #expect(model.error != nil)
  }

  @Test func theNextRowsComeFromThePhoneUntilASlowServerAnswers() async throws {
    let (server, phone) = try await synced(saves: 120)
    let model = LibraryModel(api: phone.api, patience: .milliseconds(5))
    await model.reload()
    let before = server.library()
    server.delete(before[30].id)
    server.change(before[40].id) { $0.title = "Renamed" }
    server.delete(before[70].id)
    server.asked = []
    server.silent = true
    let first = Task { await model.loadMore() }
    try await until { model.items.count == 50 }
    #expect(!model.isLoadingMore)
    await model.loadMore()
    #expect(model.items == Array(before.prefix(75)))
    #expect(server.waiting.count == 1)

    server.silent = false
    await first.value
    #expect(server.asked.count == 2)
    #expect(model.items == Array(server.library().prefix(75)))
    await model.loadMore()
    #expect(model.items == Array(server.library().prefix(100)))
    #expect(model.hasMore)
  }

  @Test func rowsAddedJustAsTheServerAnswersAreAskedForToo() async throws {
    let (server, phone) = try await synced(saves: 400)
    let model = LibraryModel(api: phone.api, patience: .milliseconds(5))
    await model.reload()
    server.change(server.library()[60].id) { $0.title = "Renamed" }
    server.silent = true
    let first = Task { await model.loadMore() }
    try await until { model.items.count == 50 }
    server.silent = false
    await model.loadMore()
    await first.value
    #expect(model.items == Array(server.library().prefix(75)))
  }

  @Test func rowsTheServerNoLongerHasGoWhenItAnswers() async throws {
    let (server, phone) = try await synced(saves: 60)
    let model = LibraryModel(api: phone.api, patience: .milliseconds(5))
    await model.reload()
    for save in server.library()[40...] { server.delete(save.id) }
    server.silent = true
    let more = Task { await model.loadMore() }
    try await until { model.items.count == 50 }
    await model.loadMore()
    #expect(model.items.count == 60)
    server.silent = false
    await more.value
    #expect(model.items == server.library())
    #expect(!model.hasMore)
  }

  @Test func thePhonesRowsDoNotFollowTheServersLast() async throws {
    let (server, phone) = try await synced(saves: 400)
    let model = LibraryModel(api: phone.api, patience: .zero)
    await model.reload()
    for save in server.library()[25...] { server.delete(save.id) }
    await model.loadMore()
    try await Task.sleep(for: .milliseconds(100))
    #expect(model.items == server.library())
    #expect(!model.hasMore)
  }

  @Test func aRequestThatFailsLateLeavesTheServersRows() async throws {
    let (server, phone) = try await synced(saves: 60)
    let model = LibraryModel(api: phone.api, patience: .milliseconds(5))
    await model.reload()
    server.silent = true
    let late = Task { await model.loadMore() }
    try await until { model.items.count == 50 }
    let held = server.waiting
    server.waiting = []
    server.silent = false
    server.change(server.library()[30].id) { $0.title = "Renamed" }
    await model.reload()
    server.off = true
    held.forEach { $0() }
    await late.value
    #expect(model.items == Array(server.library().prefix(50)))
  }

  @Test func aServerThatAnswersInTimeIsTheOnlySource() async throws {
    let (server, phone) = try await synced(saves: 60)
    let model = LibraryModel(api: phone.api, patience: .seconds(60))
    await model.reload()
    server.change(server.library()[30].id) { $0.title = "Renamed" }
    var shown: [Int] = []
    server.onAnswer = { _ in shown.append(model.items.count) }
    await model.loadMore()
    #expect(shown == [25])
    #expect(model.items == Array(server.library().prefix(50)))
  }

  @Test func onceTheServerIsKnownToBeAwayTheNextRowsDoNotWait() async throws {
    let (server, phone) = try await synced(saves: 60)
    let model = LibraryModel(api: phone.api, patience: .seconds(60))
    await model.reload()
    server.off = true
    await model.reload()
    #expect(phone.api.isOffline)
    server.off = false
    server.silent = true
    let more = Task { await model.loadMore() }
    try await until { model.items.count == 50 }
    #expect(model.items == Array(server.library().prefix(50)))
    server.silent = false
    await more.value
  }

  @Test func anOlderPageOfAFilterDoesNotReplaceTheLibrarysRows() async throws {
    let (server, phone) = try await synced(saves: 60)
    let earlier = LibraryModel(filter: .source("web"), api: phone.api)
    await earlier.reload()
    await earlier.loadMore()
    server.change(server.library()[30].id) { $0.title = "Renamed" }
    #expect(await phone.sync())
    let model = LibraryModel(filter: .source("web"), api: phone.api)
    await model.reload()
    server.off = true
    await model.loadMore()
    #expect(model.items == Array(server.library().prefix(50)))
  }

  @Test func withoutTheLibrarysFileTheNextRowsWaitForTheServer() async throws {
    let (server, phone) = try await synced(saves: 60)
    phone.saves.write(Data("[".utf8), SavedResponses.libraryKey, user: phone.user)
    let model = LibraryModel(api: phone.api, patience: .zero)
    await model.reload()
    server.silent = true
    let more = Task { await model.loadMore() }
    try await until { !server.waiting.isEmpty }
    try await Task.sleep(for: .milliseconds(50))
    #expect(model.items.count == 25)
    #expect(model.isLoadingMore)
    server.silent = false
    await more.value
    #expect(model.items == Array(server.library().prefix(50)))

    server.off = true
    let filtered = LibraryModel(filter: .source("web"), api: phone.api)
    await filtered.reload()
    #expect(filtered.items.isEmpty)
    #expect(filtered.error != nil)
  }

  @Test func aPageOfTheFilterBeforeIsNotAddedToTheNewOne() async throws {
    let (server, phone) = try await synced(saves: 60)
    let model = LibraryModel(api: phone.api)
    await model.reload()
    server.onAnswer = { if $0.contains("before=") { model.filter = .source("web") } }
    await model.loadMore()
    #expect(model.items == Array(server.library().prefix(25)))
  }

  @Test func aFilterDoesNotWaitForTheNextRowsOfTheOneBefore() async throws {
    let (server, phone) = try await mixed(saves: 240)
    let model = LibraryModel(api: phone.api, patience: .milliseconds(5))
    await model.reload()
    server.silent = true
    let before = Task { await model.loadMore() }
    try await until { model.items.count == 50 }
    let opening = Task { await model.setFilter(.source("youtube")) }
    try await until { model.filter == .source("youtube") && model.loaded }
    let more = Task { await model.loadMore() }
    try await until { model.items.count == 50 }
    server.silent = false
    for task in [before, opening, more] { await task.value }
    #expect(model.items == Array(server.library().filter { $0.source == "youtube" }.prefix(50)))
  }

  @Test func aListOpenedAgainAsksForItsOwnNextRows() async throws {
    let (server, phone) = try await synced(saves: 60)
    let model = LibraryModel(api: phone.api, patience: .milliseconds(5))
    await model.reload()
    server.silent = true
    let before = Task { await model.loadMore() }
    try await until { model.items.count == 50 }
    let held = server.waiting
    server.waiting = []
    server.silent = false
    for _ in 0..<30 { server.save(at: server.newest + 1) }
    await model.setFilter(.source("web"))
    await model.setFilter(.all)
    server.silent = true
    let more = Task { await model.loadMore() }
    try await until { model.items.count == 50 }
    server.silent = false
    held.forEach { $0() }
    for task in [before, more] { await task.value }
    #expect(model.items == Array(server.library().prefix(model.items.count)))
  }

  @Test(arguments: [false, true])
  func theNextRowsStillComeWhenANewSavePushesOffTheRowTheyFollow(serverGoesAway: Bool) async throws {
    let (server, phone) = try await synced(saves: 60)
    let model = LibraryModel(api: phone.api, patience: .seconds(60))
    await model.reload()
    server.silent = true
    let more = Task { await model.loadMore() }
    try await until { !server.waiting.isEmpty }
    let held = server.waiting
    server.waiting = []
    server.silent = false
    server.save(at: server.newest + 60)
    await model.reload()
    #expect(model.items == Array(server.library().prefix(25)))
    server.off = serverGoesAway
    held.forEach { $0() }
    await more.value
    #expect(model.items == Array(server.library().prefix(50)))
  }

  @Test func aFilterThatEndsAtTheSameRowAsksForItsOwnNextRows() async throws {
    let (server, phone) = try await synced(saves: 60)
    let model = LibraryModel(api: phone.api, patience: .seconds(60))
    await model.reload()
    server.silent = true
    let before = Task { await model.loadMore() }
    try await until { !server.waiting.isEmpty }
    let opening = Task { await model.setFilter(.source("web")) }
    try await until { model.filter == .source("web") && model.loaded }
    #expect(!model.isLoadingMore)
    let more = Task { await model.loadMore() }
    try await until { model.isLoadingMore }
    server.silent = false
    for task in [before, opening, more] { await task.value }
    #expect(model.items == Array(server.library().prefix(50)))
  }

  @Test func aFilterOpenedWhileThePhonesRowsAreReadIsNotAskedForTheRowsOfTheOneBefore() async throws {
    let (server, phone) = try await mixed(saves: 240)
    let model = LibraryModel(api: phone.api, patience: .milliseconds(5))
    await model.reload()
    server.silent = true
    let first = Task { await model.loadMore() }
    try await until { model.items.count == 50 }
    let last = try #require(model.items.last)
    let second = Task.immediate { await model.loadMore() }
    let opening = Task.immediate { await model.setFilter(.source("youtube")) }
    try await until { model.loaded }
    server.silent = false
    for task in [first, second, opening] { await task.value }
    #expect(!server.asked.contains { $0.contains("before=\(last.id.lower)") })
    #expect(model.items == Array(server.library().filter { $0.source == "youtube" }.prefix(25)))
  }

  @Test func aListWithNewRulesDoesNotTakeTheNextRowsOfTheOldOnes() async throws {
    let (server, phone) = try await synced(saves: 60)
    let model = LibraryModel(filter: .list(UUID()), api: phone.api, patience: .zero)
    await model.reload()
    server.silent = true
    let before = Task { await model.loadMore() }
    try await until { !server.waiting.isEmpty }
    let held = server.waiting
    server.waiting = []
    server.silent = false
    await model.restart()
    held.forEach { $0() }
    await before.value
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

  @Test(arguments: 0..<12) func anyOrderOfScrollingLeavesTheServersRows(seed: UInt64) async throws {
    try await RandomLife(seed: seed).scrollTheLibrary(events: 40)
  }

  /// Every state, kind and source, with several saves in each moment.
  private func mixed(saves count: Int) async throws -> (FakeServer, Phone) {
    let server = FakeServer()
    for i in 0..<count {
      let id = server.save(at: Double(i / 7), status: ["ready", "processing", "failed", "pending"][i % 4])
      server.change(id) {
        $0.source = i % 3 == 0 ? "web" : "youtube"
        $0.kind = i % 5 == 0 ? nil : i % 2 == 0 ? "place" : "howto"
        $0.tags = i % 6 == 0 ? nil : i % 4 == 0 ? ["a", "caf\u{e9}"] : i % 4 == 1 ? ["cafe", "b", "caf\u{e9}"] : ["b", "cafe\u{301}"]
        $0.doneAt = i % 5 == 1 ? "2026-11-01T09:00:00Z" : nil
        $0.remindAt = i % 4 == 0 ? "2026-01-01T09:00:00Z" : i % 4 == 1 ? "2030-01-01T09:00:00.123456Z" : nil
      }
    }
    let phone = Phone(server)
    #expect(await phone.sync())
    return (server, phone)
  }

  private func scrollToTheEnd(_ model: LibraryModel) async throws {
    await model.reload()
    while model.hasMore {
      let count = model.items.count
      await model.loadMore()
      try #require(model.items.count > count || !model.hasMore)
    }
  }

  private func until(_ done: () -> Bool) async throws {
    let start = ContinuousClock.now
    while !done() {
      try #require(ContinuousClock.now - start < .seconds(5))
      try await Task.sleep(for: .milliseconds(1))
    }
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

  /// Every answer a screen kept, but not what the sync keeps.
  func forgetPages() {
    let kept = [SavedResponses.libraryKey, "offline-sync"].map { saves.file($0, user).lastPathComponent }
    let folder = saves.file(SavedResponses.libraryKey, user).deletingLastPathComponent()
    for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    where !kept.contains(file.lastPathComponent) {
      try? FileManager.default.removeItem(at: file)
    }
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

extension RandomLife {
  /// A person at the Library while its server answers, is silent or is away, and changes. After each event the screen
  /// has no row twice, out of order or of another filter, and none of the phone's is missing between two others.
  func scrollTheLibrary(events: Int) async throws {
    for i in 0..<120 {
      server.change(server.save(at: Double(i / 3))) { $0.source = i % 3 == 0 ? "web" : "youtube" }
    }
    #expect(await phone.sync())
    var synced = Set(server.ids)
    var latest = server.newest
    var failed = false
    let model = LibraryModel(api: phone.api, patience: .milliseconds(2))
    var running = [Task { await model.reload() }]
    for _ in 0..<events {
      var event = ""
      switch roll(0..<13) {
      case 0..<5:
        event = "more"
        running.append(Task { await model.loadMore() })
      case 5:
        event = "reload"
        running.append(Task { await model.reload() })
      case 6:
        event = "filter"
        let filter = [LibraryModel.Filter.all, .source("web"), .source("youtube")][roll(0..<3)]
        running.append(Task { await model.setFilter(filter) })
      case 7:
        event = "silent"
        server.silent = true
      case 8:
        event = "answers"
        server.silent = false
        server.off = false
      case 9:
        event = "off"
        server.off = true
        failed = true
      case 10:
        event = "deleted"
        server.delete(server.ids[roll(0..<server.count)])
      case 11:
        event = "saved"
        for _ in 0..<roll(1..<30) {
          latest += 1
          server.save(at: latest)
        }
      default:
        guard !server.silent, !server.off else { continue }
        event = "synced"
        for task in running { await task.value }
        // Saves the phone never heard of stay missing above its own rows when the request for them fails.
        if failed { await model.reload() }
        failed = false
        if await phone.sync() { synced = Set(server.ids) }
      }
      if roll(0..<2) == 0 { try await Task.sleep(for: .milliseconds(roll(1..<8))) }
      let rows = model.items
      try #require(zip(rows, rows.dropFirst()).allSatisfy { $0.isListedBefore($1) }, "\(event)")
      try #require(rows.allSatisfy(model.filter.picks!), "\(event)")
      if let first = rows.first, let last = rows.last {
        let shown = Set(rows.map(\.id))
        let missing = server.library().filter {
          synced.contains($0.id) && model.filter.picks!($0) && first.isListedBefore($0) && $0.isListedBefore(last)
            && !shown.contains($0.id)
        }
        try #require(missing.isEmpty, "\(event)")
      }
    }
    server.silent = false
    server.off = false
    for task in running { await task.value }
    #expect(!model.isLoadingMore)
    await model.reload()
    while model.hasMore { await model.loadMore() }
    #expect(model.items == server.library().filter(model.filter.picks!))
  }
}

/// The server's lists, saves and change feed, in memory.
private final class FakeServer {
  struct Save {
    let id: UUID
    let at: TimeInterval
    var status: String
    var title: String?
    var source = "web"
    var kind: String? = "other"
    var tags: [String]? = ["a", "b"]
    var doneAt: String?
    var remindAt: String?
    var keeps: [[String: String]] = []
    var changed: Int

    var row: [String: Any] {
      [
        "id": id.lower, "url": "https://example.com/\(id.lower)", "source": source, "status": status,
        "title": title ?? NSNull(), "summary": NSNull(), "thumbnail_url": NSNull(), "tags": tags ?? NSNull(),
        "error": NSNull(), "created_at": FakeServer.time(at), "kind": kind ?? NSNull(), "done_at": doneAt ?? NSNull(),
        "remind_at": remindAt ?? NSNull(),
      ]
    }
  }

  static var all: [String: FakeServer] = [:]

  let session: URLSession
  var asked: [String] = []
  var off = false
  /// Takes requests without answering them until it's false again.
  var silent = false {
    didSet {
      guard !silent else { return }
      waiting.forEach { $0() }
      waiting = []
    }
  }
  var waiting: [() -> Void] = []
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
      rows = rows.filter { save in
        (query["source"].map { $0 == save.source } ?? true) && (query["kind"].map { $0 == save.kind } ?? true)
          && (query["tag"].map { tag in save.tags?.contains { Array($0.utf8) == Array(tag.utf8) } == true } ?? true)
          && (query["reminder"].map { ($0 == "true") == (save.remindAt != nil) } ?? true)
      }[...]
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
    nonisolated(unsafe) let connection = self
    let waits = DispatchQueue.main.sync {
      MainActor.assumeIsolated {
        guard let server = FakeServer.all[name], server.silent else { return false }
        server.waiting.append { DispatchQueue.global().async { connection.startLoading() } }
        return true
      }
    }
    guard !waits else { return }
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
