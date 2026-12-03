import Foundation
import Observation

/// The backend API, under /v1. Every authorized call adds the access token,
/// and after a 401 refreshes it once (see SessionStore.refresh) and tries again.
///
/// Every GET's answer is saved for the signed-in account (SavedResponses).
/// When the server can't be reached, a GET returns that saved copy instead.
/// A copy saved with an ETag is sent as If-None-Match, and a 304 returns it.
@Observable
final class APIClient {
  static let shared = APIClient()
  /// Reads only the saved copies, never the network, so a screen can show
  /// them before the server answers. Throws APIError.notSaved when there's none.
  static let saved = APIClient(savedOnly: true)

  /// No URLCache: SavedResponses is the cache, and URLSession's own would
  /// answer a conditional GET's 304 with its copy instead of passing it on.
  static let session: URLSession = {
    let config = URLSessionConfiguration.default
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
  }()

  /// This build's CFBundleVersion, sent as X-App-Build with every request.
  static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"

  /// The last request couldn't reach the server, so reads are saved copies.
  private(set) var isOffline = false
  /// What a 426 said: the server no longer takes this build. Every request
  /// fails with it, without going out, until `checkBuildAgain()`.
  private(set) var updateRequired: String?
  /// Called once when a 426 sets `updateRequired`. The app asks for an update.
  var onUpdateRequired: ((String) -> Void)?

  private let savedOnly: Bool
  private let saves = SavedResponses.shared
  private let store = SessionStore.shared
  private let http = APIClient.session
  private let decoder = JSONDecoder.api

  private init(savedOnly: Bool = false) {
    self.savedOnly = savedOnly
  }

  // MARK: Items

  /// Newest first. `before` is the last item of the previous page. With
  /// `saves: false` it is the server's answer or an error, never a saved copy.
  func listItems(
    limit: Int? = nil, before: UUID? = nil, status: String? = nil, tag: String? = nil,
    source: String? = nil, kind: String? = nil, done: Bool? = nil, reminder: Bool? = nil,
    list: UUID? = nil, saves: Bool = true
  ) async throws -> [ItemSummary] {
    let query: [String: String?] = [
      "limit": limit.map(String.init), "before": before?.lower, "status": status,
      "tag": tag, "source": source, "kind": kind, "done": done.map { $0 ? "true" : "false" },
      "reminder": reminder.map { $0 ? "true" : "false" }, "list": list?.lower,
    ]
    return try await send("/items", query: query, saves: saves)
  }

  /// When to be reminded of the item; nil clears the reminder.
  func setReminder(_ id: UUID, at: Date?) async throws -> ItemDetail {
    try await send(
      "/items/\(id.lower)/reminder", method: "PUT", body: ReminderBody(at: at?.ISO8601Format()),
      saveAs: "/items/\(id.lower)")
  }

  /// How many ready saves of a kind there are and how many are done.
  func progress(kind: String) async throws -> KindProgress {
    try await send("/items/progress", query: ["kind": kind])
  }

  // MARK: Lists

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

  /// How many saves these rules would hold, and the newest few. Not saved.
  func previewList(_ rules: ListRules) async throws -> ListPreview {
    try await send("/lists/preview", method: "POST", body: rules)
  }

  // MARK: The week

  /// Drops the saved copy of the week's page, which names a save just deleted.
  func forgetLatestBrief() {
    forget("/briefs/latest")
  }

  /// The newest Sunday page; APIError 404 when none has been written yet.
  func latestBrief() async throws -> Brief {
    try await send("/briefs/latest")
  }

  /// The Library's first page with no filter, and how many items there are
  /// (X-Item-Count). Saved as `listItems(limit:)`; a saved copy keeps no
  /// headers, so the count the last answer carried is kept beside it.
  func libraryPage(limit: Int) async throws -> (items: [ItemSummary], count: Int?) {
    let user = store.current()?.user.id
    let (data, response) = try await data("/items", query: ["limit": String(limit)])
    let items = try decoder.decode([ItemSummary].self, from: data)
    guard let user else { return (items, nil) }
    guard let response else {
      let saved = saves.read(Self.itemCountKey, user: user)
      return (items, saved.flatMap { Int(String(decoding: $0, as: UTF8.self)) })
    }
    let count = response.value(forHTTPHeaderField: "X-Item-Count").flatMap { Int($0) }
    // Not if the account signed out while this was on its way.
    if let count, store.current()?.user.id == user {
      saves.write(Data(String(count).utf8), Self.itemCountKey, user: user)
    }
    return (items, count)
  }

