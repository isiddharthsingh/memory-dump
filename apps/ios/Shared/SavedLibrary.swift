import Foundation

/// Every save's row, in the server's order, in one file that only OfflineSync writes. A screen keeps the
/// answers it got under their own names and reads on from here when the server is away.
extension SavedResponses {
  /// A sync rewrites only the rows that changed, so a new field in ItemSummary needs a new name here.
  static let libraryKey = "library-rows"

  func hasLibrary(user: UUID) -> Bool {
    FileManager.default.fileExists(atPath: file(Self.libraryKey, user).path(percentEncoded: false))
  }

  func library(user: UUID) async -> [ItemSummary]? {
    await Self.rows(in: file(Self.libraryKey, user))
  }

  /// By place in the order, not by id: the row a screen stopped at can be newer than the library or gone from it.
  func libraryPage(after last: ItemSummary, limit: Int, user: UUID) async -> [ItemSummary]? {
    await library(user: user).map { rows in Array(rows.drop { !last.isListedBefore($0) }.prefix(limit)) }
  }

  @concurrent nonisolated static func encoded(_ rows: [ItemSummary]) async -> Data? {
    try? JSONEncoder().encode(rows)
  }

  @concurrent private nonisolated static func rows(in file: URL) async -> [ItemSummary]? {
    guard let data = try? Data(contentsOf: file) else { return nil }
    guard let rows = try? JSONDecoder().decode([ItemSummary].self, from: data) else {
      // Without the file the next sync fetches it again, even when no save changed.
      try? FileManager.default.removeItem(at: file)
      return nil
    }
    return rows
  }

  /// The library as the last sync left it, from the copy it kept of each save.
  func libraryFromItems(_ ids: [UUID], user: UUID) async -> [ItemSummary]? {
    await Self.rows(ofItems: ids, in: directory(user))
  }

  @concurrent private nonisolated static func rows(ofItems ids: [UUID], in directory: URL) async -> [ItemSummary]? {
    let decoder = JSONDecoder.api
    var rows: [ItemSummary] = []
    for id in ids {
      guard let data = try? Data(contentsOf: directory.appending(path: name("/items/\(id.lower)"))),
        let row = try? decoder.decode(ItemSummary.self, from: data)
      else { return nil }
      rows.append(row)
    }
    return rows.sorted { $0.isListedBefore($1) }
  }

  /// Without the library's file, as in every version before it, each page is a file named by a hash of the row it
  /// followed.
  func removeLibraryPages(after ids: Set<UUID>, user: UUID) async {
    await Self.removePages(after: ids, in: directory(user))
  }

  @concurrent private nonisolated static func removePages(after ids: Set<UUID>, in directory: URL) async {
    for id in ids {
      for ext in ["json", "etag"] {
        let page = name("/items?before=\(id.lower)&limit=25", extension: ext)
        try? FileManager.default.removeItem(at: directory.appending(path: page))
      }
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
}
