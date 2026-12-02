import SwiftUI
import UserNotifications

/// A time "Remind me" offers: tonight, tomorrow morning, the weekend, next
/// week. The person can also pick any day and time.
struct ReminderChoice: Identifiable, Hashable {
  let label: String
  let date: Date
  var id: String { label }

  /// The quick choices from `now`, soonest first. Tonight only before 7 PM;
  /// the weekend is the coming Saturday on a weekday, the next one at the
  /// weekend; next week is a Monday that isn't tomorrow.
  static func presets(now: Date = .now, calendar: Calendar = .current) -> [ReminderChoice] {
    func at(_ day: Date, _ hour: Int) -> Date {
      calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day) ?? day
    }
    let today = calendar.startOfDay(for: now)
    let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
    var choices: [ReminderChoice] = []
    if calendar.component(.hour, from: now) < 19 {
      choices.append(ReminderChoice(label: "Tonight", date: at(today, 20)))
    }
    choices.append(ReminderChoice(label: "Tomorrow morning", date: at(tomorrow, 9)))
    let weekday = calendar.component(.weekday, from: now)  // 1 is Sunday, 7 Saturday
    let weekend = weekday == 1 || weekday == 7
    if let saturday = next(weekday: 7, after: today, calendar: calendar) {
      choices.append(ReminderChoice(label: weekend ? "Next weekend" : "This weekend", date: at(saturday, 10)))
    }
    if var monday = next(weekday: 2, after: today, calendar: calendar) {
      if calendar.isDate(monday, inSameDayAs: tomorrow) {
        monday = calendar.date(byAdding: .day, value: 7, to: monday) ?? monday
      }
      choices.append(ReminderChoice(label: "Next week", date: at(monday, 9)))
    }
    return choices.sorted { $0.date < $1.date }
  }

  /// The first day after `day` that is that weekday.
  private static func next(weekday: Int, after day: Date, calendar: Calendar) -> Date? {
    calendar.nextDate(
      after: day, matching: DateComponents(weekday: weekday), matchingPolicy: .nextTime)
  }

  /// "Today at 8:00 PM", "Thursday at 9:00 AM", "Dec 14 at 9:00 AM".
  static func describe(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
    let time = date.formatted(date: .omitted, time: .shortened)
    if calendar.isDate(date, inSameDayAs: now) { return "Today at \(time)" }
    if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
      return "Tomorrow at \(time)"
    }
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    if days > 0 && days < 7 { return "\(date.formatted(.dateTime.weekday(.wide))) at \(time)" }
    return "\(date.formatted(.dateTime.month(.abbreviated).day())) at \(time)"
  }

  /// The card's tag: "Sat, 10 AM" within the week, "Dec 25, 9 AM" past it,
  /// or "Due" once it has passed.
  static func short(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
    if date <= now { return "Due" }
    // "10 AM" on a 12-hour clock; on a 24-hour one "10:00" stays whole, since
    // a bare "10" reads as nothing.
    let full = date.formatted(.dateTime.hour(.defaultDigits(amPM: .abbreviated)).minute())
    let twelveHour = full.range(of: #"[AaPp]\.?[Mm]"#, options: .regularExpression) != nil
    let hour = twelveHour ? full.replacingOccurrences(of: ":00", with: "") : full
    if calendar.isDate(date, inSameDayAs: now) { return "Today, \(hour)" }
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    if days >= 7 { return "\(date.formatted(.dateTime.month(.abbreviated).day())), \(hour)" }
    return "\(date.formatted(.dateTime.weekday(.abbreviated))), \(hour)"
  }
}

/// The saves the person asked to be reminded of, from the server, and the
/// local notifications that remind them: every device schedules its own from
/// the same list, so a reminder set on one rings on all of them.
@Observable
final class Reminders {
  static let shared = Reminders()

  /// Saves with a reminder, soonest first.
  private(set) var items: [ItemSummary] = []

