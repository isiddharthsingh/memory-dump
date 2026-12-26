import Foundation
import Observation

@Observable
final class APIClient {
  static let shared = APIClient()
  static let saved = APIClient(savedOnly: true)

  static let session = makeSession()
  /// A session opens at most six connections to a server, and pictures can hold
  /// them all while someone waits for a save to open.
  static let pictures = makeSession()

  /// URLSession's own URLCache would answer a conditional GET's 304 with its copy
  /// instead of passing it on.
  private static func makeSession() -> URLSession {
    let config = URLSessionConfiguration.default
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
  }

  static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"

  private(set) var isOffline = false
  private(set) var updateRequired: String?
  var onUpdateRequired: ((String) -> Void)?

  let saves: SavedResponses
  let store: SessionStore
  private let savedOnly: Bool
  private let http: URLSession
  private let decoder = JSONDecoder.api

  init(
    savedOnly: Bool = false, saves: SavedResponses = .shared, store: SessionStore = .shared,
    http: URLSession = APIClient.session
  ) {
    self.savedOnly = savedOnly
    self.saves = saves
    self.store = store
    self.http = http
  }

  func listItems(
    limit: Int? = nil, before: UUID? = nil, status: ItemStatus? = nil, tag: String? = nil,
    source: String? = nil, kind: String? = nil, done: Bool? = nil, reminder: Bool? = nil,
    list: UUID? = nil, saves: Bool = true
  ) async throws -> [ItemSummary] {
    let query: [String: String?] = [
      "limit": limit.map(String.init), "before": before?.lower, "status": status?.rawValue,
      "tag": tag, "source": source, "kind": kind, "done": done.map { $0 ? "true" : "false" },
      "reminder": reminder.map { $0 ? "true" : "false" }, "list": list?.lower,
    ]
    return try await send("/items", query: query, saves: saves)
  }

  func setReminder(_ id: UUID, at: Date?) async throws -> ItemDetail {
    try await send(
      "/items/\(id.lower)/reminder", method: "PUT", body: ["at": at?.ISO8601Format()],
      saveAs: "/items/\(id.lower)")
  }

  func progress(kind: String) async throws -> KindProgress {
    try await send("/items/progress", query: ["kind": kind])
  }

  func busyCount() async throws -> Int {
    let busy: BusyCount = try await send("/items/busy", saves: false)
    return busy.count
  }

  func lists() async throws -> [SmartList] {
    try await send("/lists")
  }

  func createList(name: String, rules: ListRules) async throws -> SmartList {
    try await send("/lists", method: "POST", body: ListBody(name: name, rules: rules))
  }

  func updateList(_ id: UUID, name: String, rules: ListRules) async throws -> SmartList {
    try await send("/lists/\(id.lower)", method: "PUT", body: ListBody(name: name, rules: rules))
  }

  func deleteList(_ id: UUID) async throws {
    _ = try await data("/lists/\(id.lower)", method: "DELETE")
  }

  func previewList(_ rules: ListRules) async throws -> ListPreview {
    try await send("/lists/preview", method: "POST", body: rules)
  }

  func forgetLatestBrief() {
    forget("/briefs/latest")
  }

  func latestBrief() async throws -> Brief {
    try await send("/briefs/latest")
  }

  func todaysLine(day: String) async throws -> TodaysLine {
    try await send("/lines/today", query: ["day": day])
  }

  func forgetTodaysLine(day: String) {
    forget("/lines/today", query: ["day": day])
  }

  func hideLine(_ id: UUID) async throws {
    _ = try await data("/lines/\(id.lower)/hide", method: "POST")
  }

  func libraryPage(limit: Int) async throws -> (items: [ItemSummary], count: Int?) {
    let user = store.current()?.user.id
    let (data, response) = try await data("/items", query: ["limit": String(limit)])
    let items = try decoder.decode([ItemSummary].self, from: data)
    guard let user else { return (items, nil) }
    guard let response else {
      let saved = saves.read(Self.itemCountKey, user: user)
      return (
        await saves.withoutDeleted(items, user: user), saved.flatMap { Int(String(decoding: $0, as: UTF8.self)) })
    }
    let count = response.value(forHTTPHeaderField: "X-Item-Count").flatMap { Int($0) }
    if let count, isStillSignedIn(user) {
      saves.write(Data(String(count).utf8), Self.itemCountKey, user: user)
    }
    return (items, count)
  }

