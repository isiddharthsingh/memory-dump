import Network
import SwiftUI
import UserNotifications

@Observable
final class AppModel {
  struct Toast: Equatable {
    struct Action {
      let label: String
      let run: () -> Void
    }

    let message: String
    let ok: Bool
    var symbol: String? = nil
    var action: Action? = nil
    let id = UUID()

    static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
  }

  private(set) var session: Session?
  var toast: Toast?
  var reminderTarget: ReminderTarget?
  var updateNotice: String?
  let router = Router()
  private(set) var libraryVersion = 0
  private(set) var queued: [QueuedShare] = []
  private(set) var isSendingQueue = false
  var asksForConsent = false
  private var askedForConsent = false

  private let store = SessionStore.shared
  private var profileSaves = 0
  private var toastTask: Task<Void, Never>?
  private var queueTask: Task<Void, Never>?
  private var isActive = false
  private let network = NWPathMonitor()

  init() {
    session = store.current()
    store.onSignedOut = { [weak self] in
      Self.forgetSavedCopies(queue: false)
      self?.session = nil
      self?.stopSendingQueue()
    }
    APIClient.shared.onUpdateRequired = { [weak self] message in
      Haptics.error()
      self?.updateNotice = message
    }
    network.pathUpdateHandler = Self.onConnected { [weak self] in
      Task { @MainActor in self?.sendQueue() }
    }
    network.start(queue: .global(qos: .utility))
  }

  /// Built outside the main actor: NWPathMonitor calls it on its own queue.
  private nonisolated static func onConnected(_ action: @escaping @Sendable () -> Void)
    -> @Sendable (NWPath) -> Void
  {
    { path in if path.status == .satisfied { action() } }
  }

  func signIn(email: String, password: String) async throws {
    finishSignIn(try await AuthAPI.signIn(email: email, password: password))
  }

  func signUp(email: String, password: String, name: String, phone: String?) async throws {
    finishSignIn(try await AuthAPI.signUp(email: email, password: password, name: name, phone: phone))
  }

  func signOut() async {
    if session != nil {
      if let token = UserDefaults.standard.string(forKey: Self.pushTokenKey) {
        try? await APIClient.shared.unregisterDevice(token: token)
      }
      try? await APIClient.shared.signOut()
    }
    stopSendingQueue()
    store.clear()
    Self.forgetSavedCopies(queue: true)
    queued = []
    session = nil
  }

  func deleteAccount() async throws {
    try await APIClient.shared.deleteAccount()
    stopSendingQueue()
    store.clear()
    Self.forgetSavedCopies(queue: true)
    queued = []
    session = nil
  }

  func refreshProfile() async {
    let saves = profileSaves
    guard let user = try? await APIClient.shared.profile(), saves == profileSaves else { return }
    await keep(user)
    askForConsentIfNeeded()
  }

  func updateProfile(name: String?, phone: String?) async throws {
    let user = try await APIClient.shared.updateProfile(name: name, phone: phone)
    profileSaves += 1
    await keep(user)
  }

  func setAIConsent(_ consent: Bool) async throws {
    let user = try await APIClient.shared.setAIConsent(consent)
    profileSaves += 1
    if !consent { askedForConsent = true }
    await keep(user)
  }

  private func keep(_ user: User) async {
    let waited = session?.user.aiConsentAt == nil
    if let updated = await store.setUser(user) { session = updated }
    if waited, session?.user.aiConsentAt != nil {
      sendQueue()
      Task { await registerForPush() }
    }
  }

  private func askForConsentIfNeeded() {
    guard session != nil, session?.user.aiConsentAt == nil, !askedForConsent else { return }
    askedForConsent = true
    asksForConsent = true
  }

  private func finishSignIn(_ session: Session) {
    Haptics.success()
    store.save(session)
    self.session = session
    ShareQueue.keepOnly(session.user.id)
    sendQueue()
    askedForConsent = false
    asksForConsent = false
    if session.user.aiConsentAt != nil { Task { await registerForPush() } }
    askForConsentIfNeeded()
    Task { await OfflineSync.run() }
  }

  /// Nothing from an account stays on the phone after it signs out. Its
  /// unsent shares go too when the person signs out or deletes the account
  /// (`queue`); when the session just ended (refused, or the account deleted
  /// elsewhere) they wait for the next sign-in, as the share extension says.
  private static func forgetSavedCopies(queue: Bool) {
    SavedResponses.shared.clear()
    ImageCache.clear()
    APIClient.forgetExports()
    PlaceLocator.forget()
    LocalAlerts.removeAll()
    Reminders.shared.clear()
    TryOne.shared.forget()
    WeekAlert.forget()
    Task { await NearbyAlerts.shared.forget() }
    // A session that ended on its own may end while the extension is copying.
    ShareQueue.clearInbox(keepingRecent: !queue)
    if queue { ShareQueue.clear() }
  }

  func becameActive() async {
    isActive = true
    APIClient.shared.checkBuildAgain()
    if session != nil {
      session = store.current()
      // Or ended it, when the server refused its refresh there.
      if session == nil { Self.forgetSavedCopies(queue: false) }
    }
    guard session != nil else { return }
    Task { await refreshProfile() }
    sendQueue()
    libraryVersion += 1
    Task { await scheduleAlerts() }
    await OfflineSync.run()
  }

  func scheduleAlerts() async {
    await Reminders.shared.sync()
    await TryOne.shared.schedule()
    await WeekAlert.schedule()
    await NearbyAlerts.shared.refresh()
  }

  static func forgetDeleted(_ id: UUID) async {
    APIClient.shared.forgetLatestBrief()
    await Reminders.shared.forget(id)
    await TryOne.shared.forget(item: id)
  }

