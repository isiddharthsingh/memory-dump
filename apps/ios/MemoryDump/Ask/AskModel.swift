import Foundation

struct AskBackend {
  var user: () -> UUID?
  var ask: (String, [ChatTurn], AskScope?) -> AsyncThrowingStream<AskEvent, Error>
  var chats: () async throws -> [ChatSummary]
  var chat: (UUID) async throws -> Chat
  var saveChat: (Chat) async throws -> ChatSummary
  var deleteChat: (UUID) async throws -> Void
  var savedChats: () async -> [ChatSummary]?
  var savedChat: (UUID) async -> Chat?
  var tags: () async throws -> [TagCount]
  var wiki: () async throws -> [TopicPageSummary]
  var savedTags: () async -> [TagCount]?
  var savedWiki: () async -> [TopicPageSummary]?
  var saves: SavedResponses

  static let live = AskBackend(
    user: { SessionStore.shared.current()?.user.id },
    ask: { APIClient.shared.askStream($0, history: $1, scope: $2) },
    chats: { try await APIClient.shared.chats() },
    chat: { try await APIClient.shared.chat($0) },
    saveChat: { try await APIClient.shared.saveChat($0) },
    deleteChat: { try await APIClient.shared.deleteChat($0) },
    savedChats: { try? await APIClient.saved.chats() },
    savedChat: { try? await APIClient.saved.chat($0) },
    tags: { try await APIClient.shared.tags() },
    wiki: { try await APIClient.shared.wiki() },
    savedTags: { try? await APIClient.saved.tags() },
    savedWiki: { try? await APIClient.saved.wiki() },
    saves: .shared)
}

@Observable
final class AskModel {
  typealias Turn = ChatTurn

  private let backend: AskBackend

  init(backend: AskBackend = .live) {
    self.backend = backend
  }

  private(set) var chat: Chat?
  private(set) var history: [ChatSummary]?
  private(set) var historyError: Error?
  var input = ""
  var scope: AskScope?
  private(set) var tags: [TagCount] = []
  private(set) var wiki: [TopicPageSummary] = []
  private(set) var step: String?
  var notice: String?

  private var stream: Task<Void, Never>?
  /// Server writes run one after another, so an older copy of a chat never
  /// lands after a newer one, or after the chat is deleted. Each copy carries
  /// the version it was built on; one another device got ahead of is merged
  /// onto the server's turns there too (see `put`).
  private var writes: Task<Void, Never>?
  /// Chats whose last save failed; sent again when Ask shows and when History
  /// loads. Kept with the account's saved copies too (see `hold`), so they
  /// outlive the app.
  private var unsaved: [UUID: Chat] {
    if let held { return held }
    heldFor = backend.user()
    let read = heldFor.map { backend.saves.unsavedChats(user: $0) } ?? [:]
    held = read
    return read
  }
  /// `unsaved` once it has been read from the disk, and the account it was read for.
  @ObservationIgnored private var held: [UUID: Chat]?
  @ObservationIgnored private var heldFor: UUID?
  /// The unsaved chats with a send waiting its turn, so they aren't queued twice.
  @ObservationIgnored private var sending: Set<UUID> = []
  /// History's list is the server's latest answer, and isn't being asked for again.
  @ObservationIgnored private var historyIsLive = false
  /// The newest copy of each chat whose save is queued or on its way. The
  /// phone's saved copy is written once the server takes the save, so until
  /// then this one is ahead of it.
  @ObservationIgnored private var pending: [UUID: Chat] = [:]
  /// The open chat is a saved copy the server is still to be asked about
  /// (see `check`): which asking, since a chat left and opened again is
  /// asked about again.
  @ObservationIgnored private var checking: UUID?
  /// The saved copies shown before the server confirmed them, each as the
  /// server had the chat when this phone last read it. What this phone has
  /// changed in one since is whatever differs from it (see `base`).
  @ObservationIgnored private var shown: [UUID: Chat] = [:]

