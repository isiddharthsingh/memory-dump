import Foundation

final class SessionStore {
  static let shared = SessionStore()

  var onSignedOut: (() -> Void)?

  private enum Key {
    static let session = "session"
  }

  func current() -> Session? {
    Keychain.data(Key.session).flatMap { try? JSONDecoder.api.decode(Session.self, from: $0) }
  }

  func save(_ session: Session) {
    guard let data = try? JSONEncoder.api.encode(session) else { return }
    Keychain.set(data, for: Key.session)
  }

  func clear() {
    Keychain.delete(Key.session)
  }

  func expire() {
    clear()
    onSignedOut?()
  }

  func setUser(_ user: User) async -> Session? {
    try? await AppGroup.withFileLock("session.lock") {
      guard let now = current(), now.user.id == user.id else { return nil }
      let updated = Session(accessToken: now.accessToken, refreshToken: now.refreshToken, user: user)
      save(updated)
      return updated
    }
  }

  /// SuperTokens rotates the refresh token and ends the session when a replaced
  /// one is used again, so a second caller must pick up the tokens the first one
  /// wrote instead of refreshing again.
  func refresh(after stale: Session) async throws -> Session {
    try await AppGroup.withFileLock("session.lock") {
      guard let now = current() else { throw APIError.signedOut }
      if now.refreshToken != stale.refreshToken { return now }
      do {
        let fresh = try await AuthAPI.refresh(session: now)
        save(fresh)
        return fresh
      } catch APIError.http(401, _, _) {
        expire()
        throw APIError.signedOut
      }
    }
  }
}