  private static let itemCountKey = "item-count"

  /// Every place the saved items name, newest item first, for the map.
  func places() async throws -> [SavedPlace] {
    try await send("/items/places")
  }

  /// Marks the item done (been there, made it, bought it) or not done.
  func setDone(_ id: UUID, _ done: Bool) async throws -> ItemDetail {
    try await send(
      "/items/\(id.lower)/done", method: "PUT", body: ["done": done], saveAs: "/items/\(id.lower)")
  }

  /// What changed since the `until` of the last call; nil `since` the first time.
  /// Not saved: each answer is good for one sync.
  func itemChanges(since: String?) async throws -> ItemChanges {
    try await send("/items/changes", query: ["since": since], saves: false)
  }

  func item(_ id: UUID) async throws -> ItemDetail {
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
    _ = try await data("/items/\(id.lower)", method: "DELETE")
    forget("/items/\(id.lower)")
  }

  func related(_ id: UUID) async throws -> RelatedResponse {
    try await send("/items/\(id.lower)/related")
  }

  func tags() async throws -> [TagCount] {
    let r: TagsResponse = try await send("/items/tags")
    return r.tags
  }

  /// The thumbnail the server keeps for an uploaded image or PDF, at its
  /// `thumbnail_url`. Not saved here: ImageCache keeps it with the others.
  func thumbnail(_ path: String) async throws -> (Data, HTTPURLResponse) {
    try await authorized { token in
      try self.request(path, token: token)
    } perform: { req in
      try await self.http.data(for: req)
    }
  }

  // MARK: Ingest

  /// A share waits in the queue when the server doesn't answer, so it gives up
  /// as soon as a read does rather than after the default minute. For an
  /// upload this is the longest pause between bytes, not the whole upload.
  static let shareTimeout: TimeInterval = 10

  func ingest(_ url: URL, note: String?) async throws -> ItemSummary {
    let r: IngestResponse = try await send(
      "/ingest", method: "POST", body: ["url": url.absoluteString, "share_text": note],
      timeout: Self.shareTimeout)
    return r.item
  }

  /// Multipart upload streamed from disk, so a large PDF never sits in memory.
  /// The server keeps `idempotencyKey` with the item, so sending the same
  /// upload again after a timeout returns that item instead of a second one.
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

  // MARK: Search and Ask

  func search(_ q: String, limit: Int = 25) async throws -> [SearchHit] {
    let r: SearchResponse = try await send("/search", method: "POST", body: SearchBody(q: q, limit: limit))
    return r.hits
  }

  /// How long `/ask/stream` gets to start answering: to send its response
  /// headers, after a token refresh when one is needed. The server sends
  /// them before it searches or asks a model, so none by then means it isn't
  /// there. The request's own timeout is how long an answer under way may go
  /// quiet, and has to stay the default minute.
  static let askStartTimeout: TimeInterval = 10

