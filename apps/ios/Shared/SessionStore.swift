import Foundation

final class SessionStore {
  static let shared = SessionStore()

  var onSignedOut: (() -> Void)?

  private let key: String
  private lazy var session: Session? = read()

  init(key: String = "session") {
    self.key = key
  }

  func current() -> Session? {
    session
  }

  @discardableResult
  func reload() -> Session? {
    session = read()
    return session
  }

  func save(_ session: Session) {
    self.session = session
    guard let data = try? JSONEncoder.api.encode(session) else { return }
    Keychain.set(data, for: key)
  }

  func clear() {
    session = nil
    Keychain.delete(key)
  }

  func expire() {
    clear()
    onSignedOut?()
  }

  func setUser(_ user: User) async -> Session? {
    try? await AppGroup.withFileLock("session.lock") {
      guard let now = reload(), now.user.id == user.id else { return nil }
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
      guard let now = reload() else {
        // The other process signed out; without this the app keeps showing a
        // signed-in screen whose every request fails.
        onSignedOut?()
        throw APIError.signedOut
      }
      if now.refreshToken != stale.refreshToken {
        guard now.user.id == stale.user.id else { throw APIError.signedOut }
        return now
      }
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

  /// SuperTokens is asked about every request sent with a token from a refresh,
  /// until the app sends the replacement its answers carry instead.
  @discardableResult
  func keepReplacement(in response: URLResponse, sentWith sent: Session) -> Task<Void, Never>? {
    guard let token = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "st-access-token"),
      !token.isEmpty, let now = session, now.accessToken == sent.accessToken
    else { return nil }
    session = Session(accessToken: token, refreshToken: now.refreshToken, user: now.user)
    return Task {
      try? await AppGroup.withFileLock("session.lock") {
        guard let kept = read(), kept.accessToken == sent.accessToken,
          kept.refreshToken == session?.refreshToken
        else { return }
        save(Session(accessToken: token, refreshToken: kept.refreshToken, user: kept.user))
      }
    }
  }

  private func read() -> Session? {
    Keychain.data(key).flatMap { try? JSONDecoder.api.decode(Session.self, from: $0) }
  }
}
