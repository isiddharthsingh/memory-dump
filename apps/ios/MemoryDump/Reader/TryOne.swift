import SwiftUI
import UserNotifications

@Observable
final class TryOne {
  static let shared = TryOne()

  var enabled: Bool {
    didSet { defaults.set(enabled, forKey: Key.enabled) }
  }
  var minutes: Int {
    didSet { defaults.set(minutes, forKey: Key.minutes) }
  }
  private(set) var picks: [String: String] {
    didSet { defaults.set(picks, forKey: Key.picks) }
  }
  private var skipped: Set<String> {
    didSet { defaults.set(Array(skipped), forKey: Key.skipped) }
  }
  private var pinned: [String: String] {
    didSet { defaults.set(pinned, forKey: Key.pinned) }
  }
  private(set) var ticks: [String: [Int]] {
    didSet { defaults.set(ticks, forKey: Key.ticks) }
  }

  private let defaults = UserDefaults.standard

  private enum Key {
    static let enabled = "tryone.enabled"
    static let minutes = "tryone.minutes"
    static let picks = "tryone.picks"
    static let skipped = "tryone.skipped"
    static let pinned = "tryone.pinned"
    static let ticks = "tryone.ticks"
  }

  static let defaultMinutes = 19 * 60
  static let days = 7

  private init() {
    enabled = defaults.bool(forKey: Key.enabled)
    minutes = defaults.object(forKey: Key.minutes) as? Int ?? Self.defaultMinutes
    picks = defaults.dictionary(forKey: Key.picks) as? [String: String] ?? [:]
    skipped = Set(defaults.stringArray(forKey: Key.skipped) ?? [])
    pinned = defaults.dictionary(forKey: Key.pinned) as? [String: String] ?? [:]
    ticks = defaults.dictionary(forKey: Key.ticks) as? [String: [Int]] ?? [:]
  }

  var time: Date {
    get {
      Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: .now)
        ?? Calendar.current.startOfDay(for: .now).addingTimeInterval(TimeInterval(minutes * 60))
    }
    set {
      let parts = Calendar.current.dateComponents([.hour, .minute], from: newValue)
      minutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }
  }

  func isTodaysPick(_ id: UUID) -> Bool {
    enabled && picks[Self.dayKey(.now)] == id.lower
  }

  func isSetAside(_ id: UUID) -> Bool {
    skipped.contains(id.lower) || isPostponed(id)
  }

  private func isPostponed(_ id: UUID) -> Bool {
    let today = Self.dayKey(.now)
    return pinned.contains { $0.key > today && $0.value == id.lower }
  }

  static func unfinishedHowtos(from api: APIClient = .shared) async throws -> [ItemSummary] {
    try await APIClient.everyPage(limit: 200) { before in
      try await api.listItems(limit: 200, before: before, status: .ready, kind: "howto", done: false)
    }
  }

  private var signOuts = 0

  func schedule() async {
    guard enabled, SessionStore.shared.current() != nil else {
      await LocalAlerts.replace(.tryOne, with: [])
      return
    }
    let signOutsBefore = signOuts
    guard await LocalAlerts.allowed(),
      let howtos = try? await Self.unfinishedHowtos()
    else { return }
    guard signOuts == signOutsBefore, enabled else { return }
    let byID = Dictionary(howtos.map { ($0.id.lower, $0) }, uniquingKeysWith: { a, _ in a })
    let oldestFirst = howtos.sorted { $0.createdAt < $1.createdAt }.map(\.id.lower)
    let plan = Self.plan(
      oldestFirst, from: .now, minutes: minutes, skipped: skipped, pinned: pinned, kept: picks)
    picks = Dictionary(plan.map { (Self.dayKey($0.fire), $0.item) }, uniquingKeysWith: { a, _ in a })
    let today = Self.dayKey(.now)
    pinned = pinned.filter { $0.key >= today }
    let requests = plan.filter { $0.fire > .now }.compactMap { day -> UNNotificationRequest? in
      guard let item = byID[day.item] else { return nil }
      let title = item.title ?? Format.domain(item.url)
      let content = LocalAlerts.content(
        title: "Try today: \(title)", body: item.summary ?? "Open it to see the steps.", item: item.id)
      return LocalAlerts.request(.tryOne, id: Self.dayKey(day.fire), at: day.fire, content: content)
    }
    await LocalAlerts.replace(.tryOne, with: requests)
  }

  func snooze(_ id: UUID) async {
    let today = Self.dayKey(.now)
    if let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: .now) {
      pinned[Self.dayKey(tomorrow)] = id.lower
    }
    if picks[today] == id.lower { picks[today] = nil }
    await schedule()
  }

  func skip(_ id: UUID) async {
    skipped.insert(id.lower)
    let today = Self.dayKey(.now)
    if picks[today] == id.lower { picks[today] = nil }
    await schedule()
  }

  func ticked(_ id: UUID) -> Set<Int> { Set(ticks[id.lower] ?? []) }

  @discardableResult
  func toggle(step: Int, of id: UUID) -> Set<Int> {
    var set = ticked(id)
    if set.contains(step) { set.remove(step) } else { set.insert(step) }
    ticks[id.lower] = set.isEmpty ? nil : Array(set).sorted()
    return set
  }

  func forget(item id: UUID) async {
    ticks[id.lower] = nil
    skipped.remove(id.lower)
    pinned = pinned.filter { $0.value != id.lower }
    guard picks.values.contains(id.lower) else { return }
    picks = picks.filter { $0.value != id.lower }
    await schedule()
  }

  func forget() {
    signOuts += 1
    enabled = false
    minutes = Self.defaultMinutes
    picks = [:]
    skipped = []
    pinned = [:]
    ticks = [:]
  }

  struct Day: Equatable {
    let fire: Date
    let item: String
  }

  static func plan(
    _ oldestFirst: [String], from now: Date, minutes: Int, skipped: Set<String>,
    pinned: [String: String], kept: [String: String], days: Int = days, calendar: Calendar = .current
  ) -> [Day] {
    let eligible = oldestFirst.filter { !skipped.contains($0) }
    guard !eligible.isEmpty else { return [] }
    let today = calendar.startOfDay(for: now)
    let dayNumber = Int(today.timeIntervalSinceReferenceDate / 86_400)
    var out: [Day] = []
    for offset in 0..<days {
      guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
      // By the clock, not seconds since midnight, which are an hour off on
      // the days the clocks change.
      let fire =
        calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day)
        ?? day.addingTimeInterval(TimeInterval(minutes * 60))
      let key = dayKey(day, calendar: calendar)
      let later = Set(pinned.filter { $0.key > key }.values)
      let start = (dayNumber + offset) % eligible.count
      let rotation = (0..<eligible.count).lazy.map { eligible[(start + $0) % eligible.count] }
        .first { !later.contains($0) }
      let chosen = [pinned[key], kept[key]].compactMap { $0 }.first { eligible.contains($0) && !later.contains($0) }
      if let item = chosen ?? rotation { out.append(Day(fire: fire, item: item)) }
    }
    return out
  }

  static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
    let p = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", p.year ?? 0, p.month ?? 0, p.day ?? 0)
  }
}

