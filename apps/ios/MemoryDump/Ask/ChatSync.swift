import Foundation

final class ChatSync {
  enum Refresh {
    case fresh(Chat)
    case deleted
    case unknown
  }

  private let backend: AskBackend
  var onSaved: ((Chat) -> Void)?

  init(backend: AskBackend) {
    self.backend = backend
  }

  private var writes: Task<Void, Never>?
  private var pending: [UUID: Chat] = [:]
  private var outbox: [UUID: Chat] {
    if let held { return held }
    heldFor = backend.user()
    let read = heldFor.map { backend.saves.unsavedChats(user: $0) } ?? [:]
    held = read
    return read
  }
  private var held: [UUID: Chat]?
  private var heldFor: UUID?
  private var sending: Set<UUID> = []
  private var bases: [UUID: Chat] = [:]

  var unsent: [Chat] { Array(outbox.values) }

  func newest(_ id: UUID) -> Chat? {
    pending[id] ?? outbox[id]
  }

  func save(_ snapshot: Chat) {
    let owner = backend.user()
    pending[snapshot.id] = snapshot
    afterWrites { [weak self] in
      await self?.send(snapshot, owner: owner)
      if self?.pending[snapshot.id]?.updatedAt == snapshot.updatedAt { self?.pending[snapshot.id] = nil }
    }
  }

  func sendUnsent() {
    guard !outbox.isEmpty else { return }
    let owner = backend.user()
    for id in outbox.keys where sending.insert(id).inserted {
      afterWrites { [weak self] in
        if let chat = self?.outbox[id] { await self?.send(chat, owner: owner) }
        self?.sending.remove(id)
      }
    }
  }

  func delete(_ id: UUID) async -> Bool {
    await afterWrites { [weak self, backend] () async -> Bool in
      do {
        try await backend.deleteChat(id)
      } catch APIError.http(404, _, _) {
      } catch {
        guard let local = self?.outbox[id], local.version == nil else { return false }
      }
      self?.hold(nil, for: id)
      return true
    }.value
  }

  func list() async throws -> [ChatSummary] {
    try await afterWrites { [backend] () async -> Result<[ChatSummary], Error> in
      do { return .success(try await backend.chats()) } catch { return .failure(error) }
    }.value.get()
  }

  func fetch(_ id: UUID) async throws -> Chat {
    await afterWrites {}.value
    return try await backend.chat(id)
  }

  func refresh(_ shown: Chat, apply: @escaping (Refresh) -> Void) -> Task<Void, Never> {
    let owner = backend.user()
    bases[shown.id] = shown
    return afterWrites { [backend] in
      guard !Task.isCancelled, backend.user() == owner else { return }
      let outcome: Refresh
      do {
        let id = shown.id
        outcome = .fresh(try await Task { try await backend.chat(id) }.value)
      } catch APIError.http(404, _, _) {
        outcome = .deleted
      } catch {
        outcome = .unknown
      }
      guard !Task.isCancelled, backend.user() == owner else { return }
      apply(outcome)
    }
  }

  func merge(_ server: Chat, into local: Chat) -> Chat {
    var merged = local
    merged.turns = Chat.merge(server: server.turns, local: local.turns, base: base(for: local))
    merged.version = server.version
    return merged
  }

  func forget(_ id: UUID) {
    bases[id] = nil
    if let user = backend.user() { backend.saves.remove("/chats/\(id.lower)", user: user) }
  }

  private func base(for chat: Chat) -> [ChatTurn] {
    guard let base = bases[chat.id], base.version == chat.version else { return [] }
    return base.turns
  }

  private func send(_ snapshot: Chat, owner: UUID?) async {
    guard backend.user() == owner else { return }
    do {
      let saved = try await put(snapshot)
      hold(nil, for: snapshot.id)
      onSaved?(saved)
      sendUnsent()
    } catch APIError.http(let status, _, _) where (400..<500).contains(status) {
      hold(nil, for: snapshot.id)
    } catch APIError.refused {
      hold(nil, for: snapshot.id)
    } catch {
      hold(snapshot, for: snapshot.id)
    }
  }

  private func hold(_ chat: Chat?, for id: UUID) {
    var chats = outbox
    guard chat != nil || chats[id] != nil else { return }
    chats[id] = chat
    held = chats
    guard let heldFor, backend.user() == heldFor else { return }
    backend.saves.keepUnsaved(chats, user: heldFor)
  }

  private func put(_ snapshot: Chat) async throws -> Chat {
    var chat = snapshot
    var conflicts = 0
    while true {
      do {
        chat.version = try await backend.saveChat(chat).version
        return chat
      } catch APIError.http(409, _, _) where conflicts < 3 {
        conflicts += 1
        chat = merge(try await backend.chat(chat.id), into: chat)
      }
    }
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
