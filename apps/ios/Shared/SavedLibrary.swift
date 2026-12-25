import Foundation

/// Every save's row, in the server's order, in one file that only OfflineSync writes. A screen keeps the
/// answers it got under their own names and reads on from here when the server is away.
extension SavedResponses {
  static let libraryKey = "library-rows"
  private static let deletedKey = "deleted-saves"

  func hasLibrary(user: UUID) -> Bool {
    FileManager.default.fileExists(atPath: file(Self.libraryKey, user).path(percentEncoded: false))
  }

  func library(user: UUID) async -> [ItemSummary]? {
    await Self.rows(in: file(Self.libraryKey, user))
  }

  @concurrent private nonisolated static func rows(in file: URL) async -> [ItemSummary]? {
    (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([ItemSummary].self, from: $0) }
  }

  @concurrent nonisolated static func encoded(_ rows: [ItemSummary]) async -> Data? {
    try? JSONEncoder().encode(rows)
  }

  /// By place in the order, not by id: the row a screen stopped at can be newer than the library or gone from it.
  func libraryPage(
    after last: ItemSummary?, limit: Int, user: UUID, where picks: @escaping @Sendable (ItemSummary) -> Bool = { _ in true }
  ) async -> [ItemSummary]? {
    await Self.page(
      of: file(Self.libraryKey, user), without: file(Self.deletedKey, user), limit: limit,
      where: { last?.isListedBefore($0) != false && picks($0) })
  }

  @concurrent private nonisolated static func page(
    of library: URL, without deleted: URL, limit: Int, where picks: @escaping @Sendable (ItemSummary) -> Bool
  ) async -> [ItemSummary]? {
    guard let rows = await rows(in: library) else { return nil }
    let deleted = (try? Data(contentsOf: deleted)).flatMap { try? JSONDecoder().decode(Set<UUID>.self, from: $0) } ?? []
    return Array(rows.lazy.filter { picks($0) && !deleted.contains($0.id) }.prefix(limit))
  }

  /// A saved page without the saves deleted since. The library fills it up again: a short page means the last one.
  func withoutDeleted(_ page: [ItemSummary], user: UUID) async -> [ItemSummary] {
    let deleted = deletedSaves(user: user)
    let left = page.filter { !deleted.contains($0.id) }
    guard left.count < page.count, let last = page.last,
      let more = await libraryPage(after: last, limit: page.count - left.count, user: user)
    else { return page }
    return left + more
  }

  /// Deleted on the server, but maybe still in the files here until the next sync ends. In a file of their own, so
  /// that a delete is one small write wherever the sync is.
  func deletedSaves(user: UUID) -> Set<UUID> {
    read(Self.deletedKey, user: user).flatMap { try? JSONDecoder().decode(Set<UUID>.self, from: $0) } ?? []
  }

  func setDeletedSaves(_ ids: Set<UUID>, user: UUID) {
    guard ids != deletedSaves(user: user) else { return }
    if !ids.isEmpty, let data = try? JSONEncoder().encode(ids) {
      write(data, Self.deletedKey, user: user)
    } else {
      remove(Self.deletedKey, user: user)
    }
  }
}

nonisolated extension [ItemSummary] {
  func replacing(with changed: [ItemSummary]) -> [ItemSummary] {
    let fresh = Dictionary(changed.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    return (filter { fresh[$0.id] == nil } + fresh.values).sorted { $0.isListedBefore($1) }
  }
}

nonisolated extension ItemSummary {
  func isListedBefore(_ other: ItemSummary) -> Bool {
    createdAt == other.createdAt ? id > other.id : createdAt > other.createdAt
  }

  /// The names and types of a row's fields.
  static let shape = shape(
    of: ItemSummary(
      id: UUID(), url: "", source: "", status: .ready, title: nil, summary: nil, thumbnailUrl: nil, tags: nil,
      error: nil, createdAt: .now))

  static func shape(of row: Any) -> String {
    Mirror(reflecting: row).children.map { "\($0.label ?? ""): \(type(of: $0.value))" }.joined(separator: ", ")
  }
}
