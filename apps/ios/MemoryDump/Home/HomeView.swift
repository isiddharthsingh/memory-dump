import SwiftUI

@Observable
final class HomeModel {
  private(set) var week: Brief?
  private(set) var line: TodaysLine?
  private(set) var hiddenLine: UUID?
  private(set) var pool: [ItemSummary] = []
  private(set) var error: Error?
  private var howtos: [ItemSummary] = []
  private(set) var loaded = false {
    didSet { if loaded { Self.markShown() } }
  }
  private(set) var lineCheckedFor: String?
  private var loadGeneration = 0
  private var lineFetch = 0
  private var pendingHide: (id: UUID, task: Task<Void, Never>)?

  private static let poolSize = 200
  static let dayTurnsAtHour = 5

  var todaysLine: TodaysLine? {
    line.flatMap { $0.itemId == hiddenLine ? nil : $0 }
  }

  var howTo: ItemSummary? {
    Self.pickHowTo(howtos, isTodaysPick: TryOne.shared.isTodaysPick, isSetAside: TryOne.shared.isSetAside)
  }

  private static var shown = false

  private static func markShown() {
    guard !shown else { return }
    shown = true
    Signpost.event("Home shown")
  }

  func load() async {
    loadGeneration += 1
    let run = loadGeneration
    if !loaded {
      await read(from: .saved, run, reportsErrors: false)
      if run == loadGeneration, week != nil || line != nil || pool.count >= 2 || !howtos.isEmpty {
        loaded = true
      }
    }
    await read(from: .shared, run, reportsErrors: true)
    if run == loadGeneration, !Task.isCancelled { loaded = true }
  }

  private func read(from api: APIClient, _ run: Int, reportsErrors: Bool) async {
    async let w: Void = loadWeek(from: api, run)
    async let l: Void = loadLine(from: api)
    async let p: Void = loadPool(from: api, run, reportsErrors: reportsErrors)
    async let h: Void = loadHowtos(from: api, run)
    _ = await (w, l, p, h)
  }

  private func loadLine(from api: APIClient) async {
    lineFetch += 1
    let fetch = lineFetch
    let day = Self.lineDay()
    do {
      let today = try await api.todaysLine(day: day)
      guard fetch == lineFetch else { return }
      line = today
      lineCheckedFor = day
      api.forgetTodaysLine(day: Self.lineDay(.now.addingTimeInterval(-24 * 3600)))
    } catch APIError.http(404, _, _) {
      api.forgetTodaysLine(day: day)
      guard fetch == lineFetch else { return }
      line = nil
      lineCheckedFor = day
    } catch {
      guard fetch == lineFetch, line?.day != day else { return }
      line = nil
    }
  }

  func refreshLineIfNewDay() async {
    guard loaded, lineCheckedFor != Self.lineDay() else { return }
    await loadLine(from: .shared)
  }

  func hide(_ line: TodaysLine, failed: @escaping @MainActor (Error) -> Void) {
    if let earlier = pendingHide, earlier.id != line.itemId {
      earlier.task.cancel()
      Task { try? await APIClient.shared.hideLine(earlier.id) }
    }
    pendingHide?.task.cancel()
    hiddenLine = line.itemId
    let account = SessionStore.shared.current()?.user.id
    let task = Task { [weak self] in
      try? await Task.sleep(for: AppModel.undoWindow)
      guard !Task.isCancelled, let self, SessionStore.shared.current()?.user.id == account else { return }
      pendingHide = nil
      do {
        try await APIClient.shared.hideLine(line.itemId)
      } catch {
        guard hiddenLine == line.itemId else { return }
        hiddenLine = nil
        failed(error)
        return
      }
      APIClient.shared.forgetTodaysLine(day: line.day)
      await loadLine(from: .shared)
    }
    pendingHide = (line.itemId, task)
  }

  func undoHide() {
    pendingHide?.task.cancel()
    pendingHide = nil
    hiddenLine = nil
  }

