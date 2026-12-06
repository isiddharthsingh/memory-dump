import MapKit
import SwiftUI

/// Finds where a saved place is from its name and address, on the phone, and
/// remembers the answer for 30 days: MapKit limits how many searches an app
/// may make, and Apple's terms allow keeping its answers only for a while.
enum PlaceLocator {
  enum Answer {
    case found(CLLocationCoordinate2D)
    case unknown
    case later
  }

  struct Located: Equatable {
    struct Spot: Equatable {
      let latitude: Double
      let longitude: Double
    }

    let spot: Spot?
    let at: Date
  }

  private static let file = URL.applicationSupportDirectory.appending(path: "place-coordinates.json")
  private static let oldFile = URL.cachesDirectory.appending(path: "place-coordinates.json")
  private static var known: [String: Located] =
    ((try? Data(contentsOf: file)) ?? (try? Data(contentsOf: oldFile)))
    .flatMap { try? JSONDecoder().decode([String: Located].self, from: $0) } ?? [:]

  static let keep: TimeInterval = 30 * 24 * 3600

  static func remembered(_ query: String, now: Date = .now) -> Answer? {
    guard let located = known[query], now.timeIntervalSince(located.at) < keep else { return nil }
    guard let spot = located.spot else { return .unknown }
    return .found(CLLocationCoordinate2D(latitude: spot.latitude, longitude: spot.longitude))
  }

  private static var generation = 0

  static func locate(_ query: String) async -> Answer {
    if let answer = remembered(query) { return answer }
    let request = MKLocalSearch.Request()
    request.naturalLanguageQuery = query
    let asked = generation
    do {
      let found = try await MKLocalSearch(request: request).start().mapItems.first?.location.coordinate
      remember(query, found.map { Located.Spot(latitude: $0.latitude, longitude: $0.longitude) }, asked: asked)
      return found.map(Answer.found) ?? .unknown
    } catch let error as MKError where error.code == .placemarkNotFound {
      remember(query, nil, asked: asked)
      return .unknown
    } catch {
      return .later
    }
  }

  static func forget() {
    generation += 1
    known = [:]
    try? FileManager.default.removeItem(at: file)
    try? FileManager.default.removeItem(at: oldFile)
  }

  private static func remember(_ query: String, _ spot: Located.Spot?, asked: Int) {
    guard asked == generation else { return }
    let now = Date.now
    known[query] = Located(spot: spot, at: now)
    known = known.filter { now.timeIntervalSince($0.value.at) < keep }
    try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
    try? JSONEncoder().encode(known).write(to: file, options: .atomic)
  }
}

extension PlaceLocator.Located: Codable {
  init(from decoder: Decoder) throws {
    let numbers = try decoder.singleValueContainer().decode([Double].self)
    switch numbers.count {
    case 3:
      self.init(spot: Spot(latitude: numbers[0], longitude: numbers[1]), at: Date(timeIntervalSince1970: numbers[2]))
    case 1:
      self.init(spot: nil, at: Date(timeIntervalSince1970: numbers[0]))
    default:
      self.init(spot: nil, at: .distantPast)
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    let time = at.timeIntervalSince1970
    try container.encode(spot.map { [$0.latitude, $0.longitude, time] } ?? [time])
  }
}

@Observable
final class PlacesModel {
  struct Pin: Identifiable {
    let place: SavedPlace
    let coordinate: CLLocationCoordinate2D
    var id: String { place.id }
  }

  private(set) var places: [SavedPlace]?
  private(set) var pins: [Pin] = []
  private(set) var error: Error?
  private(set) var locating = false

  /// MapKit takes about 50 searches a minute and then refuses for about a
  /// minute. A refusal is waited out this long, this many times in a row,
  /// before the rest is left for the next time the map opens (offline, say).
  private static let pause = Duration.seconds(20)
  private static let pauses = 4

  func load() async {
    if places == nil, let saved = try? await APIClient.saved.places() { show(saved) }
    do {
      show(try await APIClient.shared.places())
      error = nil
    } catch {
      if places == nil { self.error = error }
    }
    await locate()
  }