  private static let itemCountKey = "item-count"

  func libraryRows(limit: Int, after last: ItemSummary?) async throws -> [ItemSummary] {
    guard let last, let user = store.current()?.user.id, saves.hasLibrary(user: user) else {
      return try await listItems(limit: limit, before: last?.id)
    }
    do {
      return try await listItems(limit: limit, before: last.id, saves: false)
    } catch let error where error.isUnreachable {
      guard let rows = await saves.libraryPage(after: last, limit: limit, user: user) else { throw error }
      return rows
    }
  }

  func places() async throws -> [SavedPlace] {
    try await send("/items/places")
  }

  func setDone(_ id: UUID, _ done: Bool) async throws -> ItemDetail {
    try await send(
      "/items/\(id.lower)/done", method: "PUT", body: ["done": done], saveAs: "/items/\(id.lower)")
  }

  func itemChanges(since: String?) async throws -> ItemChanges {
    try await send("/items/changes", query: ["since": since], saves: false)
  }

  func item(_ id: UUID) async throws -> ItemDetail {
    try await send("/items/\(id.lower)")
  }

  /// Saves the whole answer but reads only its row, so details this build can't decode don't fail it.
  func itemRow(_ id: UUID) async throws -> ItemSummary {
    try await send("/items/\(id.lower)")
  }

  func retryItem(_ id: UUID) async throws -> ItemDetail {
    try await send("/items/\(id.lower)/retry", method: "POST", saveAs: "/items/\(id.lower)")
  }

  func updateNote(_ id: UUID, note: String?) async throws -> ItemDetail {
    try await send(
      "/items/\(id.lower)", method: "PATCH", body: ["share_text": note], saveAs: "/items/\(id.lower)")
  }

  func deleteItem(_ id: UUID) async throws {
    let user = store.current()?.user.id
    _ = try await data("/items/\(id.lower)", method: "DELETE")
    forget("/items/\(id.lower)")
    guard let user, isStillSignedIn(user) else { return }
    saves.setDeletedSaves(saves.deletedSaves(user: user).union([id]), user: user)
  }

  /// Throws when the server can't be reached: the phone's copy may list deleted saves.
  func related(_ id: UUID) async throws -> RelatedResponse {
    let (data, response) = try await data("/items/\(id.lower)/related")
    guard savedOnly || response != nil else { throw URLError(.cannotConnectToHost) }
    return try decoder.decode(RelatedResponse.self, from: data)
  }

  func tags() async throws -> [TagCount] {
    let r: TagsResponse = try await send("/items/tags")
    return r.tags
  }

  static func thumbnailPath(_ item: UUID) -> String { "/items/\(item.lower)/thumbnail" }

  private static let pictureQueue = NewestFirstQueue<UUID>(atOnce: 6)

  func thumbnail(item: UUID) async throws -> (Data, HTTPURLResponse) {
    try await Self.pictureQueue.run(item) {
      try await authorized { token in
        try self.request(Self.thumbnailPath(item), token: token)
      } perform: { req in
        try await Self.pictures.data(for: req)
      }
    }
  }

  static func askAgainForThumbnail(item: UUID) {
    pictureQueue.askAgain(item)
  }

  /// URLRequest's timeout is the longest pause between bytes, not the whole upload.
  static let shareTimeout: TimeInterval = 10

  func ingest(_ url: URL, note: String?, picture: Data? = nil) async throws -> ItemSummary {
    let body = ["url": url.absoluteString, "share_text": note, "picture": picture?.base64EncodedString()]
    let r: IngestResponse = try await send(
      "/ingest", method: "POST", body: body, timeout: Self.shareTimeout)
    return r.item
  }