  static func lineDay(_ now: Date = .now, timeZone: TimeZone = .current) -> String {
    let calendar = gregorian(timeZone)
    let early = calendar.component(.hour, from: now) < dayTurnsAtHour
    let day = early ? calendar.date(byAdding: .day, value: -1, to: now) ?? now : now
    let parts = calendar.dateComponents([.year, .month, .day], from: day)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  static func nextTurn(after now: Date = .now, timeZone: TimeZone = .current) -> Date {
    gregorian(timeZone).nextDate(
      after: now, matching: DateComponents(hour: dayTurnsAtHour, minute: 0, second: 0),
      matchingPolicy: .nextTime) ?? now.addingTimeInterval(24 * 3600)
  }

  private static func gregorian(_ timeZone: TimeZone) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    return calendar
  }

  private func loadWeek(from api: APIClient, _ run: Int) async {
    do {
      let brief = try await api.latestBrief()
      if run == loadGeneration { week = Self.recent(brief) }
    } catch APIError.http(404, _, _) {
      if run == loadGeneration { week = nil }
    } catch {
    }
  }

  private func loadPool(from api: APIClient, _ run: Int, reportsErrors: Bool) async {
    do {
      let p = try await api.listItems(limit: Self.poolSize, status: .ready)
      guard run == loadGeneration else { return }
      pool = p
      error = nil
    } catch {
      if reportsErrors, run == loadGeneration, !Task.isCancelled { self.error = error }
    }
  }

  private func loadHowtos(from api: APIClient, _ run: Int) async {
    guard let h = try? await TryOne.unfinishedHowtos(from: api), run == loadGeneration else { return }
    howtos = h
  }

  static func recent(_ brief: Brief?, now: Date = .now) -> Brief? {
    guard let brief, now.timeIntervalSince(brief.endsAt) < 7 * 24 * 3600 else { return nil }
    return brief
  }

  static func pickHowTo(
    _ howtos: [ItemSummary], isTodaysPick: (UUID) -> Bool, isSetAside: (UUID) -> Bool = { _ in false }
  ) -> ItemSummary? {
    howtos.first { isTodaysPick($0.id) } ?? howtos.filter { !isSetAside($0.id) }.min { $0.createdAt < $1.createdAt }
  }

  static func nearest(_ reminders: [ItemSummary], now: Date = .now, limit: Int) -> [ItemSummary] {
    let timed = reminders.compactMap { item in item.remindAt.map { (item: item, away: abs($0.timeIntervalSince(now))) } }
    return timed.sorted { $0.away < $1.away }.prefix(limit).map(\.item)
  }
}

struct HomeView: View {
  @Environment(AppModel.self) private var app
  @Environment(Router.self) private var router
  @Environment(\.scenePhase) private var scenePhase
  @State private var model = HomeModel()
  @State private var showSaveLink = false

