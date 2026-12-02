import SwiftUI
import UserNotifications

/// The weekly "your week is ready" notification, scheduled by the phone.
/// The server writes the page on Sundays at 16:00 UTC, so the alert comes at
/// the first local time after that between 9 AM and 9 PM.
enum WeekAlert {
  private static let key = "week.alert"

  static var enabled: Bool {
    get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: key) }
  }

  /// Only for an account that gets pages: one written in the last two
  /// weeks. A week with too few saves (or no consent) gets none, so the
  /// alert promises nothing new, only a look back.
  static func schedule() async {
    guard enabled, SessionStore.shared.current() != nil, await LocalAlerts.allowed() else {
      await LocalAlerts.replace(.week, with: [])
      return
    }
    var latest = try? await APIClient.shared.latestBrief()
    if latest == nil { latest = try? await APIClient.saved.latestBrief() }
    guard let latest, Date.now.timeIntervalSince(latest.endsAt) < 14 * 24 * 3600 else {
      await LocalAlerts.replace(.week, with: [])
      return
    }
    let content = LocalAlerts.content(
      title: "Your week in Memory Dump", body: "Look back at what you saved this week.", item: nil)
    content.categoryIdentifier = LocalAlerts.Kind.week.rawValue
    let request = UNNotificationRequest(
      identifier: LocalAlerts.Kind.week.identifier("weekly"), content: content,
      trigger: UNCalendarNotificationTrigger(dateMatching: fireTime(), repeats: true))
    await LocalAlerts.replace(.week, with: [request])
  }

  /// Sunday 17:00 UTC in the phone's time zone, moved into 9 AM–9 PM: a
  /// weekday, hour and minute for a weekly trigger.
  static func fireTime(timeZone: TimeZone = .current, now: Date = .now) -> DateComponents {
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    var local = Calendar(identifier: .gregorian)
    local.timeZone = timeZone
    // The coming Sunday's, so the offset is the one in force now: a fixed
    // winter Sunday would put a summer alert an hour early, as the server
    // starts writing (16:00 UTC). Scheduled again each time the app opens.
    let written =
      utc.nextDate(
        after: now, matching: DateComponents(hour: 17, minute: 0, second: 0, weekday: 1),
        matchingPolicy: .nextTime) ?? now
    var fire = written
    let hour = local.component(.hour, from: written)
    if hour < 9 {
      fire = local.date(bySettingHour: 9, minute: 0, second: 0, of: written) ?? written
    } else if hour >= 21, let next = local.date(byAdding: .day, value: 1, to: written) {
      fire = local.date(bySettingHour: 9, minute: 0, second: 0, of: next) ?? written
    } else if local.component(.minute, from: written) > 0 {
      // On the hour after, not mid-hour.
      fire = local.nextDate(after: written, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? written
    }
    return local.dateComponents([.weekday, .hour, .minute], from: fire)
  }

  static func forget() {
    UserDefaults.standard.removeObject(forKey: key)
  }
}

/// The Library's card for the week's page, while it's new.
struct WeekCard: View {
  let brief: Brief
  let open: () -> Void

  var body: some View {
    Button(action: open) {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Text("Your week · \(WeekView.range(brief))")
            .font(.caption.weight(.bold)).foregroundStyle(Swatch.sky.ink)
          Text(WeekView.headline(brief))
            .font(.display(19, .bold)).foregroundStyle(Palette.onPastel)
        }
        Spacer(minLength: 0)
        Image(systemName: "chevron.right").font(.callout.weight(.bold)).foregroundStyle(Swatch.sky.ink)
      }
      .padding(EdgeInsets(top: 14, leading: 18, bottom: 14, trailing: 18))
      .background(Swatch.sky.fill, in: .rect(cornerRadius: 24))
    }
    .buttonStyle(PressableCardStyle())
    .accessibilityLabel("Your week: \(WeekView.headline(brief))")
  }
}

/// The Sunday page: the week's saves in a few themes that cite them, the
/// ones that said again what was already saved, and three worth trying.
struct WeekView: View {
  @Environment(Router.self) private var router
  @Environment(AppModel.self) private var app
  @State private var brief: Brief?
  @State private var missing = false
  @State private var showRepeats = false
  @State private var tried: Set<UUID> = []

  static func range(_ brief: Brief) -> String {
    let start = brief.startsAt.formatted(.dateTime.month(.abbreviated).day())
    let end = brief.endsAt.formatted(.dateTime.month(.abbreviated).day())
    return "\(start) – \(end)"
  }

