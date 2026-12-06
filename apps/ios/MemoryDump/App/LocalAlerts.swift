import Foundation
import UserNotifications

enum LocalAlerts {
  enum Kind: String, CaseIterable {
    case reminder = "remind"
    case tryOne = "tryone"
    case nearby = "nearby"
    case week = "week"

    func identifier(_ suffix: String) -> String { "\(rawValue).\(suffix)" }
  }

  enum Action: String {
    case remindTomorrow = "remind-tomorrow"
    case done = "done"
    case snooze = "snooze"
    case skip = "skip"
  }

  nonisolated static let itemKey = "item"

  static func kind(of identifier: String) -> Kind? {
    identifier.split(separator: ".", maxSplits: 1).first.flatMap { Kind(rawValue: String($0)) }
  }

  static func registerCategories() {
    let remind = UNNotificationCategory(
      identifier: Kind.reminder.rawValue,
      actions: [
        UNNotificationAction(identifier: Action.remindTomorrow.rawValue, title: "Remind me tomorrow"),
        UNNotificationAction(identifier: Action.done.rawValue, title: "Done"),
      ], intentIdentifiers: [])
    let tryOne = UNNotificationCategory(
      identifier: Kind.tryOne.rawValue,
      actions: [
        UNNotificationAction(identifier: Action.done.rawValue, title: "Tried it"),
        UNNotificationAction(identifier: Action.snooze.rawValue, title: "Tomorrow"),
        UNNotificationAction(identifier: Action.skip.rawValue, title: "Not for me", options: .destructive),
      ], intentIdentifiers: [])
    let nearby = UNNotificationCategory(
      identifier: Kind.nearby.rawValue,
      actions: [UNNotificationAction(identifier: Action.done.rawValue, title: "Been there")],
      intentIdentifiers: [])
    let week = UNNotificationCategory(identifier: Kind.week.rawValue, actions: [], intentIdentifiers: [])
    UNUserNotificationCenter.current().setNotificationCategories([remind, tryOne, nearby, week])
  }

  static func authorize() async -> Bool {
    let center = UNUserNotificationCenter.current()
    switch await center.notificationSettings().authorizationStatus {
    case .authorized, .provisional, .ephemeral: return true
    case .notDetermined: return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    default: return false
    }
  }

  static func allowed() async -> Bool {
    switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
    case .authorized, .provisional, .ephemeral: true
    default: false
    }
  }

  static func replace(_ kind: Kind, with requests: [UNNotificationRequest]) async {
    let center = UNUserNotificationCenter.current()
    let pending = await center.pendingNotificationRequests().map(\.identifier)
    center.removePendingNotificationRequests(withIdentifiers: pending.filter { Self.kind(of: $0) == kind })
    for request in requests { try? await center.add(request) }
  }

  static func request(_ kind: Kind, id: String, at date: Date, content: UNMutableNotificationContent)
    -> UNNotificationRequest
  {
    // To the second: a time past the minute would otherwise ring at the
    // minute's start, which for one set less than a minute ahead has gone.
    let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    content.categoryIdentifier = kind.rawValue
    return UNNotificationRequest(
      identifier: kind.identifier(id), content: content,
      trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
  }

  static func content(title: String, body: String, item: UUID?) -> UNMutableNotificationContent {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    if let item { content.userInfo = [itemKey: item.lower] }
    return content
  }

  static func remove(item id: UUID) async {
    let center = UNUserNotificationCenter.current()
    let about = { (content: UNNotificationContent) in content.userInfo[itemKey] as? String == id.lower }
    let pending = await center.pendingNotificationRequests().filter { about($0.content) }.map(\.identifier)
    center.removePendingNotificationRequests(withIdentifiers: pending)
    let shown = await center.deliveredNotifications().filter { about($0.request.content) }.map(\.request.identifier)
    center.removeDeliveredNotifications(withIdentifiers: shown)
  }

  static func removeAll() {
    let center = UNUserNotificationCenter.current()
    center.removeAllPendingNotificationRequests()
    center.removeAllDeliveredNotifications()
  }
}
