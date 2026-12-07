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
    wiki: { try await APIClient.shared.wiki(limit: APIClient.wikiLimit) },
    savedTags: { try? await APIClient.saved.tags() },
    savedWiki: { try? await APIClient.saved.wiki(limit: APIClient.wikiLimit) },
    saves: .shared)
}

@Observable
final class AskModel {
  typealias Turn = ChatTurn

  private let backend: AskBackend
  private let sync: ChatSync

  init(backend: AskBackend = .live) {
    self.backend = backend
    sync = ChatSync(backend: backend)
    sync.onSaved = { [weak self] in self?.took($0) }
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
  private var batch: TokenBatch?
  @ObservationIgnored private var historyIsLive = false
  @ObservationIgnored private var opening: Task<Void, Never>?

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
      if history == nil, !sync.unsent.isEmpty { history = [] }
      for chat in sync.unsent { record(chat) }
    }
    sendUnsaved()
    do {
      history = try await sync.list()
      historyIsLive = true
      historyError = nil
      for chat in sync.unsent { record(chat) }
    } catch {
      if history == nil, !sync.unsent.isEmpty {
        history = []
        for chat in sync.unsent { record(chat) }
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
    batch?.flush()
    batch = nil
    guard var chat, chat.turns.contains(where: \.isStreaming) else { return }
    chat.settle()
    self.chat = chat
    save()
  }

  func newChat() {
    stop()
    chat = nil
    scope = nil
    opening?.cancel()
  }

  func open(_ id: UUID) async throws {
    guard id != chat?.id else { return }
    if let local = sync.newest(id) {
      show(local)
    } else if let copy = await backend.savedChat(id) {
      show(copy)
      if historyIsLive, let listed = history?.first(where: { $0.id == id }), copy.isCurrent(for: listed) { return }
      refresh()
    } else {
      show(try await sync.fetch(id))
    }
  }

  private func show(_ opened: Chat) {
    var opened = opened
    opened.settle()
    stop()
    chat = opened
    scope = nil
    opening?.cancel()
  }

  private func refresh() {
    guard let shown = chat else { return }
    opening = sync.refresh(shown) { [weak self] in self?.refreshed($0, shown: shown) }
  }

  private func refreshed(_ outcome: ChatSync.Refresh, shown: Chat) {
    guard let open = chat else { return }
    switch outcome {
    case .fresh(var fresh):
      fresh.settle()
      fresh.turns = Chat.merge(server: fresh.turns, local: open.turns, base: shown.turns)
      chat = fresh
    case .deleted:
      guard open.turns == shown.turns else { return }
      newChat()
      sync.forget(shown.id)
      history?.removeAll { $0.id == shown.id }
      notice = "This chat was deleted on another device."
      Task { await loadHistory() }
    case .unknown:
      break
    }
  }

  func delete(_ id: UUID) async {
    if id == chat?.id { newChat() }
    history?.removeAll { $0.id == id }
    let deleted = await sync.delete(id)
    deleted ? Haptics.success() : Haptics.error()
    await loadHistory()
  }

  private func run(chat: UUID, turn: UUID, question: String, earlier: [Turn]) {
    stream?.cancel()
    batch?.discard()
    let scope = scope
    step = nil
    let batch = TokenBatch { text in self.update(chat, turn) { $0.answer += text } }
    self.batch = batch
    stream = Task {
      do {
        for try await event in backend.ask(question, earlier, scope) {
          if Task.isCancelled { break }
          switch event {
          case .token(let text):
            if step != nil { step = nil }
            batch.add(text)
          case .step(let text):
            batch.flush()
            step = text
          case .done(let citations):
            batch.flush()
            update(chat, turn) {
              $0.citations = citations
              $0.status = .done
            }
          case .error(let message):
            batch.flush()
            update(chat, turn) { $0.status = .failed(title: "Couldn’t get an answer", detail: message) }
          }
        }
        guard !Task.isCancelled else { return }
        batch.flush()
        update(chat, turn) { if $0.isStreaming { $0.status = .done } }
      } catch is CancellationError {
      } catch let error as URLError where error.code == .cancelled {
      } catch {
        batch.flush()
        update(chat, turn) { $0.status = Self.failure(error, scoped: scope != nil) }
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

  static let tokenBatch = Duration.milliseconds(50)

  /// Answer text waiting to be drawn. Drawing each token lays the whole answer
  /// out again, so tokens show at most once per `tokenBatch`; the ones that
  /// arrive just before a pause show when their batch is up, not with the next token.
  private final class TokenBatch {
    private var pending = ""
    private var shown = ContinuousClock.now
    private var trailing: Task<Void, Never>?
    private let show: (String) -> Void

    init(show: @escaping (String) -> Void) {
      self.show = show
    }

    func add(_ text: String) {
      pending += text
      let due = shown + AskModel.tokenBatch
      if ContinuousClock.now >= due {
        flush()
      } else if trailing == nil {
        trailing = Task { [weak self] in
          try? await Task.sleep(until: due, clock: .continuous)
          guard !Task.isCancelled else { return }
          self?.flush()
        }
      }
    }

    func discard() {
      trailing?.cancel()
      trailing = nil
      pending = ""
    }

    func flush() {
      trailing?.cancel()
      trailing = nil
      guard !pending.isEmpty else { return }
      let text = pending
      pending = ""
      shown = .now
      show(text)
    }
  }

  private static func failure(_ error: Error, scoped: Bool) -> Turn.Status {
    let f = Format.friendlyAskError(error, scoped: scoped)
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
    sync.save(chat)
  }

  func sendUnsaved() {
    sync.sendUnsent()
  }

  private func took(_ saved: Chat) {
    guard let open = chat, open.id == saved.id else { return }
    let merged = sync.merge(saved, into: open)
    chat = merged
    if merged.turns.count != open.turns.count { record(merged) }
  }

  private func record(_ chat: Chat) {
    let summary = ChatSummary(
      id: chat.id, questions: chat.turns.map(\.question), createdAt: chat.createdAt,
      updatedAt: chat.updatedAt, version: chat.version ?? 0)
    history?.removeAll { $0.id == chat.id }
    history?.insert(summary, at: 0)
  }
}