  func ingestFile(
    at file: URL, name: String, mimeType: String, note: String?, idempotencyKey: String? = nil
  ) async throws -> ItemSummary {
    let boundary = "memorydump-\(UUID().uuidString)"
    let body = try Multipart.write(
      file: file, name: name, mimeType: mimeType, note: note, boundary: boundary)
    defer { try? FileManager.default.removeItem(at: body) }
    let (data, _) = try await authorized { token in
      var req = try self.request("/ingest/file", method: "POST", token: token, timeout: Self.shareTimeout)
      req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
      if let idempotencyKey { req.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
      return req
    } perform: { req in
      try await self.http.upload(for: req, fromFile: body)
    }
    return try decoder.decode(IngestResponse.self, from: data).item
  }

  func search(_ q: String, limit: Int = 25) async throws -> [SearchHit] {
    let r: SearchResponse = try await send("/search", method: "POST", body: SearchBody(q: q, limit: limit))
    return r.hits
  }

  static let askStartTimeout: TimeInterval = 10

  func askStream(
    _ question: String, history: [ChatTurn] = [], scope: AskScope? = nil
  ) -> AsyncThrowingStream<AskEvent, Error> {
    let body = AskBody(question: question, earlier: history, scope: scope)
    return Self.events(startingWithin: Self.askStartTimeout) { started, yield in
      let (bytes, _) = try await self.authorized { token in
        var req = try self.request("/ask/stream", method: "POST", body: body, token: token)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        return req
      } perform: { req in
        try await self.http.bytes(for: req)
      } detail: { bytes in
        var text = ""
        for try await line in bytes.lines { text += line }
        return Data(text.utf8)
      }
      started()
      var parser = SSEParser()
      for try await line in bytes.lines {
        self.lastAnswer = .now
        if let event = try parser.feed(line) { yield(event) }
      }
    }
  }

  static func events(
    startingWithin seconds: TimeInterval,
    _ work: @escaping (_ started: () -> Void, _ yield: (AskEvent) -> Void) async throws -> Void
  ) -> AsyncThrowingStream<AskEvent, Error> {
    AsyncThrowingStream { continuation in
      let deadline = Task {
        try await Task.sleep(for: .seconds(seconds))
        try Task.checkCancellation()
        continuation.finish(throwing: URLError(.timedOut))
      }
      let task = Task {
        do {
          try await work({ deadline.cancel() }, { continuation.yield($0) })
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in
        task.cancel()
        deadline.cancel()
      }
    }
  }

  static let chatPageSize = 200

  func chats() async throws -> [ChatSummary] {
    try await Self.everyPage(limit: Self.chatPageSize) { before in
      try await self.send("/chats", query: Self.chatsQuery(before: before))
    }
  }

  func chat(_ id: UUID) async throws -> Chat {
    try await send("/chats/\(id.lower)")
  }

  func saveChat(_ chat: Chat) async throws -> ChatSummary {
    let user = store.current()?.user.id
    let saved: ChatSummary = try await send(
      "/chats/\(chat.id.lower)", method: "PUT",
      body: ChatBody(turns: chat.turns, version: chat.version ?? 0))
    if let user, isStillSignedIn(user) { saves.keep(chat, as: saved, user: user) }
    return saved
  }

  func deleteChat(_ id: UUID) async throws {
    _ = try await data("/chats/\(id.lower)", method: "DELETE")
    forget("/chats/\(id.lower)")
  }

  static let wikiLimit = 100

  func wiki(limit: Int) async throws -> [TopicPageSummary] {
    try await send("/wiki", query: ["limit": String(limit)])
  }

  func wikiPage(_ slug: String) async throws -> TopicPageDetail {
    try await send("/wiki/\(slug)")
  }

  func addCorrection(_ slug: String, text: String) async throws -> TopicPageDetail {
    try await send(
      "/wiki/\(slug)/corrections", method: "POST", body: ["text": text], saveAs: "/wiki/\(slug)")
  }

  func removeCorrection(_ slug: String, id: UUID) async throws -> TopicPageDetail {
    try await send(
      "/wiki/\(slug)/corrections/\(id.lower)", method: "DELETE", saveAs: "/wiki/\(slug)")
  }

  func aiSettings() async throws -> AISettings {
    try await send("/ai")
  }

  func saveKey(provider: String, key: String, region: String?) async throws -> AISettings {
    try await send(
      "/ai/keys/\(provider)", method: "PUT", body: ["key": key, "region": region], saveAs: "/ai")
  }

  func removeKey(provider: String) async throws -> AISettings {
    try await send("/ai/keys/\(provider)", method: "DELETE", saveAs: "/ai")
  }

  func useProvider(_ provider: String?) async throws -> AISettings {
    try await send(
      "/ai/provider", method: "PUT", body: ["provider": provider], saveAs: "/ai")
  }

  func setSpendLimit(_ limit: Double?) async throws -> AISettings {
    try await send("/ai/limit", method: "PUT", body: ["limit": limit], saveAs: "/ai")
  }

  func setModels(
    provider: String, analysis: String, synthesis: String, ask: String
  ) async throws -> AISettings {
    try await send(
      "/ai/models/\(provider)", method: "PUT",
      body: ["analysis": analysis, "synthesis": synthesis, "ask": ask], saveAs: "/ai")
  }

  private static let exports = FileManager.default.temporaryDirectory.appending(path: "export")

  static func forgetExports() {
    try? FileManager.default.removeItem(at: exports)
  }

  func exportObsidian() async throws -> URL {
    let (downloaded, resp) = try await authorized { token in
      try self.request(
        "/export/obsidian", query: ["tz": TimeZone.current.identifier], token: token, timeout: 120)
    } perform: { req in
      try await self.http.download(for: req)
    }
    Self.forgetExports()
    try FileManager.default.createDirectory(at: Self.exports, withIntermediateDirectories: true)
    let file = Self.exports.appending(path: resp.suggestedFilename ?? "memory-dump.zip")
    try FileManager.default.moveItem(at: downloaded, to: file)
    return file
  }

  func signOut() async throws {
    _ = try await data("/auth/signout", method: "POST")
  }

  func deleteAccount() async throws {
    _ = try await data("/auth/me", method: "DELETE")
  }

  func profile(timeout: TimeInterval? = nil) async throws -> User {
    try await send("/auth/me", saves: false, timeout: timeout)
  }

  func updateProfile(name: String?, phone: String?) async throws -> User {
    try await send("/auth/me", method: "PATCH", body: ["name": name, "phone": phone])
  }

  func setAIConsent(_ consent: Bool) async throws -> User {
    try await send("/auth/me/ai-consent", method: consent ? "PUT" : "DELETE")
  }

  func registerDevice(token: String, apnsEnv: String) async throws {
    let _: DeviceResponse = try await send(
      "/devices/register", method: "POST",
      body: ["push_token": token, "apns_env": apnsEnv, "platform": "ios"])
  }

  func unregisterDevice(token: String) async throws {
    _ = try await data("/devices/\(token)", method: "DELETE", timeout: 10)
  }

  func health() async -> Bool {
    guard let req = try? request("/healthz", token: nil),
      let result = try? await http.data(for: req)
    else { return false }
    return (result.1 as? HTTPURLResponse)?.statusCode == 200
  }

  private struct SearchBody: Encodable {
    let q: String
    let limit: Int
  }

  private struct ChatBody: Encodable {
    let turns: [ChatTurn]
    let version: Int
  }

  private struct ListBody: Encodable {
    let name: String
    let rules: ListRules

    func encode(to encoder: Encoder) throws {
      try rules.encode(to: encoder)
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(name, forKey: .name)
    }

    enum CodingKeys: String, CodingKey { case name }
  }

  private func send<T: Decodable>(
    _ path: String, method: String = "GET", query: [String: String?] = [:],
    body: (any Encodable)? = nil, saveAs: String? = nil, saves: Bool = true,
    timeout: TimeInterval? = nil
  ) async throws -> T {
    let (data, _) = try await data(
      path, method: method, query: query, body: body, saveAs: saveAs, saves: saves,
      timeout: timeout)
    return try decoder.decode(T.self, from: data)
  }

  private func data(
    _ path: String, method: String = "GET", query: [String: String?] = [:],
    body: (any Encodable)? = nil, saveAs: String? = nil, saves keep: Bool = true,
    timeout: TimeInterval? = nil
  ) async throws -> (Data, HTTPURLResponse?) {
    let isRead = method == "GET"
    let isChecked = Self.checksServer(method: method, path: path)
    let key = keep ? (isRead ? Self.savedKey(path, query) : saveAs) : nil
    let user = store.current()?.user.id
    if savedOnly {
      guard isRead, let key, let user, let saved = saves.read(key, user: user) else {
        throw APIError.notSaved
      }
      return (saved, nil)
    }
    var cached: (data: Data, etag: String)?
    if isRead, let key, let user { cached = saves.conditional(key, user: user) }
    do {
      let (data, resp) = try await authorized { token in
        var req = try self.request(
          path, method: method, query: query, body: body, token: token, timeout: timeout)
        if let cached { req.setValue(cached.etag, forHTTPHeaderField: "If-None-Match") }
        return req
      } perform: { req in
        let isLongChange = !isRead && req.timeoutInterval > Self.localFallbackTimeout
        if isLongChange { self.changesWaiting += 1 }
        defer { if isLongChange { self.changesWaiting -= 1 } }
        let answer = try await isChecked ? self.answer(to: req) : self.http.data(for: req)
        self.lastAnswer = .now  // a 401 too, before the request goes out again
        return answer
      }
      isOffline = false
      if resp.statusCode == 304, let cached { return (cached.data, resp) }
      if let key, let user, isStillSignedIn(user) {
        saves.write(data, key, user: user, etag: resp.value(forHTTPHeaderField: "ETag"))
      }
      return (data, resp)
    } catch let error where method == "DELETE" && error.isAlreadyDeleted {
      // An earlier try got through and only its answer was lost.
      isOffline = false
      return (Data(), nil)
    } catch let error where error.isUnreachable {
      if isRead { isOffline = true }
      if isRead, let key, let user, let saved = saves.read(key, user: user) { return (saved, nil) }
      // A new list isn't checked, but one without an answer says as much about the server.
      guard isChecked || (!isRead && path == "/lists"), Self.isNoAnswer(error) else { throw error }
      changeUnanswered = true
      throw isChecked ? APIError.noAnswer : error
    }
  }

  /// Not a new list or a wiki correction: sent again, there would be two.
  static func checksServer(method: String, path: String) -> Bool {
    method != "GET" && !(method == "POST" && path == "/lists")
      && ["/items/", "/lists", "/lines/", "/search"].contains(where: path.hasPrefix)
  }

  private func answer(to change: URLRequest) async throws -> (Data, URLResponse) {
    try await withThrowingTaskGroup(of: (Data, URLResponse)?.self) { group in
      defer { group.cancelAll() }
      group.addTask { try await self.http.data(for: change) }
      group.addTask {
        if await self.isServerGone() { throw APIError.noAnswer }
        return nil
      }
      while let answer = try await group.next() {
        if let answer { return answer }
      }
      throw APIError.noAnswer
    }
  }

  private static func isNoAnswer(_ error: Error) -> Bool {
    if let error = error as? URLError { return unanswered.contains(error.code) }
    return error as? APIError == .noAnswer
  }

  private static let unanswered: Set<URLError.Code> = [
    .timedOut, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .networkConnectionLost,
  ]
  /// Long enough for a phone that is just rejoining its network to find the server.
  private static let checkTimeout: TimeInterval = 9
  /// Its own connection, which pictures and slow answers can't hold up.
  @ObservationIgnored private lazy var checks = URLSession(configuration: http.configuration)

  @ObservationIgnored var lastAnswer: ContinuousClock.Instant?
  @ObservationIgnored private var waiting = 0
  @ObservationIgnored private var changesWaiting = 0
  @ObservationIgnored private var changeUnanswered = false

  /// Looks only once a read or an earlier change got no answer, and only when the server has been silent for
  /// a minute: on a link still full of pictures nobody waits for any more, it was silent for 39 s.
  /// A read still waiting can mean a slow link too: iOS ends one after 10 s of silence. Another change
  /// can't: iOS gives it a minute.
  private func isServerGone() async -> Bool {
    guard let check = try? request("/healthz", token: nil, timeout: Self.checkTimeout) else { return false }
    while (try? await Task.sleep(for: .seconds(1))) != nil {
      guard isOffline || changeUnanswered, isSilent else { continue }
      if (try? await checks.data(for: check)) != nil {
        lastAnswer = .now
        return false
      }
      if waiting == changesWaiting, isSilent, !Task.isCancelled { return true }
    }
    return false
  }

  private var isSilent: Bool {
    lastAnswer.map { $0.duration(to: .now) > .seconds(60) } ?? true
  }

  static func everyPage<T: Identifiable>(
    limit: Int, _ page: (UUID?) async throws -> [T]
  ) async throws -> [T] where T.ID == UUID {
    var restarts = 0
    while true {
      do {
        var rows: [T] = []
        var before: UUID?
        while true {
          let next = try await page(before)
          rows += next
          guard next.count == limit, let last = next.last else { break }
          before = last.id
        }
        var seen = Set<UUID>()
        return rows.filter { seen.insert($0.id).inserted }
      } catch let error where error.isUnknownCursor && restarts < 3 {
        restarts += 1
      }
    }
  }

  func checkBuildAgain() {
    updateRequired = nil
  }

  static func savedKey(_ path: String, _ query: [String: String?]) -> String {
    let items = queryItems(query)
    guard !items.isEmpty else { return path }
    return path + "?" + items.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
  }

  private func isStillSignedIn(_ user: UUID) -> Bool {
    store.current()?.user.id == user
  }

  private func forget(_ path: String, query: [String: String?] = [:]) {
    guard let user = store.current()?.user.id else { return }
    saves.remove(Self.savedKey(path, query), user: user)
  }

  private static func queryItems(_ query: [String: String?]) -> [URLQueryItem] {
    query.compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }
      .sorted { $0.name < $1.name }
  }

  func authorized<R>(
    _ make: (String) throws -> URLRequest,
    perform: (URLRequest) async throws -> (R, URLResponse),
    detail: (R) async throws -> Data = { $0 as? Data ?? Data() }
  ) async throws -> (R, HTTPURLResponse) {
    waiting += 1
    defer { waiting -= 1 }
    guard !savedOnly else { throw APIError.notSaved }
    if let updateRequired { throw APIError.updateRequired(updateRequired) }
    guard var session = store.current() else { throw APIError.signedOut }
    var (result, resp) = try await perform(make(session.accessToken))
    store.keepReplacement(in: resp, sentWith: session)
    // Twice, because the tokens the other process wrote can have expired too.
    for _ in 0..<2 where (resp as? HTTPURLResponse)?.statusCode == 401 {
      session = try await store.refresh(after: session)
      (result, resp) = try await perform(make(session.accessToken))
      store.keepReplacement(in: resp, sentWith: session)
    }
    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
    lastAnswer = .now
    changeUnanswered = false
    guard let http = resp as? HTTPURLResponse, (200..<300).contains(status) || status == 304 else {
      if status == 401 {
        store.expire(session)
        throw APIError.signedOut
      }
      let error = APIError(status: status, body: try await detail(result), response: resp as? HTTPURLResponse)
      if case .updateRequired(let message) = error, updateRequired == nil {
        updateRequired = message
        onUpdateRequired?(error.localizedDescription)
      }
      throw error
    }
    return (result, http)
  }

  private static let unversioned: Set<String> = [
    "/auth/signin", "/auth/signup", "/auth/signout", "/auth/session/refresh", "/healthz",
  ]

  static func route(_ path: String) -> String {
    unversioned.contains(path) ? path : "/v1" + path
  }

  private static let localFallbackTimeout: TimeInterval = 10

  private static func hasLocalFallback(method: String, path: String) -> Bool {
    method == "GET" || path.hasPrefix("/chats/")
  }

  func request(
    _ path: String, method: String = "GET", query: [String: String?] = [:],
    body: (any Encodable)? = nil, token: String?, timeout: TimeInterval? = nil
  ) throws -> URLRequest {
    var url = Server.url.appending(path: Self.route(path))
    let items = Self.queryItems(query)
    if !items.isEmpty { url.append(queryItems: items) }
    var req = URLRequest(url: url)
    req.httpMethod = method
    req.setValue(Self.build, forHTTPHeaderField: "X-App-Build")
    if let timeout {
      req.timeoutInterval = timeout
    } else if Self.hasLocalFallback(method: method, path: path) {
      req.timeoutInterval = Self.localFallbackTimeout
    }
    if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let body {
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try JSONEncoder().encode(body)
    }
    return req
  }
}
