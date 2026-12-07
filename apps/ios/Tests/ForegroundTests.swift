import Foundation
import Testing

@testable import MemoryDump

@Suite struct SessionStoreTests {
  private let key = "test-session-\(UUID())"
  private static let user = User(
    id: UUID(), email: "e@x.com", displayName: nil, createdAt: Date(timeIntervalSince1970: 1_793_217_253))

  private func session(_ tokens: String, user: User = Self.user) -> Session {
    Session(accessToken: "access-\(tokens)", refreshToken: "refresh-\(tokens)", user: user)
  }

  @Test func aSavedSessionIsCurrentAndReachesTheKeychain() {
    let app = SessionStore(key: key)
    defer { app.clear() }
    #expect(app.current() == nil)
    app.save(session("1"))
    #expect(app.current() == session("1"))
    #expect(SessionStore(key: key).current() == session("1"))
  }

  @Test func aClearedSessionIsGoneHereAndFromTheKeychain() {
    let app = SessionStore(key: key)
    app.save(session("1"))
    app.clear()
    #expect(app.current() == nil)
    #expect(SessionStore(key: key).current() == nil)
  }

  @Test func anExpiredSessionIsGoneAndSaysSo() {
    let app = SessionStore(key: key)
    var signedOut = false
    app.onSignedOut = { signedOut = true }
    app.save(session("1"))
    app.expire()
    #expect(app.current() == nil)
    #expect(signedOut)
    #expect(SessionStore(key: key).current() == nil)
  }

  @Test func theOtherProcesssWriteShowsAfterAReload() {
    let app = SessionStore(key: key)
    let share = SessionStore(key: key)
    defer { app.clear() }
    app.save(session("1"))
    share.save(session("2"))
    #expect(app.current() == session("1"))
    #expect(app.reload() == session("2"))
    #expect(app.current() == session("2"))
    share.clear()
    #expect(app.reload() == nil)
  }

  @Test func aRefreshTakesTheTokensTheOtherProcessRotated() async throws {
    let app = SessionStore(key: key)
    let share = SessionStore(key: key)
    defer { app.clear() }
    app.save(session("1"))
    share.save(session("2"))
    #expect(try await app.refresh(after: session("1")) == session("2"))
    #expect(app.current() == session("2"))
  }

  @Test func aRefreshNeverHandsBackAnotherAccount() async {
    let app = SessionStore(key: key)
    let share = SessionStore(key: key)
    defer { app.clear() }
    let other = User(id: UUID(), email: "b@x.com", displayName: nil, createdAt: Self.user.createdAt)
    app.save(session("1"))
    share.save(session("2", user: other))
    await #expect(throws: APIError.self) { try await app.refresh(after: session("1")) }
  }

  @Test func anUpdatedUserKeepsTheTokensTheOtherProcessRotated() async {
    let app = SessionStore(key: key)
    let share = SessionStore(key: key)
    defer { app.clear() }
    app.save(session("1"))
    share.save(session("2"))
    var consented = Self.user
    consented.aiConsentAt = Date(timeIntervalSince1970: 1_795_773_600)
    #expect(await app.setUser(consented) == session("2", user: consented))
    #expect(app.current() == session("2", user: consented))
    #expect(share.reload() == session("2", user: consented))
  }
}