  var chatId: UUID? { chat?.id }
  var turns: [Turn] { chat?.turns ?? [] }
  var isStreaming: Bool { turns.contains(where: \.isStreaming) }
  var canSend: Bool { !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isStreaming }

  var suggestions: [String] {
    let topics = wiki.map { Format.topicTitle($0.title) }
    let subjects = topics.isEmpty ? tags.map { Format.humanizeTag($0.tag) } : topics
    return subjects.prefix(3).map { "What do I know about \($0)?" } + ["What did I save this week?"]
  }

  func loadSuggestions() async {
    if tags.isEmpty, let saved = await backend.savedTags() { tags = saved }
    if wiki.isEmpty, let saved = await backend.savedWiki() { wiki = saved }
    let t = Task { try? await backend.tags() }
    let w = Task { try? await backend.wiki() }
    if let fresh = await t.value { tags = fresh }
    if let fresh = await w.value { wiki = fresh }
  }

  func loadHistory() async {
    historyIsLive = false
    if history == nil {
      history = await backend.savedChats()
      // With no list saved, the chats the server never got are all there is.
      if history == nil, !unsaved.isEmpty { history = [] }
      // The server never got these, so its list doesn't have them.
      for chat in unsaved.values { record(chat) }
    }
    sendUnsaved()
    let result = await afterWrites { [backend] () async -> Result<[ChatSummary], Error> in
      do { return .success(try await backend.chats()) } catch { return .failure(error) }
    }.value
    switch result {
    case .success(let chats):
      history = chats
      historyIsLive = true
      historyError = nil
      for chat in unsaved.values { record(chat) }
    case .failure(let error):
      // A save still on its way when this began has failed with it.
      if history == nil, !unsaved.isEmpty {
        history = []
        for chat in unsaved.values { record(chat) }
      }
      if history == nil { historyError = error }
    }
  }

  func submit(_ raw: String) {
    let question = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !question.isEmpty, !isStreaming else { return }
    Haptics.press()
    let turn = Turn(id: UUID(), question: question)
    var chat = self.chat ?? Chat(id: UUID(), turns: [], createdAt: .now, updatedAt: .now)
    let earlier = chat.turns
    chat.turns.append(turn)
    self.chat = chat
    input = ""
    save()
    run(chat: chat.id, turn: turn.id, question: question, earlier: earlier)
  }

  func retry(_ turn: Turn) {
    guard let chat, !isStreaming, let index = chat.turns.firstIndex(where: { $0.id == turn.id }) else { return }
    update(chat.id, turn.id) {
      $0.answer = ""
      $0.citations = []
      $0.status = .streaming
    }
    run(chat: chat.id, turn: turn.id, question: turn.question, earlier: Array(chat.turns[..<index]))
  }

  func stop() {
    stream?.cancel()
    stream = nil
    guard var chat, chat.turns.contains(where: \.isStreaming) else { return }
    chat.settle()
    self.chat = chat
    save()
  }

  func newChat() {
    stop()
    chat = nil
    scope = nil
    checking = nil
  }

  func open(_ id: UUID) async throws {
    guard id != chat?.id else { return }
    // A save still on its way, or one the server never got, is newer than
    // anything the server or the saved copy has.
    if let local = pending[id] ?? unsaved[id] {
      show(local)
    } else if let copy = await backend.savedChat(id) {
      show(copy)
      if historyIsLive, let listed = history?.first(where: { $0.id == id }), copy.isCurrent(for: listed) { return }
      check(id)
    } else {
      // Pending saves first, so the server copy has the latest turns.
      await afterWrites {}.value
      show(try await backend.chat(id))
    }
  }

  private func show(_ opened: Chat) {
    var opened = opened
    opened.settle()
    stop()
    chat = opened
    scope = nil
    checking = nil
  }

