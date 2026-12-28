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

  static let undoWindow = Duration.seconds(6)

  private(set) var session: Session?
  var toast: Toast?
  var reminderTarget: ReminderTarget?
  var updateNotice: String?
  let router = Router()
  private(set) var libraryVersion = 0
  private(set) var queued: [QueuedShare] = []
  private(set) var isSendingQueue = false
  var asksForConsent = false
  /// From a sign-in until the icon has opened over Home.
  var isArriving = false
  private var askedForConsent = false

  private let store = SessionStore.shared
  private var profileSaves = 0
  private var toastTask: Task<Void, Never>?
  private var queueTask: Task<Void, Never>?
  private var isActive = false
  private var foreground = ForegroundWork()
  private let network = NWPathMonitor()

  init() {
    session = store.current()
    store.onSignedOut = { [weak self] in
      Self.forgetSavedCopies(droppingUnsentShares: false)
      self?.session = nil
      self?.foreground.forgetRuns()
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
    UserDefaults.standard.removeObject(forKey: Self.registeredPushKey)
    store.clear()
    Self.forgetSavedCopies(droppingUnsentShares: true)
    foreground.forgetRuns()
    queued = []
    session = nil
  }

  func deleteAccount() async throws {
    try await APIClient.shared.deleteAccount()
    stopSendingQueue()
    store.clear()
    Self.forgetSavedCopies(droppingUnsentShares: true)
    foreground.forgetRuns()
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
    router.reset()
    self.session = session
    isArriving = true
    ShareQueue.keepOnly(session.user.id)
    sendQueue()
    askedForConsent = false
    asksForConsent = false
    if session.user.aiConsentAt != nil { Task { await registerForPush() } }
    askForConsentIfNeeded()
    Task { await scheduleAlerts() }
    Task { await OfflineSync.run() }
  }

  private static func forgetSavedCopies(droppingUnsentShares: Bool) {
    OfflineSync.stop()
    SavedResponses.shared.clear()
    ImageCache.clear()
    APIClient.forgetExports()
    PlaceLocator.forget()
    LocalAlerts.removeAll()
    Reminders.shared.clear()
    TryOne.shared.forget()
    WeekAlert.forget()
    Task { await NearbyAlerts.shared.forget() }
    ShareQueue.clearInbox(keepingRecent: !droppingUnsentShares)
    if droppingUnsentShares { ShareQueue.clear() }
  }

  func becameActive() async {
    isActive = true
    APIClient.shared.checkBuildAgain()
    let arrival = foreground.arrive()
    // On .launch too: a location event can start the app in the background
    // hours before it opens, and the share extension may have signed out since.
    if arrival != .resume, session != nil {
      session = store.reload()
      if session == nil { Self.forgetSavedCopies(droppingUnsentShares: false) }
    }
    guard session != nil else { return }
    sendQueue()
    guard arrival != .resume else { return }
    Task { await refreshProfile() }
    if arrival == .back { libraryVersion += 1 }
    if foreground.start(.alerts) {
      Task {
        await scheduleAlerts()
        foreground.finish(.alerts)
      }
    }
    guard foreground.start(.sync) else { return }
    foreground.finish(.sync, done: await OfflineSync.run())
  }

  func scheduleAlerts() async {
    await Reminders.shared.sync()
    await TryOne.shared.schedule()
    await WeekAlert.schedule()
    await NearbyAlerts.shared.refresh()
  }

  static func forgetDeleted(_ id: UUID) async {
    APIClient.shared.forgetLatestBrief()
    APIClient.shared.forgetTodaysLine(day: HomeModel.lineDay())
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
        self?.attempt {
          try await Reminders.shared.set(target.id, at: previous)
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
    var isStillTheReminder = false
    if kind == .reminder, let item {
      await Reminders.shared.sync()
      isStillTheReminder = Reminders.isCurrent(at, Reminders.shared.time(of: item))
    }
    switch (kind, LocalAlerts.Action(rawValue: action)) {
    case (.week, _):
      break
    case (_, _) where tapped:
      guard isStillTheReminder, let item else { return }
      _ = try? await Reminders.shared.set(item, at: nil)
      libraryVersion += 1
    case (.reminder, .remindTomorrow?):
      guard isStillTheReminder, let item,
        let tomorrow = ReminderChoice.presets().first(where: { $0.label == "Tomorrow morning" })
      else { return }
      _ = try? await Reminders.shared.set(item, at: tomorrow.date)
    case (_, .done?):
      guard let item else { return }
      let isDone = (try? await APIClient.shared.setDone(item, true)) != nil
      if isDone, isStillTheReminder { _ = try? await Reminders.shared.set(item, at: nil) }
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
    foreground.leave()
    if !isSendingQueue { stopSendingQueue() }
  }

  private static let firstQueueRetry: Double = 5
  private static let longestQueueRetry: Double = 30

  private var canSendQueue: Bool {
    isActive && session?.user.aiConsentAt != nil && !queued.isEmpty && APIClient.shared.updateRequired == nil
  }

  func sendQueue() {
    queued = ShareQueue.pending()
    guard canSendQueue, !isSendingQueue else { return }
    queueTask?.cancel()
    queueTask = Task {
      var pause = Self.firstQueueRetry
      while !Task.isCancelled {
        isSendingQueue = true
        let result = await ShareQueue.flush()
        guard !Task.isCancelled else { return }
        isSendingQueue = false
        queued = ShareQueue.pending()
        if result.sent > 0 {
          libraryVersion += 1
          show("Sent \(Format.plural(result.sent, "queued share")).", ok: true)
        }
        if let first = result.refused.first {
          let label = QueuedShares.label(first.share)
          show(
            result.refused.count == 1
              ? "\(label) couldn’t be sent and was removed. \(first.error.localizedDescription)"
              : "\(result.refused.count) shares couldn’t be sent and were removed.", ok: false)
        }
        guard canSendQueue else { return }
        let retryAfter = ShareQueue.notBefore?.timeIntervalSinceNow ?? 0
        try? await Task.sleep(for: .seconds(max(pause, retryAfter)))
        pause = min(pause * 2, Self.longestQueueRetry)
      }
    }
  }

  enum LinkSave: Equatable {
    case saved
    case queued(reason: String)
  }

  func queueThenSend(
    _ url: URL, send: (QueuedShare) async -> ShareQueue.Outcome = { await ShareQueue.send($0) }
  ) async throws -> LinkSave {
    try Task.checkCancellation()
    guard let entry = try? ShareQueue.enqueueLink(url, note: nil, title: nil) else {
      return try await sendWithoutQueueing(url)
    }
    var reason = "It sends as soon as Memory Dump can take it."
    if !APIClient.shared.isOffline, !ShareQueue.isHeldBack {
      let outcome = await send(entry)
      if case .waiting = outcome, Task.isCancelled { ShareQueue.remove(entry) }
      queued = ShareQueue.pending()
      switch outcome {
      case .sent: return .saved
      case .refused(let error): throw error
      case .waiting(let error):
        try Task.checkCancellation()
        switch error {
        case APIError.signedOut: reason = "Sign in to Memory Dump and it sends."
        case APIError.updateRequired: reason = error.localizedDescription
        default: break
        }
      }
    }
    sendQueue()
    return .queued(reason: reason)
  }

  private func sendWithoutQueueing(_ url: URL) async throws -> LinkSave {
    _ = try await APIClient.shared.ingest(url, note: nil)
    return .saved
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
  private static let registeredPushKey = "push-registered"
  /// The server drops a device it can't deliver to, and a restored database
  /// loses it, so a registration is sent again once it's this old.
  private static let pushRegistrationLifetime: TimeInterval = 24 * 60 * 60

  func registerForPush() async {
    let center = UNUserNotificationCenter.current()
    let asking = await center.notificationSettings().authorizationStatus == .notDetermined
    let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    guard granted else { return }
    UIApplication.shared.registerForRemoteNotifications()
    // Closing the prompt is only a resume, so alerts scheduled while it was up wait otherwise.
    if asking { await scheduleAlerts() }
  }

  func didReceivePushToken(_ token: Data) {
    let hex = token.map { String(format: "%02x", $0) }.joined()
    UserDefaults.standard.set(hex, forKey: Self.pushTokenKey)
    guard let user = session?.user.id else { return }
    #if DEBUG
      let env = "sandbox"
    #else
      let env = "production"
    #endif
    let registration = "\(user.lower) \(env) \(hex)"
    let last = UserDefaults.standard.dictionary(forKey: Self.registeredPushKey)
    if last?["id"] as? String == registration, let at = last?["at"] as? Date,
      Date.now.timeIntervalSince(at) < Self.pushRegistrationLifetime
    {
      return
    }
    Task {
      guard (try? await APIClient.shared.registerDevice(token: hex, apnsEnv: env)) != nil,
        session?.user.id == user
      else { return }
      UserDefaults.standard.set(["id": registration, "at": Date.now], forKey: Self.registeredPushKey)
    }
  }

  func attempt(_ change: @escaping () async throws -> Void) {
    Task {
      do { try await change() } catch { show(error.localizedDescription, ok: false) }
    }
  }

  func show(_ message: String, ok: Bool, symbol: String? = nil, action: Toast.Action? = nil) {
    ok ? Haptics.success() : Haptics.error()
    toast = Toast(message: message, ok: ok, symbol: symbol, action: action)
    toastTask?.cancel()
    toastTask = Task {
      try? await Task.sleep(for: action == nil ? .seconds(4) : Self.undoWindow)
      if !Task.isCancelled { toast = nil }
    }
  }
}

/// iOS makes the scene active again, without a trip to the background, when
/// Control Center, Notification Center or a permission alert closes.
struct ForegroundWork {
  enum Arrival { case launch, back, resume }
  enum Chore { case alerts, sync }

  /// Measured on ContinuousClock, which keeps counting while the phone sleeps
  /// and doesn't jump when the date is set back.
  static let rest = Duration.seconds(5 * 60)

  private var launched = false
  private var away = false
  private var finished: [Chore: ContinuousClock.Instant] = [:]
  private var running: Set<Chore> = []

  mutating func arrive() -> Arrival {
    defer { (launched, away) = (true, false) }
    return !launched ? .launch : away ? .back : .resume
  }

  mutating func leave() {
    away = true
  }

  func isDue(_ chore: Chore, now: ContinuousClock.Instant = .now) -> Bool {
    finished[chore].map { now - $0 >= Self.rest } ?? true
  }

  mutating func start(_ chore: Chore, now: ContinuousClock.Instant = .now) -> Bool {
    guard isDue(chore, now: now), !running.contains(chore) else { return false }
    running.insert(chore)
    return true
  }

  mutating func finish(_ chore: Chore, done: Bool = true, at now: ContinuousClock.Instant = .now) {
    running.remove(chore)
    if done { finished[chore] = now }
  }

  mutating func forgetRuns() {
    finished = [:]
  }
}
