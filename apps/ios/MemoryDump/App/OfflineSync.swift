import Foundation

enum OfflineSync {
  struct Manifest: Codable, Equatable {
    var items: [UUID: ItemStatus] = [:]
    var wiki: [String: Int] = [:]
    var chats: [UUID: Date] = [:]
    /// From the versions that kept the library as pages. Empty once `library` is set, so that going back to one of
    /// them makes it download its pages again.
    var itemsUntil: String?
    var library: Library?
  }

  struct Library: Codable, Equatable {
    var until: String
    var shape: String
    var downloadedAt: Date

    /// A sync rewrites only the rows the server says changed. So the whole list is downloaded again when this version
    /// keeps other fields in a row, and once a week for whatever the server changed without saying so.
    var isCurrent: Bool { shape == ItemSummary.shape && abs(downloadedAt.timeIntervalSinceNow) < 7 * 24 * 60 * 60 }
  }

  private static let manifestKey = "offline-sync"
  private static var running: (user: UUID, task: Task<Bool, Never>)?

  /// True when it reached the server and walked everything; false when it was
  /// offline, failed partway or another run was already going.
  @discardableResult
  static func run(using api: APIClient = .shared) async -> Bool {
    guard running == nil, let user = api.store.current()?.user.id else { return false }
    let task = Task { await sync(api, user: user) }
    running = (user, task)
    defer { if running?.task == task { running = nil } }
    return await task.value
  }

  /// For signing out: the rest of a sync would mix with what the next one saves.
  static func stop() {
    running?.task.cancel()
    running = nil
  }

  private static func sync(_ api: APIClient, user: UUID) async -> Bool {
    let saves = api.saves
    var manifest =
      saves.read(manifestKey, user: user).flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
      ?? Manifest()
    var synced = false
    do {
      let deletedBefore = saves.deletedSaves(user: user)
      let changes = try await live(api) {
        try await api.itemChanges(since: manifest.library?.until ?? manifest.itemsUntil)
      }
      let deleted = Set(changes.deleted)
      saves.setDeletedSaves(saves.deletedSaves(user: user).union(deleted), user: user)
      var missed = false
      var downloadedAt = manifest.library?.downloadedAt ?? .now
      var library = await saves.library(user: user)
      let known = !changes.full && manifest.library?.isCurrent == true ? library : nil
      if known == nil || !changes.changed.isEmpty || !deleted.isEmpty {
        func keep(_ rows: [ItemSummary]) async throws {
          guard rows != library else { return }
          guard let data = await SavedResponses.encoded(rows), !Task.isCancelled,
            api.store.current()?.user.id == user, saves.write(data, SavedResponses.libraryKey, user: user)
          else { throw CocoaError(.fileWriteUnknown) }
          library = rows
        }
        let listed: [ItemSummary]
        if let known {
          listed = known.filter { !deleted.contains($0.id) }
        } else {
          let hadLibrary = library != nil
          listed = try await walkLibrary(api)
          downloadedAt = .now
          try await keep(listed)
          if !hadLibrary || manifest.library == nil {
            for id in Set(listed.map(\.id)).union(manifest.items.keys).union(deleted) {
              let query = ["before": id.lower, "limit": String(LibraryModel.pageSize)]
              saves.remove(APIClient.savedKey("/items", query), user: user)
              await Task.yield()
            }
          }
        }
        let named = Set(changes.changed).subtracting(deleted)
        // A list downloaded again can have saves the changes never named.
        let unnamed = known == nil ? listed.filter { manifest.items[$0.id] != $0.status }.map(\.id) : []
        var fresh: [ItemSummary] = []
        for id in unnamed + named.subtracting(unnamed) {
          let row = try await fetch(api) { try await api.itemRow(id) }
          manifest.items[id] = row?.status
          if let row { fresh.append(row) } else { missed = true }
        }
        let rows = listed.replacing(with: fresh)
        try await keep(rows)
        // After the library's file, so that a sync cut short before it leaves both as they were.
        let count = try await live(api) { try await api.libraryPage(limit: LibraryModel.pageSize).count }
        // The list still has the row of a save whose own answer failed. A count that differs means the changes left
        // a save out, as they do after the server's database is restored from a backup.
        if known != nil, missed || rows.count != count ?? rows.count {
          if let all = try? await walkLibrary(api) {
            downloadedAt = .now
            try await keep(all)
          } else {
            missed = true
          }
        }
        for id in deleted.union(manifest.items.keys).subtracting((library ?? []).map(\.id)) where !Task.isCancelled {
          saves.remove("/items/\(id.lower)", user: user)
          saves.remove("/items/\(id.lower)/related", user: user)
          manifest.items[id] = nil
          await AppModel.forgetDeleted(id)
        }
      }

      let pages = try await live(api) { try await api.wiki(limit: APIClient.wikiLimit) }
      let slugs = Set(pages.map(\.slug))
      for slug in manifest.wiki.keys where !slugs.contains(slug) {
        do {
          _ = try await live(api) { try await api.wikiPage(slug) }
        } catch APIError.http(404, _, _) {
          saves.remove("/wiki/\(slug)", user: user)
        } catch APIError.http {
        }
      }
      manifest.wiki = manifest.wiki.filter { slugs.contains($0.key) }
      for page in pages where manifest.wiki[page.slug] != page.version {
        manifest.wiki[page.slug] = try await fetch(api) { try await api.wikiPage(page.slug).version }
      }

      let chats = try await live(api) { try await api.chats() }
      let chatIds = Set(chats.map(\.id))
      for id in manifest.chats.keys where !chatIds.contains(id) {
        saves.remove("/chats/\(id.lower)", user: user)
      }
      manifest.chats = manifest.chats.filter { chatIds.contains($0.key) }
      for chat in chats where manifest.chats[chat.id] != chat.updatedAt {
        if saves.chatVersion(chat.id, user: user) == chat.version {
          manifest.chats[chat.id] = chat.updatedAt
          continue
        }
        manifest.chats[chat.id] = try await fetch(api) { try await api.chat(chat.id).updatedAt }
      }
      if !missed {
        manifest.library = Library(until: changes.until, shape: ItemSummary.shape, downloadedAt: downloadedAt)
        manifest.itemsUntil = nil
      }
      saves.setDeletedSaves(saves.deletedSaves(user: user).subtracting(deletedBefore.union(deleted)), user: user)
      synced = true
    } catch {
    }
    guard !Task.isCancelled, api.store.current()?.user.id == user,
      let data = try? JSONEncoder().encode(manifest)
    else { return false }
    saves.write(data, manifestKey, user: user)
    return synced
  }

  private static func walkLibrary(_ api: APIClient) async throws -> [ItemSummary] {
    try await APIClient.everyPage(limit: LibraryModel.maxPage) { before in
      try await live(api) { try await api.listItems(limit: LibraryModel.maxPage, before: before, saves: false) }
    }
  }

  private static func live<T>(_ api: APIClient, _ work: () async throws -> T) async throws -> T {
    let value = try await work()
    if api.isOffline { throw URLError(.cannotConnectToHost) }
    guard !Task.isCancelled, api.store.current()?.user.id == running?.user else { throw APIError.signedOut }
    return value
  }

  private static func fetch<T>(_ api: APIClient, _ work: () async throws -> T) async throws -> T? {
    do {
      return try await live(api, work)
    } catch let error where error.isUnreachable {
      throw error
    } catch APIError.http {
      return nil
    } catch is DecodingError {
      return nil
    }
  }
}
