import Foundation

enum OfflineSync {
  struct Manifest: Codable, Equatable {
    var items: [UUID: ItemStatus] = [:]
    var wiki: [String: Int] = [:]
    var chats: [UUID: Date] = [:]
    var itemsUntil: String?
    /// True once the library's file came from the server's list, not from the saves on the phone. Missing
    /// from a manifest older than that file.
    var libraryIsWhole: Bool?
  }

  private static let manifestKey = "offline-sync"
  private static var syncing: UUID?

  /// True when it reached the server and walked everything; false when it was
  /// offline, failed partway or another run was already going.
  @discardableResult
  static func run(using api: APIClient = .shared) async -> Bool {
    guard syncing == nil, let user = api.store.current()?.user.id else { return false }
    syncing = user
    defer { syncing = nil }
    let saves = api.saves
    var manifest =
      saves.read(manifestKey, user: user).flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
      ?? Manifest()
    var synced = false
    do {
      let changes = try await live(api) { try await api.itemChanges(since: manifest.itemsUntil) }
      var missed = false
      func forget(_ id: UUID) async {
        saves.remove("/items/\(id.lower)", user: user)
        saves.remove("/items/\(id.lower)/related", user: user)
        manifest.items[id] = nil
        await AppModel.forgetDeleted(id, using: api)
      }
      let hasLibrary = manifest.libraryIsWhole == true && saves.hasLibrary(user: user)
      if changes.full || !changes.changed.isEmpty || !changes.deleted.isEmpty || !hasLibrary {
        var library = await saves.library(user: user)
        let isWhole = hasLibrary && library != nil && !changes.full
        func keep(_ rows: [ItemSummary]) async throws {
          guard rows != library else { return }
          guard let data = await SavedResponses.encoded(rows), api.store.current()?.user.id == user,
            saves.write(data, SavedResponses.libraryKey, user: user)
          else { throw CocoaError(.fileWriteUnknown) }
          library = rows
        }
        // Only for an install from before the file. After that the flag is already set, so these rows would pass
        // for the server's list if this sync stopped before fetching it.
        if library == nil, manifest.libraryIsWhole != true, manifest.itemsUntil != nil,
          let rows = await saves.libraryFromItems(Array(manifest.items.keys), user: user)
        {
          try await keep(rows)
        }
        // Before the library's file: the Library opens on this page and reads on from that file, so an older
        // page over a newer file would hide the saves between them.
        let count = try await live(api) { try await api.libraryPage(limit: LibraryModel.pageSize).count }
        let deleted = Set(changes.deleted)
        if let rows = library { try await keep(rows.filter { !deleted.contains($0.id) }) }
        for id in deleted { await forget(id) }

        if !isWhole {
          let rows = try await walkLibrary(api)
          try await keep(rows)
          let known = Set(rows.map(\.id)).union(manifest.items.keys).union(changes.deleted)
          await saves.removeLibraryPages(after: known, user: user)
          manifest.libraryIsWhole = true
        }
        let listed = library ?? []
        var stale = changes.changed.filter { !deleted.contains($0) }
        if changes.full {
          let ids = Set(listed.map(\.id))
          for id in manifest.items.keys where !ids.contains(id) { await forget(id) }
          stale = listed.filter { manifest.items[$0.id] != $0.status }.map(\.id)
        }
        var fresh: [ItemSummary] = []
        for id in stale {
          let row = try await fetch(api) { try await api.itemRow(id) }
          manifest.items[id] = row?.status
          if let row { fresh.append(row) } else { missed = true }
        }
        var rows = listed.replacing(with: fresh)
        // The list still has the row of a save whose own answer failed. A count that differs means the changes left
        // a save out, as they do after the server's database is restored from a backup.
        if isWhole, missed || rows.count != count ?? rows.count, let all = try? await walkLibrary(api) { rows = all }
        try await keep(rows)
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
      if !missed { manifest.itemsUntil = changes.until }
      synced = true
    } catch {
    }
    guard api.store.current()?.user.id == user,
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
    guard api.store.current()?.user.id == syncing else { throw APIError.signedOut }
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