  private static let maxReminders = 5

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        let date = Date.now.formatted(.dateTime.weekday(.wide).month(.wide).day())
        Text(APIClient.shared.isOffline ? "\(date) · \(Format.offline)" : date)
          .font(.footnote).foregroundStyle(Palette.ink2)
        if !app.queued.isEmpty {
          let needsConsent = app.session?.user.aiConsentAt == nil
          QueuedShares(shares: app.queued, sending: app.isSendingQueue, needsConsent: needsConsent) {
            if needsConsent { app.asksForConsent = true } else { app.sendQueue() }
          }
        }
        content
      }
      .frame(maxWidth: 640, alignment: .leading)
      .padding(.horizontal, 16)
      .padding(.bottom, 24)
      .frame(maxWidth: .infinity)
    }
    .background(Palette.ground)
    .navigationTitle("Home")
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("Save a link", systemImage: "plus") { showSaveLink = true }
      }
      ToolbarItem(placement: .topBarTrailing) { AccountButton() }
    }
    .task { await model.load() }
    .refreshable {
      async let a: Void = model.load()
      async let b: Void = Reminders.shared.sync()
      _ = await (a, b)
    }
    .onChange(of: app.libraryVersion) { Task { await model.load() } }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { Task { await model.refreshLineIfNewDay() } }
    }
    .task(id: model.lineCheckedFor) {
      try? await Task.sleep(for: .seconds(HomeModel.nextTurn().timeIntervalSinceNow))
      if !Task.isCancelled { await model.refreshLineIfNewDay() }
    }
    .sheet(isPresented: $showSaveLink) {
      SaveLinkSheet {
        app.bumpLibrary()
        app.show("Saved to your Library", ok: true)
      }
      .closesOnShow()
    }
  }

  @ViewBuilder private var content: some View {
    let reminders = HomeModel.nearest(Reminders.shared.items, limit: Self.maxReminders)
    if !model.loaded {
      ProgressView().frame(maxWidth: .infinity).padding(.top, 120)
    } else if let error = model.error, model.week == nil, model.todaysLine == nil, reminders.isEmpty,
      model.pool.isEmpty, model.howTo == nil
    {
      ErrorNotice(title: "Couldn’t load Home", detail: error.localizedDescription) {
        Task { await model.load() }
      }
      .padding(.top, 4)
    } else if model.week == nil, model.todaysLine == nil, reminders.isEmpty, model.pool.count < 2,
      model.howTo == nil
    {
      ContentUnavailableView(
        "Nothing to come back to yet", systemImage: "house",
        description: Text("Save a few links. Your week, reminders and saves worth a second look show up here."))
      .padding(.top, 60)
    } else {
      if let line = model.todaysLine {
        TodaysLineCard(line: line) {
          router.push(.item(line.itemId))
        } hide: {
          model.hide(line) { error in
            app.show("Couldn’t hide the line. \(error.localizedDescription)", ok: false)
          }
          app.show(
            "You won’t see this line again", ok: true, symbol: "eye.slash",
            action: .init(label: "Undo") { model.undoHide() })
        }
      }
      if let week = model.week { WeekCard(brief: week) { router.push(.week) } }
      if !reminders.isEmpty {
        HomeSection(title: "Reminders") {
          VStack(spacing: 0) {
            ForEach(reminders) { item in
              ReminderRow(item: item) { router.push(.item(item.id)) }
              if item.id != reminders.last?.id { Divider().overlay(Palette.hairline) }
            }
          }
          .background(Palette.card, in: .rect(cornerRadius: 20))
        }
      }
      Rediscover(pool: model.pool.filter { $0.id != model.todaysLine?.itemId })
      if let howTo = model.howTo {
        HomeSection(title: "Try one") {
          TryOneCard(item: howTo) { router.push(.item(howTo.id)) }
        }
      }
    }
  }
}

private struct HomeSection<Content: View>: View {
  let title: String
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(title)
        .font(.display(18, .heavy, relativeTo: .headline)).foregroundStyle(Palette.ink)
        .accessibilityAddTraits(.isHeader)
      content
    }
    .padding(.top, 4)
  }
}

private struct ReminderRow: View {
  let item: ItemSummary
  let open: () -> Void

  var body: some View {
    Button(action: open) {
      HStack(spacing: 12) {
        Image(systemName: "bell")
          .font(.callout.weight(.semibold))
          .foregroundStyle(Palette.accent)
          .frame(width: 36, height: 36)
          .background(Palette.accentSoft, in: .rect(cornerRadius: 10))
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(item.title ?? Format.domain(item.url))
            .font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink).lineLimit(1)
          if let at = item.remindAt {
            HStack(spacing: 6) {
              BadgeOnNeutral(source: item.source, url: item.url)
              Text(at > .now ? ReminderChoice.describe(at) : "Reminded \(Format.relativeTime(at))")
                .font(.footnote).foregroundStyle(Palette.ink2)
            }
          }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
  }
}

private struct TryOneCard: View {
  let item: ItemSummary
  let open: () -> Void

  var body: some View {
    let platform = item.platform
    Button(action: open) {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Text(item.title ?? Format.domain(item.url))
            .font(.cardTitle).foregroundStyle(platform == nil ? Palette.ink : .white).lineLimit(2)
            .multilineTextAlignment(.leading)
          Text(TryOne.shared.isTodaysPick(item.id) ? "Today’s how-to" : "A how-to you haven’t done yet")
            .font(.footnote).foregroundStyle(platform == nil ? Palette.ink2 : .white)
          SiteLine(platform: platform, text: Format.domain(item.url), font: .footnote)
        }
        Spacer(minLength: 0)
        Text("Start")
          .fixedSize()
          .font(.subheadline.weight(.bold))
          .foregroundStyle(platform == nil ? Palette.onInk : Palette.onPastel)
          .padding(.horizontal, 16)
          .frame(minHeight: 36)
          .background(platform == nil ? Palette.ink : .white, in: .capsule)
      }
      .padding(16)
      .saveCard(platform, cornerRadius: 20)
    }
    .buttonStyle(PressableCardStyle())
  }
}
