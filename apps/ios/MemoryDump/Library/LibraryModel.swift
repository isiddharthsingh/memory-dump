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

    /// The saves the server lists for it. Nil for a smart list, which the server matches by words.
    var picks: (@Sendable (ItemSummary) -> Bool)? {
      switch self {
      case .all: { _ in true }
      case .source(let source): { $0.source == source }
      // By bytes, as Postgres compares them: to Swift, é and e with an accent added are the same text.
      case .tag(let tag): { $0.tags?.contains { $0.utf8.elementsEqual(tag.utf8) } == true }
      case .kind(let kind): { $0.kind == kind }
      case .reminders: { $0.remindAt != nil }
      case .list: nil
      }
    }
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
  /// The row whose next rows are on their way, and the call that brings them.
  private var loading: (after: UUID, by: UUID)?
  /// The request for this list's next rows that the server hasn't answered.
  private var asking: UUID?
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
  private let saved: APIClient
  private let patience: Duration
  private var loadedExtras = false

  init(
    filter: Filter = .all, tags: [TagCount] = [], pool: [ItemSummary] = [], api: APIClient = .shared,
    patience: Duration = .milliseconds(500)
  ) {
    self.filter = filter
    self.tags = tags
    self.pool = pool
    self.api = api
    saved = APIClient(savedOnly: true, saves: api.saves, store: api.store)
    self.patience = patience
  }

  var searchActive: Bool { searchQuery.count >= 2 }

  var isLoadingMore: Bool { loading != nil && loading?.after == items.last?.id }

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
    if api.isOffline { return Format.offline }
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
      tags = (try? await saved.tags()) ?? []
      pool = (try? await saved.listItems(limit: Self.poolSize, status: .ready)) ?? []
      lists = (try? await saved.lists()) ?? []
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
    loading = nil
    asking = nil
    loaded = false
    await reload()
  }

  func restart() async {
    items = []
    loading = nil
    asking = nil
    hasMore = false
    loaded = false
    await reload()
  }

  func reload() async {
    let count = min(max(Self.pageSize, items.count), Self.maxPage)
    let requested = filter
    await showSaved(count)
    async let fromLibrary: Void = showLibrary(count)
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
      await fromLibrary
      guard requested == filter else { return }
      if items.isEmpty { self.error = error }
    }
    loaded = true
  }

  private func showSaved(_ count: Int) async {
    let requested = filter
    guard !loaded, let page = try? await firstPage(limit: count, from: saved), requested == filter else { return }
    items = Self.dedupe(page.items)
    hasMore = page.items.count == count
    if requested == .all, let n = page.count { total = n }
    loaded = true
  }

  /// For a filter that has no saved page of its own.
  private func showLibrary(_ count: Int) async {
    let requested = filter
    guard !loaded, let rows = await libraryRows(after: nil, limit: count), !rows.isEmpty, requested == filter, !loaded
    else { return }
    items = rows
    hasMore = rows.count == count
    loaded = true
  }

  private func libraryRows(after last: ItemSummary?, limit: Int) async -> [ItemSummary]? {
    guard let picks = filter.picks, let user = api.store.current()?.user.id else { return nil }
    return await api.saves.libraryPage(after: last, limit: limit, user: user, where: picks)
  }

  /// A server that takes longer than `patience` still gets to answer, in place of the phone's own rows.
  func loadMore() async {
    guard hasMore, !isLoadingMore, let last = items.last else { return }
    let request = UUID()
    loading = (last.id, request)
    defer { if loading?.by == request { loading = nil } }
    if asking != nil, await addFromLibrary(after: last), asking != nil { return }
    // Another list may have been opened while the phone's rows were read.
    guard loading?.by == request else { return }
    asking = request
    defer { if asking == request { asking = nil } }
    let filling = Task {
      if !api.isOffline { try await Task.sleep(for: patience) }
      if asking == request { _ = await addFromLibrary(after: last) }
    }
    defer { filling.cancel() }
    do {
      try await ask(after: last, as: request)
    } catch where error.isUnknownCursor {
      await reload()
    } catch {
      if asking == request { _ = await addFromLibrary(after: last) }
    }
  }

  private func addFromLibrary(after row: ItemSummary) async -> Bool {
    let requested = filter
    let last = place(of: row) ?? row
    guard let rows = await libraryRows(after: last, limit: Self.pageSize) else { return false }
    if !Task.isCancelled, requested == filter, items.last?.id == last.id { put(rows, after: last) }
    return true
  }

  /// Goes on for as long as the rows below are the phone's.
  private func ask(after first: ItemSummary, as request: UUID) async throws {
    let requested = filter
    var last = first
    while true {
      let page = try await fetch(limit: Self.pageSize, after: last)
      // Without the server this is an older copy.
      if api.isOffline, await addFromLibrary(after: last) { return }
      guard requested == filter, asking == request, let place = place(of: last) else { return }
      guard place.id == last.id else {
        last = place
        continue
      }
      put(page, after: last)
      guard page.count == Self.pageSize, let end = page.last, end.id != items.last?.id else { return }
      last = end
    }
  }

  /// The row itself, or the one above its place once it's deleted or new saves have pushed it off the list.
  private func place(of row: ItemSummary) -> ItemSummary? {
    items.last { !row.isListedBefore($0) }
  }

  /// The page takes the place of every row between `last` and its own end.
  private func put(_ page: [ItemSummary], after last: ItemSummary) {
    guard let i = items.firstIndex(where: { $0.id == last.id }) else { return }
    let end = page.count == Self.pageSize ? page.last : nil
    let below = end.map { end in items[(i + 1)...].filter { end.isListedBefore($0) } } ?? []
    items = Self.dedupe(items[...i] + page + below)
    hasMore = end != nil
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

  func setDone(_ item: ItemSummary, _ done: Bool) async throws {
    _ = try await api.setDone(item.id, done)
    Haptics.success()
    await reload()
  }

  func delete(_ item: ItemSummary) async throws {
    try await api.deleteItem(item.id)
    await AppModel.forgetDeleted(item.id)
    ImageCache.forget(item.thumbnailUrl)
    Haptics.success()
    items.removeAll { $0.id == item.id }
    pool.removeAll { $0.id == item.id }
    await refreshAll()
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
    var label = ""
    var midnight = Date.distantFuture
    var newest = Date.distantPast
    for value in values {
      let at = date(value)
      // A day's saves share a label, and working it out for each of them was nearly all of this function's time.
      if !(at >= midnight && at <= newest) {
        label = sectionLabel(at, now: now)
        midnight = Calendar.current.startOfDay(for: at)
        newest = at
        if buckets[label] == nil { order.append(label) }
      }
      buckets[label, default: []].append(value)
    }
    return order.map { ($0, buckets[$0]!) }
  }
}