  private func show(_ list: [SavedPlace]) {
    places = list
    pins = list.compactMap { place in
      if case .found(let spot)? = PlaceLocator.remembered(place.query) { Pin(place: place, coordinate: spot) } else { nil }
    }
  }

  private func locate() async {
    locating = true
    defer { locating = false }
    var pausesLeft = Self.pauses
    for place in places ?? [] where !pins.contains(where: { $0.id == place.id }) {
      search: while true {
        if Task.isCancelled { return }
        switch await PlaceLocator.locate(place.query) {
        case .found(let spot):
          pins.append(Pin(place: place, coordinate: spot))
          pausesLeft = Self.pauses
          break search
        case .unknown:
          pausesLeft = Self.pauses
          break search
        case .later:
          guard pausesLeft > 0 else { return }
          pausesLeft -= 1
          try? await Task.sleep(for: Self.pause)
        }
      }
    }
  }
}

struct PlacesMapView: View {
  let open: (UUID) -> Void
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var model = PlacesModel()
  @State private var selected: String?
  @State private var position: MapCameraPosition = .automatic
  @State private var nearby = NearbyAlerts.shared
  @State private var turningOn = false
  @State private var alertsRefused = false

  var body: some View {
    NavigationStack {
      Group {
        if let places = model.places {
          if places.isEmpty {
            ContentUnavailableView(
              "No places yet", systemImage: "mappin.slash",
              description: Text("Saves that name a restaurant, shop or sight show up here."))
          } else {
            map
          }
        } else if let error = model.error {
          ErrorNotice(title: "Couldn’t load your places", detail: error.localizedDescription) {
            Task { await model.load() }
          }
          .padding(20)
        } else {
          ProgressView()
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Palette.ground)
      .navigationTitle("Places")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
    .task { await model.load() }
    .task {
      nearby.askWhileUsing()
      await nearby.follow()
    }
    .onChange(of: model.locating) { _, locating in
      if !locating { Task { await nearby.refresh() } }
    }
    .alert("Nearby alerts need two permissions", isPresented: $alertsRefused) {
      Button("Open Settings") {
        SystemSettings.open()
      }
      Button("Not now", role: .cancel) {}
    } message: {
      Text("Allow Memory Dump to use your location Always and to send notifications, in Settings.")
    }
  }

  private var nearest: [(pin: PlacesModel.Pin, meters: CLLocationDistance)] {
    guard let here = nearby.here else { return [] }
    return model.pins.filter { !$0.place.done }
      .map { ($0, CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude).distance(from: here)) }
      .sorted { $0.1 < $1.1 }
      .prefix(3)
      .map { (pin: $0.0, meters: $0.1) }
  }

  private var nearYou: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !nearest.isEmpty {
        HStack(alignment: .firstTextBaseline) {
          Text("Near you").font(.display(20, .heavy, relativeTo: .title3)).foregroundStyle(Palette.ink)
          Spacer()
          Text("places you haven’t been").font(.footnote).foregroundStyle(Palette.ink3)
        }
        VStack(spacing: 0) {
          ForEach(nearest, id: \.pin.id) { near in
            Button {
              withAnimation { selected = near.pin.id }
            } label: {
              HStack(spacing: 12) {
                Image(systemName: "mappin.and.ellipse")
                  .font(.subheadline.weight(.bold)).foregroundStyle(Swatch.salmon.ink)
                  .frame(width: 34, height: 34)
                  .background(Swatch.salmon.fill, in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                  Text(near.pin.place.name).font(.body.weight(.semibold)).foregroundStyle(Palette.ink)
                  Text(distanceLine(near.pin.place, near.meters)).font(.subheadline).foregroundStyle(Palette.ink2)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(Palette.ink3)
              }
              .padding(.horizontal, 14)
              .padding(.vertical, 10)
              .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if near.pin.id != nearest.last?.pin.id { Divider().overlay(Palette.hairline) }
          }
        }
        .background(Palette.card, in: .rect(cornerRadius: 20))
      }
      Toggle(isOn: Binding(get: { nearby.enabled }, set: { on in Task { await setAlerts(on) } })) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Tell me when I’m close").font(.body.weight(.semibold)).foregroundStyle(Palette.ink)
          Text("At most two a day, once per place. Memory Dump never sends your location anywhere.")
            .font(.footnote).foregroundStyle(Palette.ink3)
        }
      }
      .tint(Palette.ready)
      .disabled(turningOn)
      .padding(14)
      .background(Palette.card, in: .rect(cornerRadius: 20))
    }
    .padding(12)
    .background(Palette.ground.opacity(0.96), in: .rect(cornerRadius: 26))
    .padding(.horizontal, 8)
    .padding(.bottom, 8)
  }