  func bumpLibrary() {
    libraryVersion += 1
  }

  func remind(_ target: ReminderTarget) {
    reminderTarget = target
  }

  func setReminder(_ target: ReminderTarget, at date: Date?) async {
    var allowed = true
    if date != nil { allowed = await LocalAlerts.authorize() }
    do {
      try await Reminders.shared.set(target.id, at: date)
      libraryVersion += 1
      let previous = target.remindAt
      let undo = Toast.Action(label: "Undo") { [weak self] in
        Task {
          _ = try? await Reminders.shared.set(target.id, at: previous)
          self?.libraryVersion += 1
        }
      }
      if let date {
        guard allowed else {
          show("Reminder saved. Turn on notifications for Memory Dump in Settings to get it.", ok: false)
          return
        }
        var when = ReminderChoice.describe(date).replacingOccurrences(of: " at ", with: ", ")
        if when.hasPrefix("Today") || when.hasPrefix("Tomorrow") { when = when.prefix(1).lowercased() + when.dropFirst() }
        show("I’ll remind you \(when)", ok: true, symbol: "bell.fill", action: undo)
      } else {
        show("Reminder cleared", ok: true, symbol: "bell.slash", action: undo)
      }
    } catch {
      show(error.localizedDescription, ok: false)
    }
  }

  func handleNotification(identifier: String, item: UUID?, at: Date?, action: String) async {
    guard session != nil, let kind = LocalAlerts.kind(of: identifier) else { return }
    let tapped = action == UNNotificationDefaultActionIdentifier
    if tapped {
      if kind == .week { router.show(.week) } else if let item { router.show(.item(item)) }
    }
    // A reminder's buttons act only while it is still the save's reminder: one
    // that rang Monday doesn't clear or move the Friday one set since.
    var current = false
    if kind == .reminder, let item {
      await Reminders.shared.sync()
      current = Reminders.isCurrent(at, Reminders.shared.time(of: item))
    }
    switch (kind, LocalAlerts.Action(rawValue: action)) {
    case (.week, _):
      break
    case (_, _) where tapped:
      // Opened from its reminder: it has done its job.
      guard current, let item else { return }
      _ = try? await Reminders.shared.set(item, at: nil)
      libraryVersion += 1
    case (.reminder, .remindTomorrow?):
      guard current, let item,
        let tomorrow = ReminderChoice.presets().first(where: { $0.label == "Tomorrow morning" })
      else { return }
      _ = try? await Reminders.shared.set(item, at: tomorrow.date)
    case (_, .done?):
      guard let item else { return }
      _ = try? await APIClient.shared.setDone(item, true)
      if current { _ = try? await Reminders.shared.set(item, at: nil) }
      // The coming days' nudges may name it again; plan them without it.
      if kind == .tryOne { await TryOne.shared.schedule() }
      libraryVersion += 1
    case (.tryOne, .snooze?):
      if let item { await TryOne.shared.snooze(item) }
    case (.tryOne, .skip?):
      if let item { await TryOne.shared.skip(item) }
    default:
      break
    }
  }

  func wentToBackground() {
    isActive = false
    if !isSendingQueue { stopSendingQueue() }
  }

  // MARK: Share queue

  func sendQueue() {
    queued = ShareQueue.pending()
    guard isActive, session?.user.aiConsentAt != nil, !queued.isEmpty, !isSendingQueue else { return }
    queueTask?.cancel()
    queueTask = Task {
      var pause = 5
      while true {
        isSendingQueue = true
        let result = await ShareQueue.flush()
        guard !Task.isCancelled else { return }
        isSendingQueue = false
        queued = ShareQueue.pending()
        if result.sent > 0 {
          libraryVersion += 1
          show("Sent \(Format.plural(result.sent, "queued share")).", ok: true)
        }
        if result.refused > 0 {
          show("\(Format.plural(result.refused, "share")) couldn’t be sent and were removed.", ok: false)
        }
        if queued.isEmpty || session?.user.aiConsentAt == nil || !isActive
          || APIClient.shared.updateRequired != nil
        {
          return
        }
        let retryAfter = ShareQueue.notBefore?.timeIntervalSinceNow ?? 0
        try? await Task.sleep(for: .seconds(max(Double(pause), retryAfter)))
        guard !Task.isCancelled else { return }
        pause = min(pause * 2, 30)
      }
    }
  }

  func discardQueue() {
    stopSendingQueue()
    ShareQueue.clear()
    queued = []
  }

  private func stopSendingQueue() {
    queueTask?.cancel()
    queueTask = nil
    isSendingQueue = false
  }

  private static let pushTokenKey = "push-token"

  func registerForPush() async {
    let center = UNUserNotificationCenter.current()
    let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    if granted { UIApplication.shared.registerForRemoteNotifications() }
  }

  func didReceivePushToken(_ token: Data) {
    let hex = token.map { String(format: "%02x", $0) }.joined()
    UserDefaults.standard.set(hex, forKey: Self.pushTokenKey)
    guard session != nil else { return }
    #if DEBUG
      let env = "sandbox"
    #else
      let env = "production"
    #endif
    Task { try? await APIClient.shared.registerDevice(token: hex, apnsEnv: env) }
  }

  func show(_ message: String, ok: Bool, symbol: String? = nil, action: Toast.Action? = nil) {
    ok ? Haptics.success() : Haptics.error()
    toast = Toast(message: message, ok: ok, symbol: symbol, action: action)
    toastTask?.cancel()
    toastTask = Task {
      try? await Task.sleep(for: .seconds(action == nil ? 4 : 6))
      if !Task.isCancelled { toast = nil }
    }
  }
}
