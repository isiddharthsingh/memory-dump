import Foundation
import Testing

@testable import MemoryDump

@Suite struct ForegroundWorkTests {
  private let start = ContinuousClock.now

  @Test func launchSizedWorkRunsAtLaunchAndAfterATripToTheBackground() {
    var work = ForegroundWork()
    #expect(work.arrive() == .launch)
    #expect(work.arrive() == .resume)
    work.leave()
    #expect(work.arrive() == .back)
    #expect(work.arrive() == .resume)
    work.leave()
    work.leave()
    #expect(work.arrive() == .back)
  }

  @Test func aLaunchInTheBackgroundIsStillTheLaunchWhenTheAppOpens() {
    var work = ForegroundWork()
    work.leave()
    #expect(work.arrive() == .launch)
    #expect(work.arrive() == .resume)
  }

  @Test func aChoreWaitsFiveMinutesAfterItFinished() {
    var work = ForegroundWork()
    #expect(work.isDue(.sync, now: start))
    work.finish(.sync, at: start)
    #expect(!work.isDue(.sync, now: start + .seconds(299)))
    #expect(work.isDue(.sync, now: start + .seconds(300)))
  }

  @Test func eachChoreWaitsOnItsOwnLastRun() {
    var work = ForegroundWork()
    work.finish(.alerts, at: start)
    #expect(!work.isDue(.alerts, now: start + .seconds(60)))
    #expect(work.isDue(.sync, now: start + .seconds(60)))
  }

  @Test func aChoreAlreadyRunningIsNotStartedAgain() {
    var work = ForegroundWork()
    let first = work.start(.sync, now: start)
    let again = work.start(.sync, now: start + .seconds(1))
    let other = work.start(.alerts, now: start + .seconds(1))
    #expect(first)
    #expect(!again)
    #expect(other)
  }

  @Test func aChoreThatDidNotFinishIsTriedAgainNextTime() {
    var work = ForegroundWork()
    _ = work.start(.sync, now: start)
    work.finish(.sync, done: false, at: start + .seconds(1))
    let retried = work.start(.sync, now: start + .seconds(2))
    #expect(retried)
  }

