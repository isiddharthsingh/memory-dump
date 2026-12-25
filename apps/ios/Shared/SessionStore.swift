import Foundation

final class SessionStore {
  static let shared = SessionStore()

  var onSignedOut: (() -> Void)?

  private static let writes = "session-write.lock"
  private let key: String
  private let renew: (Session) async throws -> Session
  private lazy var session: Session? = read()

  init(
    key: String = "session",
    renew: @escaping (Session) async throws -> Session = AuthAPI.refresh(session:)
  ) {
    self.key = key
    self.renew = renew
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
    AppGroup.withBriefLock(Self.writes) { write(session) }
  }

  func clear() {
    AppGroup.withBriefLock(Self.writes) { write(nil) }
  }

  func expire(_ ended: Session) {
    guard session?.refreshToken == ended.refreshToken else { return }
    change(ended) { _ in nil }
    session = nil
    onSignedOut?()
  }

  func setUser(_ user: User) async -> Session? {
    try? await AppGroup.withFileLock("session.lock") {
      guard let now = reload(), now.user.id == user.id else { return nil }
      return change(now) {
        Session(accessToken: $0.accessToken, refreshToken: $0.refreshToken, user: user)
      }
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
        let fresh = try await renew(now)
        guard change(now, { _ in fresh }) != nil else { throw APIError.signedOut }
        return fresh
      } catch APIError.http(401, _, _) {
        expire(now)
        throw APIError.signedOut
      }
    }
  }

  /// SuperTokens is asked about every request sent with a token from a refresh,
  /// until the app sends the replacement its answers carry instead.
  func keepReplacement(in response: URLResponse, sentWith sent: Session) {
    guard let token = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "st-access-token"),
      !token.isEmpty, let now = session, now.accessToken == sent.accessToken
    else { return }
    session = Session(accessToken: token, refreshToken: now.refreshToken, user: now.user)
    change(now) { Session(accessToken: token, refreshToken: $0.refreshToken, user: $0.user) }
  }

  /// Only while the keychain still holds `old`'s session, so a late write can't
  /// bring back one that the app or the share extension has ended or replaced.
  @discardableResult
  private func change(_ old: Session, _ new: (Session) -> Session?) -> Session? {
    AppGroup.withBriefLock(Self.writes) {
      guard session?.refreshToken == old.refreshToken, let kept = read(),
        kept.refreshToken == old.refreshToken
      else { return nil }
      write(new(kept))
      return session
    }
  }

  private func write(_ session: Session?) {
    self.session = session
    if let session, let data = try? JSONEncoder.api.encode(session) {
      Keychain.set(data, for: key)
    } else {
      Keychain.delete(key)
    }
  }

  private func read() -> Session? {
    Keychain.data(key).flatMap { try? JSONDecoder.api.decode(Session.self, from: $0) }
  }
}
