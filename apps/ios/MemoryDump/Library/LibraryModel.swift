import Foundation

/// The Library list: pages of items, filters, Rediscover's pool and search.
@Observable
final class LibraryModel {
  enum Filter: Hashable {
    case all
    case source(String)
    case tag(String)
    case kind(String)
    /// Saves with a reminder.
    case reminders
    /// A smart list's saves; its own screen, not a chip.
    case list(UUID)
  }

  struct DateSection: Identifiable {
    let title: String
    let items: [ItemSummary]
    var id: String { title }
  }

  static let pageSize = 25
  /// The most rows `GET /items` sends at once.
  private static let maxPage = 200
  private static let poolSize = 200
  private static let sourceOrder = ["web", "youtube", "twitter", "instagram", "reddit", "pdf", "image"]

  private(set) var items: [ItemSummary] = []
  private(set) var hasMore = false
  /// How many items the whole Library holds, as the server last said, for
  /// the subtitle once there's more than a page.
  private(set) var total: Int?
  private(set) var loaded = false
  private(set) var isLoadingMore = false
  private(set) var error: Error?
  private(set) var tags: [TagCount] = []
  private(set) var pool: [ItemSummary] = []

  private(set) var searchQuery = ""
  private(set) var hits: [SearchHit] = []
  private(set) var isSearching = false
  private(set) var searchError: Error?

  /// Why the server refused the last Retry (the month's spend limit is
  /// reached, say), for an alert.
  var retryError: String?

  var filter: Filter = .all
  /// The person's smart lists, for the row above the chips.
  private(set) var lists: [SmartList] = []
  /// The newest Sunday page, while it's from the last week.
  private(set) var week: Brief?

  private let api = APIClient.shared
  private var loadedExtras = false

  init(filter: Filter = .all) {
    self.filter = filter
  }

  var searchActive: Bool { searchQuery.count >= 2 }

  var sections: [DateSection] {
    Self.grouped(items, by: \.createdAt).map { DateSection(title: $0.title, items: $0.values) }
  }

  var sources: [String] {
    let present = Set(pool.map(\.source))
    return Self.sourceOrder.filter(present.contains)
  }

  /// The kinds some saved item has, in chip order.
  var kinds: [String] {
    let present = Set(pool.compactMap(\.kind))
    return Format.kinds.filter(present.contains)
  }

  var subtitle: String? {
    if APIClient.shared.isOffline { return Format.offline }
    guard filter == .all, !items.isEmpty else { return nil }
    let failed = items.filter(\.isFailed).count
    var s = "\(Self.savedCount(loaded: items.count, hasMore: hasMore, total: total)) saved"
    if failed > 0 { s += " · \(failed) need\(failed == 1 ? "s" : "") attention" }
    return s
  }

  /// The rows loaded when that's all of them, or the server's count says so
  /// (a page that was exactly full); otherwise a round step of that count, or
  /// of the rows loaded before the server has said.
  static func savedCount(loaded: Int, hasMore: Bool, total: Int?) -> String {
    if !hasMore || total == loaded { return "\(loaded)" }
    return Format.atLeast(max(total ?? 0, loaded))
  }

  // MARK: Loading

  /// Runs each time the Library appears. Tags and the pool load once.
  func appeared() async {
    if !loadedExtras {
      loadedExtras = true
      tags = (try? await APIClient.saved.tags()) ?? []
      pool = (try? await APIClient.saved.listItems(limit: Self.poolSize, status: "ready")) ?? []
      lists = (try? await APIClient.saved.lists()) ?? []
      week = Self.recent(try? await APIClient.saved.latestBrief())
      await refreshAll()
    } else {
      async let r: Void = reload()
      async let l: Void = loadListsAndWeek()
      _ = await (r, l)
    }
  }

  func refreshAll() async {
    async let t: Void = loadTags()
    async let p: Void = loadPool()
    async let r: Void = reload()
    async let l: Void = loadListsAndWeek()
    _ = await (t, p, r, l)
  }

  /// The lists and the Sunday page, on the Library's own screen only.
  private func loadListsAndWeek() async {
    guard isChip else { return }
    if let l = try? await api.lists() { lists = l }
    do {
      week = Self.recent(try await api.latestBrief())
    } catch APIError.http(404, _, _) {
      week = nil
    } catch {
    }
  }

  private var isChip: Bool {
    if case .list = filter { return false }
    return true
  }

  /// The page while it covers the last week; an older one isn't news.
  static func recent(_ brief: Brief?, now: Date = .now) -> Brief? {
    guard let brief, now.timeIntervalSince(brief.endsAt) < 7 * 24 * 3600 else { return nil }
    return brief
  }

  func setFilter(_ f: Filter) async {
    Haptics.selection()
    filter = filter == f ? .all : f
    items = []
    loaded = false
    await reload()
  }

  /// Loads from the top with nothing kept: the rules changed (a list was
  /// edited), so a row loaded under the old ones may not belong any more.
  func restart() async {
    items = []
    hasMore = false
    loaded = false
    await reload()
  }

  /// Reloads from the top, keeping as many rows as are loaded now. The server
  /// sends at most 200 a page, so rows loaded past that stay as they were.
  func reload() async {
    let count = min(max(Self.pageSize, items.count), Self.maxPage)
    let requested = filter
    // First load of this filter: last time's copy while the server is asked.
    if !loaded, let page = try? await firstPage(limit: count, from: .saved), requested == filter {
      items = Self.dedupe(page.items)
      hasMore = page.items.count == count
      if requested == .all, let n = page.count { total = n }
      loaded = true
    }
    do {
      let page = try await firstPage(limit: count)
      guard requested == filter else { return }
      var tail: [ItemSummary] = []
      if items.count > count, let last = page.items.last,
        let i = items.firstIndex(where: { $0.id == last.id })
      {
        tail = Array(items[(i + 1)...])
      }
      items = Self.dedupe(page.items + tail)
      hasMore = tail.isEmpty ? page.items.count == count : hasMore
      if requested == .all { total = page.count }
      error = nil
    } catch {
      if items.isEmpty { self.error = error }
    }
    loaded = true
  }