  @Test func signingOutForgetsTheLastRuns() {
    var work = ForegroundWork()
    _ = work.start(.sync, now: start)
    work.finish(.sync, at: start)
    work.forgetRuns()
    let restarted = work.start(.sync, now: start + .seconds(1))
    #expect(restarted)
  }
}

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
    app.expire(session("1"))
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

  private func answer(_ replacement: String?, status: Int = 200) -> HTTPURLResponse {
    HTTPURLResponse(
      url: URL(string: "https://example.com/v1/items")!, statusCode: status, httpVersion: nil,
      headerFields: replacement.map { ["st-access-token": $0] })!
  }

  private func replaced(_ session: Session, by token: String) -> Session {
    Session(accessToken: token, refreshToken: session.refreshToken, user: session.user)
  }

  @Test(arguments: [200, 304, 404, 500])
  func aReplacementTokenIsUsedAtOnceAndReachesTheKeychain(status: Int) {
    let app = SessionStore(key: key)
    defer { app.clear() }
    app.save(session("1"))
    app.keepReplacement(in: answer("new", status: status), sentWith: session("1"))
    #expect(app.current() == replaced(session("1"), by: "new"))
    #expect(SessionStore(key: key).current() == replaced(session("1"), by: "new"))
  }

  @Test(arguments: [nil, ""])
  func anAnswerWithoutAReplacementChangesNothing(header: String?) {
    let app = SessionStore(key: key)
    defer { app.clear() }
    app.save(session("1"))
    app.keepReplacement(in: answer(header), sentWith: session("1"))
    #expect(app.current() == session("1"))
  }

  @Test func onlyTheFirstOfSeveralReplacementsIsKeptAndWritten() {
    let app = SessionStore(key: key)
    defer { app.clear() }
    app.save(session("1"))
    app.keepReplacement(in: answer("a"), sentWith: session("1"))
    SessionStore(key: key).save(session("written since"))
    app.keepReplacement(in: answer("b"), sentWith: session("1"))
    #expect(app.current() == replaced(session("1"), by: "a"))
    #expect(SessionStore(key: key).current() == session("written since"))
  }

  @Test func aLateReplacementLeavesANewerSessionAlone() {
    let app = SessionStore(key: key)
    defer { app.clear() }
    let other = User(id: UUID(), email: "b@x.com", displayName: nil, createdAt: Self.user.createdAt)
    for newer in [session("2"), session("2", user: other), nil] {
      app.save(session("1"))
      if let newer { app.save(newer) } else { app.clear() }
      app.keepReplacement(in: answer("late"), sentWith: session("1"))
      #expect(app.current() == newer)
      #expect(SessionStore(key: key).current() == newer)
    }
  }

  @Test(arguments: [false, true], [200, 401])
  func aSessionThatChangesDuringARefreshStays(inTheOtherProcess: Bool, status: Int) async {
    let other = User(id: UUID(), email: "b@x.com", displayName: nil, createdAt: Self.user.createdAt)
    for newer in [session("2", user: other), nil] {
      var app: SessionStore!
      app = SessionStore(key: key) { [session, key] _ in
        let writer = inTheOtherProcess ? SessionStore(key: key) : app!
        if let newer { writer.save(newer) } else { writer.clear() }
        guard status == 200 else { throw APIError.http(status, "") }
        return session("fresh", Self.user)
      }
      app.save(session("1"))
      await #expect(throws: APIError.signedOut) { try await app.refresh(after: session("1")) }
      #expect(SessionStore(key: key).current() == newer)
      if !inTheOtherProcess { #expect(app.current() == newer) }
    }
    SessionStore(key: key).clear()
  }

  @Test func aRefreshKeepsItsTokens() async throws {
    let app = SessionStore(key: key) { [session] _ in session("fresh", Self.user) }
    defer { app.clear() }
    app.save(session("1"))
    #expect(try await app.refresh(after: session("1")) == session("fresh"))
    #expect(app.current() == session("fresh"))
    #expect(SessionStore(key: key).current() == session("fresh"))
  }

  @Test func everyKeychainWriteWaitsForTheOtherProcessButNotForever() async throws {
    let app = SessionStore(key: key)
    defer { app.clear() }
    app.save(session("1"))
    let lock = AppGroup.container.appending(path: "session-write.lock").path(percentEncoded: false)
    let writes: [() -> Void] = [
      { app.keepReplacement(in: answer("new"), sentWith: session("1")) },
      { app.expire(replaced(session("1"), by: "new")) },
      { app.save(session("2")) },
      { app.clear() },
    ]
    for write in writes {
      let fd = open(lock, O_CREAT | O_RDWR, 0o600)
      #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
      let waited = ContinuousClock().measure(write)
      close(fd)
      #expect(waited > .milliseconds(150))
    }
    #expect(SessionStore(key: key).current() == nil)
  }

  @Test func anOldSessionTheOtherProcessWroteBackStaysSignedOutHere() {
    let app = SessionStore(key: key)
    let share = SessionStore(key: key)
    defer { share.clear() }
    app.save(session("1"))
    app.clear()
    share.save(session("1"))
    app.keepReplacement(in: answer("new"), sentWith: session("1"))
    #expect(app.current() == nil)
    #expect(share.reload() == session("1"))
  }

  @Test func aReplacementNeverOverwritesTheTokensTheOtherProcessRotated() async throws {
    let app = SessionStore(key: key)
    let share = SessionStore(key: key)
    defer { app.clear() }
    app.save(session("1"))
    share.save(session("2"))
    app.keepReplacement(in: answer("new"), sentWith: session("1"))
    #expect(app.current() == replaced(session("1"), by: "new"))
    #expect(share.reload() == session("2"))
    #expect(try await app.refresh(after: replaced(session("1"), by: "new")) == session("2"))
  }

  @Test func aReplacementAndAnUpdatedUserAreBothKept() async {
    let app = SessionStore(key: key)
    defer { app.clear() }
    let consented = User(
      id: Self.user.id, email: Self.user.email, displayName: nil, createdAt: Self.user.createdAt,
      aiConsentAt: Date(timeIntervalSince1970: 1_795_773_600))
    app.save(session("1"))
    let update = Task { await app.setUser(consented) }
    app.keepReplacement(in: answer("new"), sentWith: session("1"))
    _ = await update.value
    #expect(app.current() == replaced(session("1", user: consented), by: "new"))
    #expect(SessionStore(key: key).current() == app.current())
  }

  private func send(
    with store: SessionStore, _ answer: (_ authorization: String?) -> HTTPURLResponse
  ) async throws {
    let api = APIClient(store: store)
    _ = try await api.authorized { token in
      try api.request("/items", token: token)
    } perform: { req in
      (Data(), answer(req.value(forHTTPHeaderField: "Authorization")))
    }
  }

  @Test func theNextRequestSendsTheReplacementTheLastAnswerCarried() async throws {
    let app = SessionStore(key: key)
    defer { app.clear() }
    app.save(session("1"))
    var sent: [String?] = []
    for replacement in ["new", nil] {
      try await send(with: app) {
        sent.append($0)
        return answer(replacement)
      }
    }
    #expect(sent == ["Bearer access-1", "Bearer new"])
    #expect(app.current() == replaced(session("1"), by: "new"))
  }

  @Test func theRetryAfterARefreshKeepsItsOwnReplacement() async throws {
    let app = SessionStore(key: key)
    let share = SessionStore(key: key)
    defer { app.clear() }
    app.save(session("1"))
    share.save(session("2"))
    var sent: [String?] = []
    try await send(with: app) {
      sent.append($0)
      return sent.count == 1 ? answer("old", status: 401) : answer("new")
    }
    #expect(sent == ["Bearer access-1", "Bearer access-2"])
    #expect(app.current() == replaced(session("2"), by: "new"))
  }

  @Test func tokensTheOtherProcessWroteAreRefreshedWhenTheyHaveExpiredToo() async throws {
    let app = SessionStore(key: key) { [session] _ in session("3", Self.user) }
    let share = SessionStore(key: key)
    defer { app.clear() }
    var signedOut = false
    app.onSignedOut = { signedOut = true }
    app.save(session("1"))
    share.save(session("2"))
    var sent: [String?] = []
    try await send(with: app) {
      sent.append($0)
      return answer(nil, status: $0 == "Bearer access-3" ? 200 : 401)
    }
    #expect(sent == ["Bearer access-1", "Bearer access-2", "Bearer access-3"])
    #expect(app.current() == session("3"))
    #expect(!signedOut)
    #expect(SessionStore(key: key).current() == session("3"))
  }

  @Test func aRefusedRetryEndsTheSession() async {
    let app = SessionStore(key: key) { [session] _ in session("3", Self.user) }
    let share = SessionStore(key: key)
    var signedOut = false
    app.onSignedOut = { signedOut = true }
    app.save(session("1"))
    share.save(session("2"))
    await #expect(throws: APIError.self) {
      try await send(with: app) { _ in answer("new", status: 401) }
    }
    #expect(app.current() == nil)
    #expect(signedOut)
    #expect(SessionStore(key: key).current() == nil)
  }

  @Test func aRefusedRetryLeavesTheAccountSignedInSinceAlone() async {
    let app = SessionStore(key: key)
    let share = SessionStore(key: key)
    defer { app.clear() }
    let other = User(id: UUID(), email: "b@x.com", displayName: nil, createdAt: Self.user.createdAt)
    var signedOut = false
    app.onSignedOut = { signedOut = true }
    app.save(session("1"))
    share.save(session("2"))
    await #expect(throws: APIError.self) {
      try await send(with: app) { authorization in
        if authorization == "Bearer access-2" { app.save(session("3", user: other)) }
        return answer(nil, status: 401)
      }
    }
    #expect(app.current() == session("3", user: other))
    #expect(!signedOut)
    #expect(SessionStore(key: key).current() == session("3", user: other))
  }
}
