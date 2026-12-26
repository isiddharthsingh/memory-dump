import Foundation
import Testing

@testable import MemoryDump

@Suite struct ServerAwayTests {
  private static let id = UUID()

  @Test func aChangeStopsWaitingWhenNobodyIsThere() async {
    let phone = Phone { path in
      switch path {
      case "/healthz": .fails(.timedOut)
      case "/items/places": .fails(.timedOut, after: .milliseconds(1500))
      default: .never
      }
    }
    let changes: [(name: String, send: () async throws -> Void)] = [
      ("Done", { _ = try await phone.api.setDone(Self.id, true) }),
      ("Delete", { try await phone.api.deleteItem(Self.id) }),
      ("Note", { _ = try await phone.api.updateNote(Self.id, note: "Read this again") }),
      ("Reminder", { _ = try await phone.api.setReminder(Self.id, at: .now) }),
      ("Search", { _ = try await phone.api.search("later") }),
    ]
    await phone.learnsItIsOffline()
    let places = Task { try await phone.api.places() }
    let waited = await ContinuousClock().measure {
      let waiting = changes.map { change in
        Task { await #expect(throws: APIError.noAnswer, "\(change.name)") { try await change.send() } }
      }
      for change in waiting { _ = await change.value }
    }
    #expect(waited < .seconds(10))
    await #expect(throws: URLError.self) { try await places.value }
  }

  @Test func aServerThatAnswersAnythingGetsTheWholeWait() async throws {
    let broken = Phone { path in path == "/healthz" ? .now(status: 503) : .after(.seconds(2)) }
    let foundLate = Phone { path in path == "/healthz" ? .after(.seconds(5)) : .after(.milliseconds(6500)) }
    await broken.learnsItIsOffline()
    await foundLate.learnsItIsOffline()
    async let late: Void = foundLate.api.deleteItem(Self.id)
    try await broken.api.deleteItem(Self.id)
    try await late
    for phone in [broken, foundLate] { #expect(phone.asked.filter { $0 == "/healthz" }.count == 1) }
  }

  @Test func anAnswerInTheLastMinuteMeansTheLinkIsSlow() async throws {
    let phone = Phone { path in
      switch path {
      case "/healthz": .fails(.timedOut)
      case "/items/places": .now
      default: .after(.milliseconds(1500))
      }
    }
    _ = try await phone.api.places()
    await phone.learnsItIsOffline()
    try await phone.api.deleteItem(Self.id)
    #expect(!phone.asked.contains("/healthz"))
  }

  @Test func aReadStillWaitingCanMeanTheServerIsThere() async throws {
    let phone = Phone { path in
      switch path {
      case "/healthz": .fails(.timedOut)
      case "/items/places": .never
      default: .after(.seconds(2))
      }
    }
    await phone.learnsItIsOffline()
    let places = Task { try await phone.api.places() }
    defer { places.cancel() }
    try await phone.api.deleteItem(Self.id)
    #expect(phone.asked.contains("/healthz"))
  }

  @Test func anotherChangeStillWaitingSaysNothing() async {
    let phone = Phone { path in path == "/healthz" ? .fails(.timedOut) : .never }
    await phone.learnsItIsOffline()
    let correction = Task { try await phone.api.addCorrection("coffee", text: "It’s a V60") }
    defer { correction.cancel() }
    let waited = await ContinuousClock().measure {
      await #expect(throws: APIError.noAnswer) { try await phone.api.setDone(Self.id, true) }
    }
    #expect(phone.asked.contains("/wiki/coffee/corrections"))
    #expect(waited < .seconds(10))
  }

  @Test func theNextChangeAfterOneWithoutAnAnswerIsChecked() async {
    var tries = 0
    let phone = Phone { path in
      if path == "/healthz" { return .fails(.timedOut) }
      tries += 1
      return tries == 1 ? .fails(.timedOut) : .never
    }
    await #expect(throws: APIError.noAnswer) { try await phone.api.setDone(Self.id, true) }
    #expect(!phone.api.isOffline)
    let waited = await ContinuousClock().measure {
      await #expect(throws: APIError.noAnswer) { try await phone.api.setDone(Self.id, true) }
    }
    #expect(waited < .seconds(10))
  }

  @Test func anAnswerFromMoreThanAMinuteAgoNoLongerCounts() async {
    let phone = Phone { path in path == "/healthz" ? .fails(.timedOut) : .never }
    await phone.learnsItIsOffline()
    phone.api.lastAnswer = ContinuousClock.now - .seconds(61)
    let waited = await ContinuousClock().measure {
      await #expect(throws: APIError.noAnswer) { try await phone.api.setDone(Self.id, true) }
    }
    #expect(waited < .seconds(10))
  }

  @Test func anAnsweredCheckCountsForEveryChange() async throws {
    var checks = 0
    let phone = Phone { path in
      guard path == "/healthz" else { return .after(.seconds(2)) }
      checks += 1
      return checks == 1 ? .now : .fails(.timedOut, after: .milliseconds(300))
    }
    await phone.learnsItIsOffline()
    async let other: Void = phone.api.deleteItem(UUID())
    try await phone.api.deleteItem(Self.id)
    try await other
    #expect(checks == 2)
  }

  @Test func beingToldTheTokenIsOldIsAnAnswer() async throws {
    var tries = 0
    let phone = Phone { path in
      if path == "/healthz" { return .fails(.timedOut) }
      tries += 1
      return tries == 1 ? .now(status: 401) : .after(.milliseconds(1500))
    }
    await phone.learnsItIsOffline()
    phone.renewsItsSessionElsewhere()
    defer { Keychain.delete(phone.key) }
    try await phone.api.deleteItem(Self.id)
    #expect(tries == 2)
    #expect(!phone.asked.contains("/healthz"))
  }

  @Test func aNewListWithoutAnAnswerGetsTheNextChangeChecked() async {
    let phone = Phone { path in ["/healthz", "/lists"].contains(path) ? .fails(.timedOut) : .never }
    await #expect(throws: URLError.self) { try await phone.api.createList(name: "Later", rules: ListRules()) }
    let waited = await ContinuousClock().measure {
      await #expect(throws: APIError.noAnswer) { try await phone.api.setDone(Self.id, true) }
    }
    #expect(waited < .seconds(10))
  }

  @Test func anAnswerStillArrivingIsAnAnswer() async throws {
    let phone = Phone { path in
      switch path {
      case "/healthz": .fails(.timedOut)
      case "/ask/stream": .words(3, every: .milliseconds(300))
      default: .after(.milliseconds(1500))
      }
    }
    await phone.learnsItIsOffline()
    var words = 0
    for try await _ in phone.api.askStream("Which grinder?") {
      words += 1
      if words == 1 { phone.api.lastAnswer = ContinuousClock.now - .seconds(61) }
    }
    #expect(words == 3)
    try await phone.api.deleteItem(Self.id)
  }

  @Test func anythingAnsweredSinceMeansTheServerIsThere() async throws {
    let phone = Phone { path in
      switch path {
      case "/healthz": .fails(.timedOut, after: .milliseconds(800))
      case "/items/places": .after(.milliseconds(1200))
      default: .after(.seconds(2))
      }
    }
    await phone.learnsItIsOffline()
    async let places = phone.api.places()
    try await phone.api.deleteItem(Self.id)
    #expect(try await places.isEmpty)
  }

  @Test func theFirstChangeBackHomeJustWorks() async throws {
    let phone = Phone { _ in .now }
    await phone.learnsItIsOffline()
    try await phone.api.deleteItem(Self.id)
    #expect(!phone.api.isOffline)
    #expect(!phone.asked.contains("/healthz"))
  }

  @Test func nothingIsCheckedBeforeAReadHasFailed() async throws {
    let phone = Phone { _ in .after(.milliseconds(1500)) }
    try await phone.api.deleteItem(Self.id)
    #expect(!phone.asked.contains("/healthz"))
  }

  @Test func deletingWhatAnEarlierTryDeletedIsNotAnError() async throws {
    let gone = Phone { path in
      .now(status: 404, #"{"detail":"\#(path.hasPrefix("/lists") ? "List" : "Item") not found"}"#)
    }
    await gone.learnsItIsOffline()
    try await gone.api.deleteItem(Self.id)
    #expect(!gone.api.isOffline)
    try await gone.api.deleteList(Self.id)
    await #expect(throws: APIError.http(404, "Item not found")) { try await gone.api.setDone(Self.id, true) }
    let proxy = Phone { _ in .now(status: 404, #"{"detail":"Not Found"}"#) }
    await #expect(throws: APIError.http(404, "Not Found")) { try await proxy.api.deleteItem(Self.id) }
    let broken = Phone { _ in .now(status: 500) }
    await #expect(throws: APIError.http(500, "")) { try await broken.api.deleteItem(Self.id) }
  }

  @Test func everyWayOfNotAnsweringReadsTheSame() async {
    for code in [URLError.Code.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost] {
      let phone = Phone { _ in .fails(code) }
      await #expect(throws: APIError.noAnswer) { try await phone.api.setDone(Self.id, true) }
    }
    let airplane = Phone { _ in .fails(.notConnectedToInternet) }
    await #expect(throws: URLError.self) { try await airplane.api.setDone(Self.id, true) }
  }

  @Test func askingUploadingSharingAndSigningInAreLeftAlone() {
    for path in ["/items/x/done", "/items/x", "/items/x/reminder", "/lists/x", "/search"] {
      #expect(APIClient.checksServer(method: "PUT", path: path))
      #expect(!APIClient.checksServer(method: "GET", path: path))
    }
    for path in [
      "/ask/stream", "/ingest", "/ingest/file", "/chats/x", "/auth/session/refresh", "/auth/signin", "/auth/signout",
      "/auth/me", "/ai/keys/x", "/devices/register", "/wiki/x/corrections", "/lists",
    ] {
      #expect(!APIClient.checksServer(method: "POST", path: path))
    }
    #expect(APIClient.checksServer(method: "POST", path: "/lists/preview"))
  }

  @Test func aChangeThatFailsSaysWhy() async throws {
    let (signedOut, updateRequired) = (SessionStore.shared.onSignedOut, APIClient.shared.onUpdateRequired)
    defer { (SessionStore.shared.onSignedOut, APIClient.shared.onUpdateRequired) = (signedOut, updateRequired) }
    let app = AppModel()
    app.attempt { throw APIError.noAnswer }
    for _ in 1...400 where app.toast == nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(app.toast?.message == "Memory Dump didn’t answer. Check your connection and try again.")
    #expect(app.toast?.ok == false)
  }
}

private final class Phone {
  enum Answer {
    case after(Duration, status: Int = 200, body: String = "[]")
    case fails(URLError.Code, after: Duration = .zero)
    case never
    case words(Int, every: Duration)

    static let now = Answer.after(.zero)
    static func now(status: Int, _ body: String = "[]") -> Answer { .after(.zero, status: status, body: body) }
  }

  static var all: [String: Phone] = [:]

  let api: APIClient
  let key: String
  private(set) var asked: [String] = []
  private let answer: (String) -> Answer
  private var reachable = true
  private let name = UUID().uuidString
  private let user = User(id: UUID(), email: "e@x.com", displayName: nil, createdAt: .now)

  init(_ answer: @escaping (String) -> Answer) {
    self.answer = answer
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PhoneConnection.self]
    config.httpAdditionalHeaders = [PhoneConnection.header: name]
    key = "test-away-\(name)"
    let store = SessionStore(key: key)
    let saves = SavedResponses(root: FileManager.default.temporaryDirectory.appending(path: "away-\(name)"))
    api = APIClient(saves: saves, store: store, http: URLSession(configuration: config))
    store.save(Session(accessToken: "a", refreshToken: "r", user: user))
    Keychain.delete(key)  // the store keeps its copy in memory
    Self.all[name] = self
  }

  func learnsItIsOffline() async {
    reachable = false
    _ = try? await api.tags()
    #expect(api.isOffline)
    reachable = true
    asked = []
  }

  func renewsItsSessionElsewhere() {
    SessionStore(key: key).save(Session(accessToken: "b", refreshToken: "s", user: user))
  }

  func reply(to url: URL) -> Answer {
    let path = String(url.path().trimmingPrefix("/v1"))
    asked.append(path)
    return reachable ? answer(path) : .fails(.cannotConnectToHost)
  }
}

private nonisolated final class PhoneConnection: URLProtocol {
  static let header = "X-Test-Phone"

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    nonisolated(unsafe) let connection = self
    Task { @MainActor in await connection.reply() }
  }

  @MainActor private func reply() async {
    let url = request.url!, phone = Phone.all[request.value(forHTTPHeaderField: Self.header)!]!
    switch phone.reply(to: url) {
    case .after(let wait, let status, let body):
      try? await Task.sleep(for: wait)
      send(url, status, Data(body.utf8))
      client?.urlProtocolDidFinishLoading(self)
    case .fails(let code, let wait):
      try? await Task.sleep(for: wait)
      client?.urlProtocol(self, didFailWithError: URLError(code))
    case .never: break
    case .words(let count, let pause):
      send(url, 200, Data())
      for _ in 1...count {
        try? await Task.sleep(for: pause)
        client?.urlProtocol(self, didLoad: Data("event: token\ndata: {\"text\":\"The\"}\n\n".utf8))
      }
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  private func send(_ url: URL, _ status: Int, _ body: Data) {
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body)
  }
}