  /// iOS keeps 64 pending notifications an app; the rest are other kinds'.
  private static let maxScheduled = 48

  /// The sync under way: each waits for the one before, so an answer read
  /// before a change (becoming active while a reminder is cleared) can't
  /// schedule after it and bring the cleared reminder back.
  private var syncing: Task<Void, Never>?
  /// Bumped at sign-out, so a sync under way then writes nothing.
  private var generation = 0

  /// The userInfo key holding the time a reminder was set for, so a tap on
  /// an old one doesn't clear or move a newer time.
  nonisolated static let atKey = "at"

  /// Fetches the list and schedules what's still ahead.
  func sync() async {
    let previous = syncing
    let next = Task {
      await previous?.value
      await fetchAndSchedule()
    }
    syncing = next
    await next.value
  }

  private func fetchAndSchedule() async {
    guard SessionStore.shared.current() != nil else { return }
    let started = generation
    guard
      let all = try? await APIClient.everyPage(limit: 200, { before in
        try await APIClient.shared.listItems(limit: 200, before: before, reminder: true)
      })
    else { return }
    // Signed out meanwhile: these are the last account's.
    guard started == generation else { return }
    items = all.sorted { ($0.remindAt ?? .distantFuture) < ($1.remindAt ?? .distantFuture) }
    await schedule(started)
  }

  /// Whether a reminder's notification, set for `scheduled`, is still the
  /// save's reminder, which is set for `now` (nil once cleared).
  nonisolated static func isCurrent(_ scheduled: Date?, _ now: Date?) -> Bool {
    guard let scheduled, let now else { return false }
    return abs(now.timeIntervalSince(scheduled)) < 1
  }

  /// The time the item's reminder is set for now, as last synced.
  func time(of id: UUID) -> Date? {
    items.first { $0.id == id }?.remindAt
  }

  /// A deleted save's reminder goes from the list and the phone at once.
  func forget(_ id: UUID) async {
    items.removeAll { $0.id == id }
    await LocalAlerts.remove(item: id)
  }

  /// Sets or clears the item's reminder, then schedules again.
  @discardableResult
  func set(_ id: UUID, at date: Date?) async throws -> ItemDetail {
    let item = try await APIClient.shared.setReminder(id, at: date)
    await sync()
    return item
  }

  func clear() {
    generation += 1
    items = []
  }

  private func schedule(_ started: Int) async {
    let now = Date.now
    let requests = items.compactMap { item -> UNNotificationRequest? in
      guard let at = item.remindAt, at > now else { return nil }
      let title = item.title ?? Format.domain(item.url)
      let saved = item.createdAt.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
      let content = LocalAlerts.content(
        title: title, body: "You asked to be reminded of this save from \(saved).", item: item.id)
      content.userInfo[Self.atKey] = at.timeIntervalSince1970
      content.threadIdentifier = LocalAlerts.Kind.reminder.rawValue
      return LocalAlerts.request(.reminder, id: item.id.lower, at: at, content: content)
    }
    guard started == generation else { return }
    await LocalAlerts.replace(.reminder, with: Array(requests.prefix(Self.maxScheduled)))
  }
}

/// What the reminder sheet is about.
struct ReminderTarget: Identifiable, Hashable {
  let id: UUID
  let title: String
  let source: String
  let url: String
  let thumbnailUrl: String?
  let remindAt: Date?

  init(_ item: ItemSummary) {
    id = item.id
    title = item.title ?? Format.domain(item.url)
    source = item.source
    url = item.url
    thumbnailUrl = item.thumbnailUrl
    remindAt = item.remindAt
  }

  init(_ item: ItemDetail) {
    id = item.id
    title = item.title ?? Format.domain(item.url)
    source = item.source
    url = item.url
    thumbnailUrl = item.thumbnailUrl
    remindAt = item.remindAt
  }
}