  /// Asks the server for the chat whose saved copy was just shown, behind
  /// the saves under way so its answer has their turns. The server's turns
  /// take the copy's place, but for the ones asked or tried again here since
  /// it was shown, which are whatever differs from the copy. The copy is
  /// kept as what the chat's saves were built on (`shown`), so one refused
  /// for being behind the server is merged the same way, whether or not the
  /// chat is still open by then.
  private func check(_ id: UUID) {
    guard let copy = chat, copy.id == id else { return }
    let owner = backend.user()
    let asking = UUID()
    checking = asking
    shown[id] = copy
    afterWrites { [weak self, backend] in
      // Left while this waited its turn: nothing to show the answer in.
      guard let self, self.checking == asking else { return }
      do {
        var fresh = try await backend.chat(id)
        guard self.checking == asking, backend.user() == owner, let open = self.chat else { return }
        self.checking = nil
        fresh.settle()
        fresh.turns = Chat.merge(server: fresh.turns, local: open.turns, base: copy.turns)
        self.chat = fresh
      } catch APIError.http(404, _, _) {
        guard self.checking == asking, backend.user() == owner, let open = self.chat else { return }
        self.checking = nil
        // Deleted on another device. Asked something meanwhile, it stays,
        // and that save makes the chat again, as it does for one deleted
        // while this phone couldn't reach the server.
        guard open.turns == copy.turns else { return }
        self.newChat()
        self.shown[id] = nil
        self.history?.removeAll { $0.id == id }
        if let owner { backend.saves.remove("/chats/\(id.lower)", user: owner) }
        self.notice = "This chat was deleted on another device."
        // The list saved on the phone still names it; the server's replaces
        // that, as after a delete here. Not awaited: it waits its turn behind this.
        Task { await self.loadHistory() }
      } catch {
        // Out of reach: the copy is what there is.
        if self.checking == asking { self.checking = nil }
      }
    }
  }

  /// The turns the server had when this phone read the chat this copy was
  /// built on, when it is the one last shown from a saved copy: none else.
  private func base(for chat: Chat) -> [ChatTurn] {
    guard let copy = shown[chat.id], copy.version == chat.version else { return [] }
    return copy.turns
  }

  func delete(_ id: UUID) async {
    if id == chat?.id { newChat() }
    history?.removeAll { $0.id == id }
    let deleted = await afterWrites { [weak self, backend] () async -> Bool in
      do {
        try await backend.deleteChat(id)
      } catch APIError.http(404, _, _) {
        // Never reached the server.
      } catch {
        // A chat the server never took has nothing there to delete.
        guard let local = self?.unsaved[id], local.version == nil else { return false }
      }
      self?.hold(nil, for: id)
      return true
    }.value
    deleted ? Haptics.success() : Haptics.error()
    await loadHistory()
  }

  private func run(chat: UUID, turn: UUID, question: String, earlier: [Turn]) {
    stream?.cancel()
    let scope = scope
    step = nil
    stream = Task {
      do {
        for try await event in backend.ask(question, earlier, scope) {
          if Task.isCancelled { break }
          switch event {
          case .token(let text):
            if step != nil { step = nil }
            update(chat, turn) { $0.answer += text }
          case .step(let text): step = text
          case .done(let citations):
            update(chat, turn) {
              $0.citations = citations
              $0.status = .done
            }
          case .error(let message):
            update(chat, turn) { $0.status = .failed(title: "Couldn’t get an answer", detail: message) }
          }
        }
        update(chat, turn) { if $0.isStreaming { $0.status = .done } }
      } catch is CancellationError {
      } catch let error as URLError where error.code == .cancelled {
      } catch {
        update(chat, turn) { $0.status = Self.failure(error) }
      }
      guard !Task.isCancelled else { return }
      finished(chat, turn)
    }
  }

  private func finished(_ chatId: UUID, _ turnId: UUID) {
    guard chat?.id == chatId, let turn = chat?.turns.first(where: { $0.id == turnId }) else { return }
    if case .failed = turn.status { Haptics.error() } else { Haptics.tap() }
    save()
  }

  private static func failure(_ error: Error) -> Turn.Status {
    let f = Format.friendlyAskError(error)
    return .failed(title: f.title, detail: f.detail)
  }

  private func update(_ chatId: UUID, _ turnId: UUID, _ change: (inout Turn) -> Void) {
    guard chat?.id == chatId, let t = chat?.turns.firstIndex(where: { $0.id == turnId }) else { return }
    change(&chat!.turns[t])
  }

