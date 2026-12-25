import SwiftUI

@Observable
final class LibraryModel {
  enum Filter: Hashable {
    case all
    case source(String)
    case tag(String)
    case kind(String)
    case reminders
    case list(UUID)
  }

  struct DateSection: Identifiable {
    let title: String
    let items: [ItemSummary]
    var id: String { title }
  }

  struct FilterOption: Identifiable, Hashable {
    let filter: Filter
    let label: String
    var count: Int? = nil
    var symbol: String? = nil
    var source: String? = nil
    var swatch: Swatch? = nil
    var id: Filter { filter }
  }

  enum FilterGroup: CaseIterable {
    case lists, show, from, kind, topics

    var title: String {
      switch self {
      case .lists: "Your lists"
      case .show: "Show"
      case .from: "From"
      case .kind: "Kind"
      case .topics: "Topics"
      }
    }
  }

  static let pageSize = 25
  static let maxPage = 200
  private static let poolSize = 200
  private static let maxTopics = 30
  private static let sourceOrder = ["web", "youtube", "twitter", "instagram", "reddit", "pdf", "image"]

  private(set) var items: [ItemSummary] = []
  private(set) var hasMore = false
  private(set) var total: Int?
  private(set) var loaded = false {
    didSet { if loaded { Self.markShown() } }
  }
  private(set) var isLoadingMore = false
  private(set) var error: Error?
  private(set) var tags: [TagCount] = []
  private(set) var pool: [ItemSummary] = []

  private(set) var searchQuery = ""
  private(set) var hits: [SearchHit] = []
  private(set) var isSearching = false
  private(set) var searchError: Error?

  var retryError: String?

  var filter: Filter = .all
  private(set) var lists: [SmartList] = []

  private let api: APIClient
  private var loadedExtras = false

  init(
    filter: Filter = .all, tags: [TagCount] = [], pool: [ItemSummary] = [], api: APIClient = .shared
  ) {
    self.filter = filter
    self.tags = tags
    self.pool = pool
    self.api = api
  }

  var searchActive: Bool { searchQuery.count >= 2 }

  var sections: [DateSection] {
    Self.grouped(items, by: \.createdAt).map { DateSection(title: $0.title, items: $0.values) }
  }

  var sources: [String] {
    let present = Set(pool.map(\.source))
    return Self.sourceOrder.filter(present.contains)
  }

  var kinds: [String] {
    let present = Set(pool.compactMap(\.kind))
    return Format.kinds.filter(present.contains)
  }

  var subtitle: String? {
    if APIClient.shared.isOffline { return Format.offline }
    guard filter == .all, !items.isEmpty else { return nil }
    let failed = items.filter { $0.status == .failed }.count
    var s = "\(Self.savedCount(loaded: items.count, hasMore: hasMore, total: total)) saved"
    if failed > 0 { s += " · \(failed) need\(failed == 1 ? "s" : "") attention" }
    return s
  }

  static func savedCount(loaded: Int, hasMore: Bool, total: Int?) -> String {
    if !hasMore || total == loaded { return "\(loaded)" }
    return Format.atLeast(max(total ?? 0, loaded))
  }

  private static var shown = false

  private static func markShown() {
    guard !shown else { return }
    shown = true
    Signpost.event("Library shown")
  }

  func appeared() async {
    if !loadedExtras {
      loadedExtras = true
      await showSaved(Self.pageSize)
      tags = (try? await APIClient.saved.tags()) ?? []
      pool = (try? await APIClient.saved.listItems(limit: Self.poolSize, status: .ready)) ?? []
      lists = (try? await APIClient.saved.lists()) ?? []
      await refreshAll()
    } else {
      async let r: Void = reload()
      async let l: Void = loadLists()
      _ = await (r, l)
    }
  }

  func refreshAll() async {
    async let t: Void = loadTags()
    async let p: Void = loadPool()
    async let r: Void = reload()
    async let l: Void = loadLists()
    _ = await (t, p, r, l)
  }

  private func loadLists() async {
    guard isChip else { return }
    if let l = try? await api.lists() { lists = l }
  }

  private var isChip: Bool {
    if case .list = filter { return false }
    return true
  }