/// Pick when to be reminded of a save: a quick choice or any day and time.
struct ReminderSheet: View {
  let target: ReminderTarget
  /// Called with the chosen time, or nil to clear the reminder.
  let choose: (Date?) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var choices = ReminderChoice.presets()
  @State private var picked: String?
  @State private var custom = Date.now.addingTimeInterval(3600)
  @State private var picking = false

  private static let customID = "custom"

  private var chosen: Date? {
    if picked == Self.customID { return custom }
    return choices.first { $0.id == picked }?.date
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          header
          Eyebrow("When").padding(.horizontal, 16).padding(.top, 12)
          VStack(spacing: 0) {
            ForEach(choices) { choice in
              option(choice.label, ReminderChoice.describe(choice.date), id: choice.id)
              Divider().overlay(Palette.hairline)
            }
            option("Pick a date and time", picked == Self.customID ? ReminderChoice.describe(custom) : "Any day, any time", id: Self.customID)
            if picked == Self.customID {
              DatePicker("Remind me at", selection: $custom, in: Date.now.addingTimeInterval(60)..., displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.graphical)
                .tint(Palette.accent)
                .padding(.horizontal, 12)
            }
          }
          .background(Palette.card, in: .rect(cornerRadius: 24))
          Text("Your iPhone reminds you at that time, even when the app is closed. Tap the reminder to open this save.")
            .font(.footnote).foregroundStyle(Palette.ink3).padding(.horizontal, 16)
          if target.remindAt != nil {
            Button("Clear reminder", role: .destructive) {
              choose(nil)
              dismiss()
            }
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 44)
          }
        }
        .padding(16)
      }
      .background(Palette.ground)
      .safeAreaInset(edge: .bottom) {
        Button {
          if let chosen { choose(chosen) }
          dismiss()
        } label: {
          Label(buttonLabel, systemImage: "bell")
            .font(.body.weight(.semibold))
            .foregroundStyle(Palette.onInk)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(chosen == nil ? Palette.ink3 : Palette.ink, in: .capsule)
        }
        .buttonStyle(PressableCardStyle())
        .disabled(chosen == nil)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
      }
      .navigationTitle("Remind me")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
      }
    }
    .presentationDetents([.large])
    .onAppear {
      if let at = target.remindAt, at > .now {
        custom = at
        picked = Self.customID
      } else {
        picked = choices.first { $0.label.hasSuffix("weekend") }?.id ?? choices.first?.id
      }
    }
  }

  private var buttonLabel: String {
    guard let chosen else { return "Choose a time" }
    return "Remind me \(ReminderChoice.describe(chosen).replacingOccurrences(of: " at ", with: ", "))"
  }

  private var header: some View {
    HStack(spacing: 12) {
      SourceThumb(source: target.source, url: target.url, thumbnailURL: target.thumbnailUrl, size: 52)
      VStack(alignment: .leading, spacing: 3) {
        Text(target.title).font(.cardTitle).foregroundStyle(Palette.ink).lineLimit(2)
        if let at = target.remindAt {
          Label(at > .now ? ReminderChoice.describe(at) : "Reminded \(Format.relativeTime(at))", systemImage: "bell.fill")
            .font(.footnote.weight(.semibold)).foregroundStyle(Palette.accent)
        } else {
          Text(Format.domain(target.url)).font(.footnote).foregroundStyle(Palette.ink2)
        }
      }
      Spacer(minLength: 0)
    }
    .padding(12)
    .background(Palette.card, in: .rect(cornerRadius: 22))
  }

  private func option(_ label: String, _ detail: String, id: String) -> some View {
    Button {
      Haptics.selection()
      picked = id
    } label: {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text(label).font(.body).foregroundStyle(Palette.ink)
          Text(detail).font(.subheadline).foregroundStyle(Palette.ink2)
        }
        Spacer()
        if picked == id {
          Image(systemName: "checkmark").font(.body.weight(.bold)).foregroundStyle(Palette.accent)
        }
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 10)
      .frame(minHeight: 62)
      .background(picked == id ? Palette.accentSoft : .clear)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(picked == id ? .isSelected : [])
  }
}