struct TodaysTryBanner: View {
  let item: ItemDetail
  @Environment(\.dismiss) private var dismiss
  @State private var progress: KindProgress?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline) {
        Eyebrow("Today’s try", color: Swatch.butter.ink)
        Spacer()
        Text("Every day at \(TryOne.shared.time.formatted(date: .omitted, time: .shortened))")
          .font(.footnote.weight(.semibold)).foregroundStyle(Swatch.butter.ink)
      }
      if let progress, progress.total > 0 {
        Text("\(progress.done) of \(Format.plural(progress.total, "how-to")) tried")
          .font(.display(17, .bold)).foregroundStyle(Palette.onPastel)
        ProgressView(value: Double(progress.done), total: Double(progress.total))
          .tint(Palette.onPastel)
      }
      HStack(spacing: 10) {
        button("Tomorrow") { await TryOne.shared.snooze(item.id) }
        button("Not for me") { await TryOne.shared.skip(item.id) }
      }
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Swatch.butter.fill, in: .rect(cornerRadius: 22))
    .padding(.horizontal, 16)
    .padding(.top, 16)
    .task { progress = try? await APIClient.shared.progress(kind: "howto") }
  }

  private func button(_ label: String, action: @escaping () async -> Void) -> some View {
    Button {
      Haptics.tap()
      Task {
        await action()
        dismiss()
      }
    } label: {
      Text(label)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Palette.onPastel)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(Palette.onPastel.opacity(0.08), in: .capsule)
    }
    .buttonStyle(PressableCardStyle())
  }
}

struct StepsChecklist: View {
  let item: ItemDetail
  let steps: [String]
  let setDone: (Bool) -> Void
  @State private var ticked: Set<Int> = []

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Eyebrow(ticked.count == steps.count ? "All \(steps.count) steps done" : "Steps · \(ticked.count) of \(steps.count) done")
        .padding(.bottom, 6)
      ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
        Button {
          Haptics.selection()
          ticked = TryOne.shared.toggle(step: i, of: item.id)
          if ticked.count == steps.count, !item.isDone { setDone(true) }
        } label: {
          HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: ticked.contains(i) ? "checkmark.circle.fill" : "circle")
              .font(.title3)
              .foregroundStyle(ticked.contains(i) ? Palette.ready : Palette.hairlineStrong)
            Text(step)
              .foregroundStyle(ticked.contains(i) ? Palette.ink3 : Palette.inkReading)
              .multilineTextAlignment(.leading)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .font(.body)
          .padding(.vertical, 9)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(ticked.contains(i) ? .isSelected : [])
        .accessibilityHint(ticked.contains(i) ? "Ticked" : "Tick this step")
        if i < steps.count - 1 { Divider().overlay(Palette.hairline) }
      }
    }
    .onAppear { ticked = TryOne.shared.ticked(item.id) }
  }
}