  func options(_ group: FilterGroup) -> [FilterOption] {
    switch group {
    case .lists:
      return lists.map {
        FilterOption(
          filter: .list($0.id), label: $0.name, count: $0.count, symbol: "list.bullet",
          swatch: Swatch.topic($0.name.lowercased()))
      }
    case .show:
      let reminders = Reminders.shared.items.count
      guard reminders > 0 || filter == .reminders else { return [] }
      return [FilterOption(filter: .reminders, label: "Reminders", count: reminders, symbol: "bell")]
    case .from:
      guard sources.count > 1 else { return [] }
      return sources.map { FilterOption(filter: .source($0), label: ListWording.source($0), source: $0) }
    case .kind:
      return kinds.compactMap { k in
        Format.kind(k).map { FilterOption(filter: .kind(k), label: $0.plural, symbol: $0.symbol) }
      }
    case .topics:
      return tags.prefix(Self.maxTopics).map {
        FilterOption(filter: .tag($0.tag), label: Format.humanizeTag($0.tag), count: $0.count)
      }
    }
  }

  var rowOptions: [FilterOption] {
    var row = [FilterGroup.lists, .show, .from, .kind].flatMap(options)
    if case .tag(let tag) = filter {
      row.insert(FilterOption(filter: filter, label: Format.humanizeTag(tag), count: tags.first { $0.tag == tag }?.count), at: 0)
    }
    return row
  }

  func setFilter(_ f: Filter) async {
    Haptics.selection()
    filter = filter == f ? .all : f
    items = []
    loaded = false
    await reload()
  }

  func restart() async {
    items = []
    hasMore = false
    loaded = false
    await reload()
  }

  func reload() async {
    let count = min(max(Self.pageSize, items.count), Self.maxPage)
    let requested = filter
    await showSaved(count)
    do {
      let page = try await firstPage(limit: count)
      guard requested == filter else { return }
      // The sync refreshes only the first page's copy, so a longer one can be older than what's on screen.
      if api.isOffline, count > Self.pageSize { return }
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

  private func showSaved(_ count: Int) async {
    let requested = filter
    guard !loaded, let page = try? await firstPage(limit: count, from: .saved), requested == filter else { return }
    items = Self.dedupe(page.items)
    hasMore = page.items.count == count
    if requested == .all, let n = page.count { total = n }
    loaded = true
  }

  func loadMore() async {
    guard hasMore, !isLoadingMore, let last = items.last else { return }
    let requested = filter
    isLoadingMore = true
    defer { isLoadingMore = false }
    do {
      let page = try await fetch(limit: Self.pageSize, after: last)
      guard requested == filter, items.contains(where: { $0.id == last.id }) else { return }
      items = Self.dedupe(items + page)
      hasMore = page.count == Self.pageSize
    } catch where error.isUnknownCursor {
      await reload()
    } catch {
    }
  }

  func pollWhileBusy() async {
    while !Task.isCancelled {
      try? await Task.sleep(for: .seconds(3))
      if items.contains(where: \.status.isBusy) { await reload() }
    }
  }

  private func firstPage(limit: Int, from client: APIClient? = nil) async throws
    -> (items: [ItemSummary], count: Int?)
  {
    if filter == .all { return try await (client ?? api).libraryPage(limit: limit) }
    return (try await fetch(limit: limit, from: client), nil)
  }

  private func fetch(limit: Int, after last: ItemSummary? = nil, from client: APIClient? = nil) async throws
    -> [ItemSummary]
  {
    let api = client ?? api
    let before = last?.id
    return switch filter {
    case .all: try await api.libraryRows(limit: limit, after: last)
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
    if let p = try? await api.listItems(limit: Self.poolSize, status: .ready) { pool = p }
  }

  func retry(_ item: ItemSummary) async {
    do {
      _ = try await api.retryItem(item.id)
    } catch {
      Haptics.error()
      retryError = error.localizedDescription
    }
    await reload()
  }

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
      await refreshAll()
    } catch {
      Haptics.error()
    }
  }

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

  private static func dedupe(_ items: [ItemSummary]) -> [ItemSummary] {
    var seen = Set<UUID>()
    return items.filter { seen.insert($0.id).inserted }
  }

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
