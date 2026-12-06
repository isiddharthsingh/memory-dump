import Foundation
import Observation

struct AISettingsAPI {
  var saved: () async -> AISettings?
  var fetch: () async throws -> AISettings

  static let live = AISettingsAPI(
    saved: { try? await APIClient.saved.aiSettings() },
    fetch: { try await APIClient.shared.aiSettings() })
}

@Observable
final class AISettingsStore {
  enum Write: Equatable {
    case key(provider: String)
    case change
  }

  private(set) var settings: AISettings?
  private(set) var loadError: String?
  private(set) var writing: Write?

  private let api: AISettingsAPI
  private var writesStarted = 0

  init(api: AISettingsAPI = .live) {
    self.api = api
  }

  func load() async {
    if settings == nil { settings = await api.saved() }
    guard writing == nil else { return }
    let startedBefore = writesStarted
    do {
      let fresh = try await api.fetch()
      if writesStarted == startedBefore { settings = fresh }
      loadError = nil
    } catch {
      if settings == nil { loadError = error.localizedDescription }
    }
  }

  @discardableResult
  func write(
    _ kind: Write = .change, showing optimistic: AISettings? = nil,
    _ request: () async throws -> AISettings
  ) async throws -> Bool {
    guard writing == nil else { return false }
    writing = kind
    writesStarted += 1
    defer { writing = nil }
    let before = settings
    if let optimistic { settings = optimistic }
    do {
      settings = try await request()
    } catch {
      settings = before
      throw error
    }
    return true
  }
}