  static func headline(_ brief: Brief) -> String {
    let themes = brief.themes.count
    return Format.plural(brief.saves, "save") + (themes > 0 ? ", " + Format.plural(themes, "theme") : "")
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        if let brief {
          page(brief)
        } else if missing {
          ContentUnavailableView(
            "No page yet", systemImage: "calendar",
            description: Text("Each Sunday, Memory Dump writes a short page about the week’s saves, once there are a few."))
          .padding(.top, 60)
        } else {
          ProgressView().frame(maxWidth: .infinity).padding(.top, 120)
        }
      }
      .padding(.horizontal, 16)
      .padding(.bottom, 24)
    }
    .background(Palette.ground)
    .navigationBarTitleDisplayMode(.inline)
    .task { await load() }
    .refreshable { await load() }
  }

  private func load() async {
    if brief == nil { brief = try? await APIClient.saved.latestBrief() }
    do {
      brief = try await APIClient.shared.latestBrief()
      missing = false
    } catch APIError.http(404, _, _) {
      brief = nil
      missing = true
    } catch {
      if brief == nil { missing = true }
    }
  }

  @ViewBuilder private func page(_ brief: Brief) -> some View {
    let order = LinkRewriter.citationOrder(brief.themes.map(\.text).joined(separator: "\n"), sourceIds: [])
    VStack(alignment: .leading, spacing: 4) {
      Eyebrow("Your week · \(Self.range(brief))")
      Text(Self.headline(brief)).font(.display(32, .heavy, relativeTo: .largeTitle)).foregroundStyle(Palette.ink)
    }
    .padding(.top, 8)
    // By position: nothing makes two themes' names differ.
    ForEach(Array(brief.themes.enumerated()), id: \.offset) { _, theme in
      VStack(alignment: .leading, spacing: 10) {
        let swatch = Swatch.topic(theme.name.lowercased())
        Pill(label: "\(theme.name) · \(Format.plural(theme.count, "save"))", fill: swatch.fill, ink: Palette.onPastel)
        MarkdownView(LinkRewriter.wiki(theme.text, title: "", order: order, titles: [:]), bodyFont: .serif(18), lineSpacing: 6)
      }
      .padding(18)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Palette.card, in: .rect(cornerRadius: 24))
    }
    let repeats = brief.repeats.compactMap(brief.item)
    if !repeats.isEmpty {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 12) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Said again").font(.subheadline.weight(.bold)).foregroundStyle(Swatch.butter.ink)
            Text("\(Format.plural(repeats.count, "save")) repeated things you’d already saved.")
              .font(.serif(17)).foregroundStyle(Palette.onPastel)
          }
          Spacer(minLength: 0)
          Button(showRepeats ? "Hide" : "See them") { withAnimation(.snappy) { showRepeats.toggle() } }
            .font(.subheadline.weight(.bold))
            .foregroundStyle(Swatch.butter.fill)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .background(Palette.onPastel, in: .capsule)
            .buttonStyle(.plain)
        }
        if showRepeats {
          ForEach(repeats) { row($0, action: nil) }
        }
      }
      .padding(16)
      .background(Swatch.butter.fill, in: .rect(cornerRadius: 24))
    }
    let worth = brief.tryItems.compactMap(brief.item)
    if !worth.isEmpty {
      Text("Worth trying this week").font(.display(20, .heavy, relativeTo: .title3)).foregroundStyle(Palette.ink)
        .padding(.top, 8)
      VStack(spacing: 0) {
        ForEach(worth) { item in
          row(item) {
            Task {
              if (try? await APIClient.shared.setDone(item.id, true)) != nil {
                Haptics.success()
                tried.insert(item.id)
                app.bumpLibrary()
              } else {
                Haptics.error()
              }
            }
          }
          if item.id != worth.last?.id { Divider().overlay(Palette.hairline) }
        }
      }
      .background(Palette.card, in: .rect(cornerRadius: 22))
    }
  }

  /// A save in the page: tap to open it; `action` adds its done button.
  private func row(_ item: ItemSummary, action: (() -> Void)?) -> some View {
    let done = item.isDone || tried.contains(item.id)
    return HStack(spacing: 12) {
      Button {
        router.push(.item(item.id))
      } label: {
        HStack(spacing: 12) {
          SourceThumb(source: item.source, url: item.url, thumbnailURL: item.thumbnailUrl, size: 44)
          Text(item.title ?? Format.domain(item.url))
            .font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
            .lineLimit(2).multilineTextAlignment(.leading)
          Spacer(minLength: 0)
        }
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      if let action {
        Button(action: action) {
          Label(Format.doneLabel(item.kind), systemImage: done ? "checkmark.circle.fill" : "circle")
            .font(.footnote.weight(.bold))
            .foregroundStyle(done ? Palette.onInk : Palette.ink)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(done ? Palette.ready : Palette.fill, in: .capsule)
        }
        .buttonStyle(.plain)
        .disabled(done)
      }
    }
    .padding(10)
  }
}
