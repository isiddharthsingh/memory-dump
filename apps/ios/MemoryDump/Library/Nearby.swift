import CoreLocation
import CryptoKit
import SwiftUI
import UserNotifications

/// Which saved places to watch, and when one may alert. Pure, so it is
/// tested without a phone moving.
enum NearbyPlanner {
  struct Spot: Equatable {
    let id: String
    let latitude: Double
    let longitude: Double
    let done: Bool
    /// A place found by its name alone may be another branch of it.
    let hasAddress: Bool

    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
  }

  /// iOS watches 20 regions an app; one is kept for "moved away".
  static let watched = 19
  /// How close counts as "nearby", in meters.
  static let radius: CLLocationDistance = 200
  /// Alerts a day, at most.
  static let perDay = 2

  /// The nearest places not been to yet that have an address, nearest first.
  static func nearest(_ spots: [Spot], to here: CLLocation, limit: Int = watched) -> [Spot] {
    spots.filter { !$0.done && $0.hasAddress }
      .sorted { $0.location.distance(from: here) < $1.location.distance(from: here) }
      .prefix(limit)
      .map { $0 }
  }

  /// Once per place, and no more than `perDay` a day.
  static func mayAlert(_ id: String, now: Date, history: [String: Date], calendar: Calendar = .current) -> Bool {
    guard history[id] == nil else { return false }
    return history.values.filter { calendar.isDate($0, inSameDayAs: now) }.count < perDay
  }

  /// "300 m", or in miles where the phone uses them.
  static func distance(_ meters: CLLocationDistance) -> String {
    Measurement(value: meters, unit: UnitLength.meters)
      .formatted(.measurement(width: .abbreviated, usage: .road))
  }

  /// "a post", "a video", "a page": what the save was.
  static func what(_ source: String?) -> String {
    switch source {
    case "youtube": "a video"
    case "twitter", "instagram", "reddit": "a post"
    case "pdf": "a PDF"
    case "image": "a photo"
    default: "a page"
    }
  }
}

/// Watches the saved places nearest the phone and says when one is close.
/// Off until the person turns it on; the location never leaves the phone.
@Observable
final class NearbyAlerts: NSObject, CLLocationManagerDelegate {
  static let shared = NearbyAlerts()

  /// What an alert needs to say about a watched place.
  struct Watched: Codable {
    let item: UUID
    let name: String
    let saved: Date?
    let source: String?
  }

  private(set) var enabled: Bool {
    didSet { UserDefaults.standard.set(enabled, forKey: Key.enabled) }
  }
  private(set) var authorization: CLAuthorizationStatus = .notDetermined
  /// Where the phone was last seen, for the map's "Near you".
  private(set) var here: CLLocation?
  /// The fix the watched places were last picked from.
  private var pickedFrom: CLLocation?

  private var history: [String: Date] {
    didSet { UserDefaults.standard.set(history, forKey: Key.history) }
  }
  private var watching: [String: Watched] {
    didSet { UserDefaults.standard.set(try? JSONEncoder().encode(watching), forKey: Key.watching) }
  }

  private let manager = CLLocationManager()
  private var monitor: CLMonitor?
  private var opening: Task<CLMonitor, Never>?
  private var listening: Task<Void, Never>?
  /// Held while the alerts are on. Since iOS 18 an app with Always
  /// authorization gets CLMonitor events while it isn't in use only while it
  /// holds a session requiring .always, taken again as soon as it launches
  /// (CLServiceSession.h).
  private var session: CLServiceSession?
  /// Callers waiting for the one-off fix `freshLocation` asked for.
  private var waiting: [CheckedContinuation<CLLocation?, Never>] = []
  /// Bumped at sign-out, so a refresh under way then writes nothing.
  private var generation = 0

  private enum Key {
    static let enabled = "nearby.enabled"
    static let history = "nearby.history"
    static let watching = "nearby.watching"
    // Core Location wants letters and digits in these names.
    static let monitor = "nearbyplaces"
    static let here = "here"
  }

