import Foundation

enum OfflineSync {
  struct Manifest: Codable, Equatable {
    var items: [UUID: ItemStatus] = [:]
    var wiki: [String: Int] = [:]
    var chats: [UUID: Date] = [:]
    var itemsUntil: String?
  }

  private static let manifestKey = "offline-sync"
  private static var isRunning = false

  /// True when it reached the server and walked everything; false when it was
  /// offline, failed partway or another run was already going.
  @discardableResult
  static func run(using api: APIClient = .shared) async -> Bool {
    guard !isRunning, let user = SessionStore.shared.current()?.user.id else { return false }
    isRunning = true
    defer { isRunning = false }
    let saves = SavedResponses.shared
    var manifest =
      saves.read(manifestKey, user: user).flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
      ?? Manifest()
    var synced = false
    do {
      let changes = try await live(api) { try await api.itemChanges(since: manifest.itemsUntil) }
      var missed = false
      func save(_ id: UUID) async throws {
        manifest.items[id] = try await fetch(api) { try await api.item(id).status }
        if manifest.items[id] == nil { missed = true }
      }
      func forget(_ id: UUID) {
        saves.remove("/items/\(id.lower)", user: user)
        saves.remove("/items/\(id.lower)/related", user: user)
        manifest.items[id] = nil
      }
      if changes.full {
        let items = try await walkLibrary(api)
        let ids = Set(items.map(\.id))
        for id in manifest.items.keys where !ids.contains(id) {
          forget(id)
          await AppModel.forgetDeleted(id)
        }
        for item in items where manifest.items[item.id] != item.status { try await save(item.id) }
      } else {
        for id in changes.deleted {
          forget(id)
          await AppModel.forgetDeleted(id)
        }
        for id in changes.changed where !changes.deleted.contains(id) { try await save(id) }
        if !changes.changed.isEmpty || !changes.deleted.isEmpty { _ = try await walkLibrary(api) }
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
    guard SessionStore.shared.current()?.user.id == user,
      let data = try? JSONEncoder().encode(manifest)
    else { return false }
    saves.write(data, manifestKey, user: user)
    return synced
  }

  private static func walkLibrary(_ api: APIClient) async throws -> [ItemSummary] {
    try await APIClient.everyPage(limit: LibraryModel.pageSize) { before in
      try await live(api) { try await api.listItems(limit: LibraryModel.pageSize, before: before) }
    }
  }

  private static func live<T>(_ api: APIClient, _ work: () async throws -> T) async throws -> T {
    let value = try await work()
    if api.isOffline { throw URLError(.cannotConnectToHost) }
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