  private func save() {
    guard var chat else { return }
    chat.updatedAt = .now
    self.chat = chat
    record(chat)
    upload(chat)
  }

  func sendUnsaved() {
    guard !unsaved.isEmpty else { return }
    let owner = backend.user()
    for id in unsaved.keys where sending.insert(id).inserted {
      afterWrites { [weak self] in
        // What is held by its turn: a later save may have failed with more
        // turns, or sent the chat, or it was deleted.
        if let chat = self?.unsaved[id] { await self?.send(chat, owner: owner) }
        self?.sending.remove(id)
      }
    }
  }

  private func upload(_ snapshot: Chat) {
    let owner = backend.user()
    pending[snapshot.id] = snapshot
    afterWrites { [weak self] in
      await self?.send(snapshot, owner: owner)
      // Taken, held or dropped; unless a later save of the chat waits behind this one.
      if self?.pending[snapshot.id]?.updatedAt == snapshot.updatedAt { self?.pending[snapshot.id] = nil }
    }
  }

  /// One save, in its turn of `writes`.
  private func send(_ snapshot: Chat, owner: UUID?) async {
    // Signed out or switched accounts while this waited: never save into another account.
    guard backend.user() == owner else { return }
    do {
      let saved = try await put(snapshot)
      hold(nil, for: snapshot.id)
      took(saved)
      // The server is answering: the chats it missed can go now.
      sendUnsaved()
    } catch APIError.http(let status, _, _) where (400..<500).contains(status) {
      // Rejected (too long, say); sending the same copy again won't help.
      hold(nil, for: snapshot.id)
    } catch {
      hold(snapshot, for: snapshot.id)
    }
  }

  /// Keeps the chat among the unsaved ones, or with nil takes it out, on the
  /// disk too. Nearly every save succeeds with nothing held, and writes nothing.
  private func hold(_ chat: Chat?, for id: UUID) {
    var chats = unsaved
    guard chat != nil || chats[id] != nil else { return }
    chats[id] = chat
    held = chats
    // Only into the outbox of the account these were read for.
    guard let heldFor, backend.user() == heldFor else { return }
    backend.saves.keepUnsaved(chats, user: heldFor)
  }

  /// Saves the copy, and returns it with the version the server gave it. A
  /// 409 means another device saved the chat after this copy's version: merge
  /// onto the server's turns and save again with the server's version.
  private func put(_ snapshot: Chat) async throws -> Chat {
    var chat = snapshot
    var conflicts = 0
    while true {
      do {
        chat.version = try await backend.saveChat(chat).version
        return chat
      } catch APIError.http(409, _, _) where conflicts < 3 {
        conflicts += 1
        let server = try await backend.chat(chat.id)
        chat.turns = Chat.merge(server: server.turns, local: chat.turns, base: base(for: chat))
        chat.version = server.version
      }
    }
  }

  /// The server has this copy: the open chat moves to its version and shows
  /// any turns another device added. Turns changed here since the copy was
  /// taken keep this device's version.
  private func took(_ saved: Chat) {
    guard var open = chat, open.id == saved.id else { return }
    let count = open.turns.count
    open.turns = Chat.merge(server: saved.turns, local: open.turns, base: base(for: open))
    open.version = saved.version
    chat = open
    if open.turns.count != count { record(open) }
  }

  private func record(_ chat: Chat) {
    let summary = ChatSummary(
      id: chat.id, questions: chat.turns.map(\.question), createdAt: chat.createdAt,
      updatedAt: chat.updatedAt, version: chat.version ?? 0)
    history?.removeAll { $0.id == chat.id }
    history?.insert(summary, at: 0)
  }

  @discardableResult
  private func afterWrites<T: Sendable>(_ work: @escaping () async -> T) -> Task<T, Never> {
    let previous = writes
    let task = Task {
      await previous?.value
      return await work()
    }
    writes = Task { _ = await task.value }
    return task
  }
}