  private func distanceLine(_ place: SavedPlace, _ meters: CLLocationDistance) -> String {
    let saved = place.saved.map { ", \($0.formatted(.dateTime.month(.abbreviated).day()))" } ?? ""
    return "\(NearbyPlanner.distance(meters)) · from \(NearbyPlanner.what(place.source)) you saved\(saved)"
  }

  private func setAlerts(_ on: Bool) async {
    turningOn = true
    defer { turningOn = false }
    if on {
      if !(await nearby.enable()) { alertsRefused = true }
    } else {
      await nearby.disable()
    }
  }

  private func fit() {
    guard selected == nil, !position.positionedByUser, let first = model.pins.first else { return }
    let point = { (pin: PlacesModel.Pin) in MKMapRect(origin: MKMapPoint(pin.coordinate), size: MKMapSize()) }
    let all = model.pins.dropFirst().reduce(point(first)) { $0.union(point($1)) }
    let margin = max(all.width, all.height) * 0.2 + 1500 * MKMapPointsPerMeterAtLatitude(first.coordinate.latitude)
    withAnimation { position = .rect(all.insetBy(dx: -margin, dy: -margin)) }
  }

  private var progress: String? {
    guard let places = model.places else { return nil }
    if model.locating { return "Finding \(Format.plural(places.count, "place"))…" }
    return model.pins.count == places.count ? nil : "\(model.pins.count) of \(places.count) found on the map"
  }

  private var map: some View {
    Map(position: $position, selection: $selected) {
      UserAnnotation()
      ForEach(model.pins) { pin in
        Marker(pin.place.name, systemImage: pin.place.done ? "checkmark" : "mappin", coordinate: pin.coordinate)
          .tint(pin.place.done ? Palette.ready : Palette.accent)
          .tag(pin.id)
      }
    }
    .mapControls { MapUserLocationButton() }
    .safeAreaInset(edge: .bottom) {
      if let pin = model.pins.first(where: { $0.id == selected }) { card(pin.place) } else { nearYou }
    }
    .overlay(alignment: .top) {
      if let progress {
        Text(progress)
          .font(.footnote.weight(.semibold))
          .foregroundStyle(Palette.ink)
          .padding(.horizontal, 12)
          .padding(.vertical, 7)
          .background(.regularMaterial, in: .capsule)
          .padding(.top, 8)
      }
    }
    .onChange(of: model.pins.count, initial: true) { fit() }
  }

  private func card(_ place: SavedPlace) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      VStack(alignment: .leading, spacing: 3) {
        Text(place.name).font(.display(20, .heavy, relativeTo: .title3)).foregroundStyle(Palette.ink)
        if !place.address.isEmpty {
          Text(place.address).font(.subheadline).foregroundStyle(Palette.ink2)
        }
        if let title = place.title {
          Text("From “\(title)”").font(.footnote).foregroundStyle(Palette.ink3).lineLimit(2)
        }
      }
      HStack(spacing: 8) {
        Button {
          dismiss()
          open(place.item)
        } label: {
          Text("Open the save")
            .font(.subheadline.weight(.bold))
            .foregroundStyle(Palette.onInk)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Palette.ink, in: .capsule)
        }
        Button {
          if let url = Format.mapsURL(place.query) { openURL(url) }
        } label: {
          Text("Open in Maps")
            .font(.subheadline.weight(.bold))
            .foregroundStyle(Palette.ink)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Palette.fill, in: .capsule)
        }
      }
      .buttonStyle(PressableCardStyle())
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Palette.raised, in: .rect(cornerRadius: 24))
    .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(Palette.raisedEdge) }
    .shadow(color: Palette.shadow(0.14), radius: 15, y: 8)
    .padding(.horizontal, 12)
    .padding(.bottom, 8)
  }
}