  /// The page after the last row, the same page OfflineSync saves for it.
  func loadMore() async {
    guard hasMore, !isLoadingMore, let last = items.last else { return }
    isLoadingMore = true
    defer { isLoadingMore = false }
    do {
      let page = try await fetch(limit: Self.pageSize, before: last.id)
      items = Self.dedupe(items + page)
      hasMore = page.count == Self.pageSize
    } catch where error.isUnknownCursor {
      // The last row was deleted (on another device, say): start again from the top.
      await reload()
    } catch {
    }
  }

  /// Keeps polling while something is still being saved or analyzed, so rows
  /// change from "Analyzing…" to ready with no pull to refresh.
  func pollWhileBusy() async {
    while !Task.isCancelled {
      try? await Task.sleep(for: .seconds(3))
      if items.contains(where: \.isBusy) { await reload() }
    }
  }

  /// The first page, and for the whole Library how many items there are
  /// (see `APIClient.libraryPage`; nil for a filtered list).
  private func firstPage(limit: Int, from api: APIClient = .shared) async throws
    -> (items: [ItemSummary], count: Int?)
  {
    if filter == .all { return try await api.libraryPage(limit: limit) }
    return (try await fetch(limit: limit, from: api), nil)
  }

  private func fetch(limit: Int, before: UUID? = nil, from api: APIClient = .shared) async throws
    -> [ItemSummary]
  {
    switch filter {
    case .all: try await api.listItems(limit: limit, before: before)
    case .source(let s): try await api.listItems(limit: limit, before: before, source: s)
    case .tag(let t): try await api.listItems(limit: limit, before: before, tag: t)
    case .kind(let k): try await api.listItems(limit: limit, before: before, kind: k)
    case .reminders: try await api.listItems(limit: limit, before: before, reminder: true)
    case .list(let id): try await api.listItems(limit: limit, before: before, list: id)
    }
  }

  private func loadTags() async {
    if let t = try? await api.tags() { tags = t }
  }

  private func loadPool() async {
    if let p = try? await api.listItems(limit: Self.poolSize, status: "ready") { pool = p }
  }

  // MARK: Actions

  func retry(_ item: ItemSummary) async {
    do {
      _ = try await api.retryItem(item.id)
    } catch {
      Haptics.error()
      retryError = error.localizedDescription
    }
    await reload()
  }

  /// Marks the item done or not done; the card shows it once the server has it.
  func setDone(_ item: ItemSummary, _ done: Bool) async {
    do {
      _ = try await api.setDone(item.id, done)
      Haptics.success()
      await reload()
    } catch {
      Haptics.error()
    }
  }

  func delete(_ item: ItemSummary) async {
    do {
      try await api.deleteItem(item.id)
      await AppModel.forgetDeleted(item.id)
      ImageCache.forget(item.thumbnailUrl)
      Haptics.success()
      items.removeAll { $0.id == item.id }
      pool.removeAll { $0.id == item.id }
      // Replaces the saved lists too, which still have it for offline use.
      await refreshAll()
    } catch {
      Haptics.error()
    }
  }

  // MARK: Search

  func search(_ raw: String) async {
    let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard q.count >= 2 else {
      searchQuery = ""
      hits = []
      isSearching = false
      searchError = nil
      return
    }
    try? await Task.sleep(for: .milliseconds(250))
    guard !Task.isCancelled else { return }
    searchQuery = q
    isSearching = true
    searchError = nil
    // Each keystroke cancels the previous search. URLSession reports that as
    // URLError(.cancelled), not CancellationError, so check the task instead,
    // and leave the state to the newer search.
    do {
      let result = try await api.search(q)
      guard !Task.isCancelled else { return }
      hits = Self.dedupe(result)
    } catch {
      guard !Task.isCancelled else { return }
      searchError = error
    }
    isSearching = false
  }

  // MARK: Helpers

  private static func dedupe(_ items: [ItemSummary]) -> [ItemSummary] {
    var seen = Set<UUID>()
    return items.filter { seen.insert($0.id).inserted }
  }

  /// One row per item or wiki page; the retriever can return several chunks of each.
  private static func dedupe(_ hits: [SearchHit]) -> [SearchHit] {
    var seen = Set<UUID>()
    return hits.filter { seen.insert($0.id).inserted }
  }

  static func sectionLabel(_ created: Date, now: Date) -> String {
    let days = Format.daysAgo(created, now: now)
    if days <= 0 { return "Today" }
    if days == 1 { return "Yesterday" }
    if days < 7 { return "This week" }
    let cal = Calendar.current
    if cal.isDate(created, equalTo: now, toGranularity: .month) { return "This month" }
    return created.formatted(.dateTime.month(.wide).year())
  }

  /// Buckets values under the `sectionLabel` of their date, keeping their order.
  static func grouped<T>(_ values: [T], by date: (T) -> Date, now: Date = .now) -> [(title: String, values: [T])] {
    var order: [String] = []
    var buckets: [String: [T]] = [:]
    for value in values {
      let label = sectionLabel(date(value), now: now)
      if buckets[label] == nil { order.append(label) }
      buckets[label, default: []].append(value)
    }
    return order.map { ($0, buckets[$0]!) }
  }
}