  /// `/ask/stream` as events. Cancel the consuming task to stop the request.
  /// `history` is the chat's turns before this question (see AskBody); a
  /// `scope` answers from that item or topic only, and is a 404 once it's gone.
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
        if let event = try parser.feed(line) { yield(event) }
      }
    }
  }

  /// The events `work` yields, as a stream that fails with a timeout when
  /// `work` hasn't called `started` within `seconds`, and stops `work` then
  /// or when its consumer is cancelled. Once started it takes as long as it takes.
  static func events(
    startingWithin seconds: TimeInterval,
    _ work: @escaping (_ started: () -> Void, _ yield: (AskEvent) -> Void) async throws -> Void
  ) -> AsyncThrowingStream<AskEvent, Error> {
    AsyncThrowingStream { continuation in
      let deadline = Task {
        try await Task.sleep(for: .seconds(seconds))
        // The start can come as the time runs out, ahead of this in the queue.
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

  // MARK: Chats

  static let chatPageSize = 200

  /// Every chat, most recently changed first, read a page at a time.
  func chats() async throws -> [ChatSummary] {
    try await Self.everyPage(limit: Self.chatPageSize) { before in
      try await self.send("/chats", query: Self.chatsQuery(before: before))
    }
  }

  func chat(_ id: UUID) async throws -> Chat {
    try await send("/chats/\(id.lower)")
  }

  /// Creates or replaces the chat; the app picks the id. `chat.version` is the
  /// server's version this copy was built on (0 for a new chat); a 409 means
  /// another device saved it since. The answer carries the new version, and
  /// the chat is kept as its saved copy at that version.
  func saveChat(_ chat: Chat) async throws -> ChatSummary {
    let user = store.current()?.user.id
    let saved: ChatSummary = try await send(
      "/chats/\(chat.id.lower)", method: "PUT",
      body: ChatBody(turns: chat.turns, version: chat.version ?? 0))
    // Not if the account signed out while this was on its way.
    if let user, store.current()?.user.id == user { saves.keep(chat, as: saved, user: user) }
    return saved
  }

  func deleteChat(_ id: UUID) async throws {
    _ = try await data("/chats/\(id.lower)", method: "DELETE")
    forget("/chats/\(id.lower)")
  }

  // MARK: Wiki

  func wiki() async throws -> [TopicPageSummary] {
    try await send("/wiki")
  }

  func wikiPage(_ slug: String) async throws -> TopicPageDetail {
    try await send("/wiki/\(slug)")
  }

  /// Tells the server what the page gets wrong. It keeps the correction with
  /// the page and rewrites the page in the background.
  func addCorrection(_ slug: String, text: String) async throws -> TopicPageDetail {
    try await send(
      "/wiki/\(slug)/corrections", method: "POST", body: ["text": text], saveAs: "/wiki/\(slug)")
  }

  func removeCorrection(_ slug: String, id: UUID) async throws -> TopicPageDetail {
    try await send(
      "/wiki/\(slug)/corrections/\(id.lower)", method: "DELETE", saveAs: "/wiki/\(slug)")
  }

  // MARK: Models & usage

  /// Whose models work for this account, its saved keys and the month's spend.
  func aiSettings() async throws -> AISettings {
    try await send("/ai")
  }

  /// The server checks the key with the provider, keeps it and starts using
  /// it. A key the provider refuses is a 422 whose detail says so. A nil
  /// `region` goes out as null (a dictionary's nil does).
  func saveKey(provider: String, key: String, region: String?) async throws -> AISettings {
    try await send(
      "/ai/keys/\(provider)", method: "PUT", body: ["key": key, "region": region], saveAs: "/ai")
  }

  func removeKey(provider: String) async throws -> AISettings {
    try await send("/ai/keys/\(provider)", method: "DELETE", saveAs: "/ai")
  }

  /// Uses the key saved for that provider, or Memory Dump's own models for nil.
  func useProvider(_ provider: String?) async throws -> AISettings {
    try await send(
      "/ai/provider", method: "PUT", body: AISettings.ProviderBody(provider: provider), saveAs: "/ai")
  }

  /// The most the user's own keys may spend in a month, in USD; nil for no limit.
  func setSpendLimit(_ limit: Double?) async throws -> AISettings {
    try await send("/ai/limit", method: "PUT", body: AISettings.LimitBody(limit: limit), saveAs: "/ai")
  }

  /// The provider's model for each job: reading saves, writing the wiki, answering.
  func setModels(
    provider: String, analysis: String, synthesis: String, ask: String
  ) async throws -> AISettings {
    try await send(
      "/ai/models/\(provider)", method: "PUT",
      body: ["analysis": analysis, "synthesis": synthesis, "ask": ask], saveAs: "/ai")
  }

  // MARK: Export

  /// Where an export waits for the share sheet.
  private static let exports = FileManager.default.temporaryDirectory.appending(path: "export")

  /// Removes the export left on the phone. It holds the whole library, so it
  /// goes with the account's other copies at sign-out.
  static func forgetExports() {
    try? FileManager.default.removeItem(at: exports)
  }

  /// Downloads the library as a zip of Markdown notes for an Obsidian vault,
  /// and returns where it was put. It replaces the export before it.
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

  // MARK: Account

  /// Ends this device's session on the server.
  func signOut() async throws {
    _ = try await data("/auth/signout", method: "POST")
  }

  func deleteAccount() async throws {
    _ = try await data("/auth/me", method: "DELETE")
  }

  /// The account as the server has it now. Kept off the disk: the session
  /// holds the copy the app shows.
  /// `timeout` for the share extension, which can't wait the default minute.
  func profile(timeout: TimeInterval? = nil) async throws -> User {
    try await send("/auth/me", saves: false, timeout: timeout)
  }

  /// Changes the name, the phone number or both. A nil one stays as it is (a
  /// dictionary's nil goes out as null); an empty phone removes the number.
  func updateProfile(name: String?, phone: String?) async throws -> User {
    try await send("/auth/me", method: "PATCH", body: ["name": name, "phone": phone])
  }

  /// Agrees to the account's content going to the AI services, or withdraws
  /// that. The answer is the account, with `ai_consent_at` set or null.
  func setAIConsent(_ consent: Bool) async throws -> User {
    try await send("/auth/me/ai-consent", method: consent ? "PUT" : "DELETE")
  }

  // MARK: Devices and health

  func registerDevice(token: String, apnsEnv: String) async throws {
    let _: DeviceResponse = try await send(
      "/devices/register", method: "POST",
      body: ["push_token": token, "apns_env": apnsEnv, "platform": "ios"])
  }

  /// Takes this phone's push token off the signed-in account, so its pushes
  /// stop coming here. A 204 whether or not the server had it. Short, since
  /// signing out waits on it.
  func unregisterDevice(token: String) async throws {
    _ = try await data("/devices/\(token)", method: "DELETE", timeout: 10)
  }

  /// `/healthz` is unauthenticated and outside /v1.
  func health() async -> Bool {
    guard let req = try? request("/healthz", token: nil),
      let result = try? await http.data(for: req)
    else { return false }
    return (result.1 as? HTTPURLResponse)?.statusCode == 200
  }

  // MARK: Core

  private struct SearchBody: Encodable {
    let q: String
    let limit: Int
  }

  private struct ChatBody: Encodable {
    let turns: [ChatTurn]
    let version: Int
  }

  /// `at` goes as null to clear the reminder, never left out.
  private struct ReminderBody: Encodable {
    let at: String?

    func encode(to encoder: Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(at, forKey: .at)
    }

    enum CodingKeys: String, CodingKey { case at }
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

  /// `saveAs` saves a write's answer as the copy of the GET at that path, for
  /// writes that answer with the thing they changed. `saves: false` keeps a
  /// GET's answer off the disk.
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

  /// The body, and the server's response when it answered (nil for a saved copy).
  private func data(
    _ path: String, method: String = "GET", query: [String: String?] = [:],
    body: (any Encodable)? = nil, saveAs: String? = nil, saves keep: Bool = true,
    timeout: TimeInterval? = nil
  ) async throws -> (Data, HTTPURLResponse?) {
    let isRead = method == "GET"
    let key = keep ? (isRead ? Self.savedKey(path, query) : saveAs) : nil
    let user = store.current()?.user.id
    if savedOnly {
      guard isRead, let key, let user, let saved = saves.read(key, user: user) else {
        throw APIError.notSaved
      }
      return (saved, nil)
    }
    // The copy a 304 stands for, and its ETag.
    var cached: (data: Data, etag: String)?
    if isRead, let key, let user, let etag = saves.etag(key, user: user),
      let data = saves.read(key, user: user)
    {
      cached = (data, etag)
    }
    do {
      let (data, resp) = try await authorized { token in
        var req = try self.request(
          path, method: method, query: query, body: body, token: token, timeout: timeout)
        if let cached { req.setValue(cached.etag, forHTTPHeaderField: "If-None-Match") }
        return req
      } perform: { req in
        try await self.http.data(for: req)
      }
      // Set only on a change: every set re-renders the views that show it.
      if isOffline { isOffline = false }
      // Unchanged since the saved copy; the server did answer, so not offline.
      if resp.statusCode == 304, let cached { return (cached.data, resp) }
      // Not if the account signed out while this was on its way.
      if let key, let user, store.current()?.user.id == user {
        saves.write(data, key, user: user, etag: resp.value(forHTTPHeaderField: "ETag"))
      }
      return (data, resp)
    } catch let error where error.isUnreachable {
      // Reads are what show saved copies; a write that fails changes none.
      if isRead, !isOffline { isOffline = true }
      // A read falls back to the saved copy; a write has to fail.
      if isRead, let key, let user, let saved = saves.read(key, user: user) { return (saved, nil) }
      throw error
    }
  }

  /// Every page of a list that pages by `before`, the id of the previous
  /// page's last row, until a short page. When that row is gone by the time
  /// the next page is asked for, starts again from the top (a few times).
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
        // A row that changed while paging can show up on two pages.
        var seen = Set<UUID>()
        return rows.filter { seen.insert($0.id).inserted }
      } catch let error where error.isUnknownCursor && restarts < 3 {
        restarts += 1
      }
    }
  }

  /// Lets requests out again after a 426, to find out whether the server
  /// still refuses this build.
  func checkBuildAgain() {
    updateRequired = nil
  }

  /// What a GET is saved under: its path and sorted query, without the server
  /// address or the /v1 prefix, so a new address or API version still finds
  /// the copies.
  static func savedKey(_ path: String, _ query: [String: String?]) -> String {
    let items = queryItems(query)
    guard !items.isEmpty else { return path }
    return path + "?" + items.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
  }

  /// Drops the saved copy of something deleted, so it can't be opened offline.
  private func forget(_ path: String) {
    guard let user = store.current()?.user.id else { return }
    saves.remove(Self.savedKey(path, [:]), user: user)
  }

  private static func queryItems(_ query: [String: String?]) -> [URLQueryItem] {
    query.compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }
      .sorted { $0.name < $1.name }
  }

  /// Builds the request with the current access token, and after a 401 builds it
  /// again with a refreshed one. Throws APIError for any other non-2xx but a
  /// 304, which only a request with If-None-Match gets.
  private func authorized<R>(
    _ make: (String) throws -> URLRequest,
    perform: (URLRequest) async throws -> (R, URLResponse),
    detail: (R) async throws -> Data = { $0 as? Data ?? Data() }
  ) async throws -> (R, HTTPURLResponse) {
    guard !savedOnly else { throw APIError.notSaved }
    if let updateRequired { throw APIError.updateRequired(updateRequired) }
    guard var session = store.current() else { throw APIError.signedOut }
    var (result, resp) = try await perform(make(session.accessToken))
    if (resp as? HTTPURLResponse)?.statusCode == 401 {
      session = try await store.refresh(after: session)
      (result, resp) = try await perform(make(session.accessToken))
    }
    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard let http = resp as? HTTPURLResponse, (200..<300).contains(status) || status == 304 else {
      if status == 401 {
        // Refused even with fresh tokens: the account behind the session is gone.
        store.expire()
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

  /// Outside the API's /v1: the routes SuperTokens serves itself, and the
  /// health check.
  private static let unversioned: Set<String> = [
    "/auth/signin", "/auth/signup", "/auth/signout", "/auth/session/refresh", "/healthz",
  ]

  /// Where a path is on the server. Callers and saved copies use the path
  /// without /v1.
  static func route(_ path: String) -> String {
    unversioned.contains(path) ? path : "/v1" + path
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
    // The server answers builds it no longer supports with 426.
    req.setValue(Self.build, forHTTPHeaderField: "X-App-Build")
    // A read has a saved copy to fall back on, so don't wait the default
    // minute on a server that's asleep or off the network. Nor does a chat's
    // save or delete: Ask sends them one after another, and a save that gets
    // no answer is kept on the phone and sent again.
    if let timeout {
      req.timeoutInterval = timeout
    } else if method == "GET" || path.hasPrefix("/chats/") {
      req.timeoutInterval = 10
    }
    if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let body {
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try JSONEncoder().encode(body)
    }
    return req
  }
}