  /// A watched place's condition name: letters and digits, as Core Location
  /// wants, and the same for the same place every time.
  static func conditionID(_ placeID: String) -> String {
    "p" + SHA256.hash(data: Data(placeID.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
  }

  /// A fix older than this isn't where the phone is now.
  private static let staleFix: TimeInterval = 5 * 60

  /// How far the phone moves before the nearest places are picked again.
  private static let moveRadius: CLLocationDistance = 2000

  private override init() {
    enabled = UserDefaults.standard.bool(forKey: Key.enabled)
    history = UserDefaults.standard.dictionary(forKey: Key.history) as? [String: Date] ?? [:]
    watching =
      (UserDefaults.standard.data(forKey: Key.watching)).flatMap { try? JSONDecoder().decode([String: Watched].self, from: $0) }
      ?? [:]
    super.init()
    manager.delegate = self
    authorization = manager.authorizationStatus
    here = manager.location
  }

  nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    let status = manager.authorizationStatus
    let location = manager.location
    Task { @MainActor in
      self.authorization = status
      if let location { self.here = location }
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    let last = locations.last
    Task { @MainActor in self.answer(last) }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    Task { @MainActor in self.answer(nil) }
  }

  private func answer(_ location: CLLocation?) {
    if let location { here = location }
    let waiters = waiting
    waiting = []
    for waiter in waiters { waiter.resume(returning: location) }
  }

  /// Where the phone is now: the last fix while it's recent, else one asked
  /// for (which works in the background with Always). Nil when there's none.
  func freshLocation() async -> CLLocation? {
    if let fix = manager.location, -fix.timestamp.timeIntervalSinceNow < Self.staleFix { return fix }
    let status = manager.authorizationStatus
    guard status == .authorizedAlways || status == .authorizedWhenInUse else { return manager.location ?? here }
    return await withCheckedContinuation { continuation in
      waiting.append(continuation)
      if waiting.count == 1 { manager.requestLocation() }
    }
  }

  /// For the map: asks to use the location while the app is open.
  func askWhileUsing() {
    if authorization == .notDetermined { manager.requestWhenInUseAuthorization() }
  }

  /// Where the phone is now, as the map follows it.
  func follow() async {
    do {
      for try await update in CLLocationUpdate.liveUpdates() {
        if Task.isCancelled { return }
        if let location = update.location { here = location }
      }
    } catch {}
  }

  /// Turns the alerts on: needs the location always (iOS asks) and
  /// notifications. Returns whether they're on.
  func enable() async -> Bool {
    // The session asks for Always when it hasn't been given yet.
    holdSession()
    guard await LocalAlerts.authorize() else {
      dropSession()
      return false
    }
    // Refused (iOS doesn't ask again) or not allowed: nothing would alert.
    let status = manager.authorizationStatus
    guard status != .denied, status != .restricted else {
      dropSession()
      return false
    }
    enabled = true
    await refresh()
    return true
  }

  func disable() async {
    generation += 1
    enabled = false
    await stopWatching()
  }

  /// At launch: the session and the listener again, so an event that started
  /// the app in the background arrives.
  func resume() async {
    guard enabled else { return }
    holdSession()
    _ = await currentMonitor()
  }

  private func holdSession() {
    if session == nil { session = CLServiceSession(authorization: .always) }
  }

  private func dropSession() {
    session?.invalidate()
    session = nil
  }

  /// Picks the nearest places again and watches them.
  func refresh() async {
    guard enabled, SessionStore.shared.current() != nil else { return }
    let started = generation
    guard let location = await freshLocation() else { return }
    here = location
    var places = try? await APIClient.shared.places()
    if places == nil { places = try? await APIClient.saved.places() }
    // Signed out (or turned off) meanwhile: the places were the account's.
    guard started == generation, enabled else { return }
    pickedFrom = location
    var info: [String: Watched] = [:]
    let spots = (places ?? []).compactMap { place -> NearbyPlanner.Spot? in
      guard case .found(let spot)? = PlaceLocator.remembered(place.query) else { return nil }
      let id = Self.conditionID(place.id)
      info[id] = Watched(item: place.item, name: place.name, saved: place.saved, source: place.source)
      return NearbyPlanner.Spot(
        id: id, latitude: spot.latitude, longitude: spot.longitude, done: place.done,
        hasAddress: !place.address.isEmpty)
    }
    let chosen = NearbyPlanner.nearest(spots, to: location)
    let monitor = await currentMonitor()
    guard started == generation, enabled else { return }
    let wanted = Set(chosen.map(\.id))
    for id in await monitor.identifiers where id != Key.here && !wanted.contains(id) {
      await monitor.remove(id)
    }
    let have = Set(await monitor.identifiers)
    for spot in chosen where !have.contains(spot.id) {
      await monitor.add(
        CLMonitor.CircularGeographicCondition(center: spot.location.coordinate, radius: NearbyPlanner.radius),
        identifier: spot.id, assuming: .unsatisfied)
    }
    await monitor.remove(Key.here)
    await monitor.add(
      CLMonitor.CircularGeographicCondition(center: location.coordinate, radius: Self.moveRadius),
      identifier: Key.here, assuming: .satisfied)
    watching = info.filter { wanted.contains($0.key) }
  }

  /// Everything goes at sign-out: what was watched came from the account.
  func forget() async {
    generation += 1
    enabled = false
    history = [:]
    watching = [:]
    await stopWatching()
  }

  private func stopWatching() async {
    dropSession()
    listening?.cancel()
    listening = nil
    if let monitor {
      for id in await monitor.identifiers { await monitor.remove(id) }
    }
  }

  /// The one monitor, opened once (only one of a name may be open at a time,
  /// so callers that arrive while it opens wait for it), and listened to
  /// again after `stopWatching` stopped listening.
  private func currentMonitor() async -> CLMonitor {
    let opening = self.opening ?? Task { await CLMonitor(Key.monitor) }
    self.opening = opening
    let made = await opening.value
    monitor = made
    guard listening == nil else { return made }
    listening = Task { [weak self] in
      do {
        for try await event in await made.events {
          await self?.handle(event.identifier, state: event.state)
        }
      } catch {}
    }
    return made
  }

  private func handle(_ id: String, state: CLMonitor.Event.State) async {
    if id == Key.here {
      // Moved away from where the places were picked: pick again from a fix
      // asked for now. Only a real "left" (a new condition first reports
      // unknown), and only from a fix that is newer and actually away from
      // the last pick: picking again from the same spot would put the region
      // back where iOS says it was left, round and round.
      guard state == .unsatisfied, let fix = await freshLocation() else { return }
      if let from = pickedFrom,
        fix.timestamp <= from.timestamp || fix.distance(from: from) < Self.moveRadius / 2
      {
        return
      }
      await refresh()
      return
    }
    guard state == .satisfied, enabled, let place = watching[id],
      NearbyPlanner.mayAlert(id, now: .now, history: history)
    else { return }
    history[id] = .now
    let saved = place.saved.map { " you saved \($0.formatted(.dateTime.month(.abbreviated).day()))" } ?? " you saved"
    let content = LocalAlerts.content(
      title: "\(place.name) is nearby", body: "From \(NearbyPlanner.what(place.source))\(saved).", item: place.item)
    content.categoryIdentifier = LocalAlerts.Kind.nearby.rawValue
    try? await UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: LocalAlerts.Kind.nearby.identifier(UUID().uuidString), content: content, trigger: nil))
  }
}
