import Foundation

struct QueuedShare: Codable, Identifiable {
  let id: UUID
  let queuedAt: Date
  let note: String?
  let kind: Kind
  var title: String?
  var owner: UUID? = nil

  enum Kind: Codable {
    case link(URL)
    case file(name: String, mimeType: String)
  }
}

enum ShareQueue {
  enum Outcome {
    case sent
    case waiting(Error)
    case refused(Error)
  }

  struct InProgress: Error {}

  private static var directory: URL { AppGroup.directory("ShareQueue") }
  private static var isFlushing = false
  private(set) static var notBefore: Date?
  static var isHeldBack: Bool { (notBefore ?? .distantPast) > .now }

  static func enqueueLink(_ url: URL, note: String?, title: String?) throws -> QueuedShare {
    let entry = QueuedShare(
      id: UUID(), queuedAt: .now, note: note, kind: .link(url), title: title,
      owner: SessionStore.shared.current()?.user.id)
    try writeOrDropBytes(entry)
    return entry
  }

  /// Queued before its picture is fetched, so closing the share sheet meanwhile doesn't lose the link.
  static func enqueueLink(
    _ url: URL, note: String?, title: String?, fetchingPicture fetch: () async -> Data?
  ) async throws -> QueuedShare {
    try Task.checkCancellation()
    let entry = try enqueueLink(url, note: note, title: title)
    let picture = await fetch()
    guard !Task.isCancelled else {
      remove(entry)
      throw CancellationError()
    }
    if let picture { attach(picture, to: entry) }
    return entry
  }

  private static func attach(_ picture: Data, to entry: QueuedShare) {
    guard let lock = takeLock(entry) else { return }
    defer { if lock >= 0 { close(lock) } }
    try? picture.write(to: bytesURL(entry.id), options: .atomic)
  }

  static func picture(of entry: QueuedShare) -> Data? {
    guard case .link = entry.kind else { return nil }
    return FileManager.default.contents(atPath: bytesURL(entry.id).path(percentEncoded: false))
  }

  nonisolated static let maxFileBytes = 5 * 1024 * 1024
  nonisolated static let maxPictureBytes = 1024 * 1024

  static func enqueueFile(at file: URL, name: String, mimeType: String, note: String?) throws
    -> QueuedShare
  {
    let entry = QueuedShare(
      id: UUID(), queuedAt: .now, note: note, kind: .file(name: name, mimeType: mimeType), title: name,
      owner: SessionStore.shared.current()?.user.id)
    try FileManager.default.moveItem(at: file, to: bytesURL(entry.id))
    try writeOrDropBytes(entry)
    return entry
  }

  static func pending() -> [QueuedShare] {
    let files =
      (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
      ?? []
    return files.filter { $0.pathExtension == "json" }
      .compactMap { try? JSONDecoder().decode(QueuedShare.self, from: Data(contentsOf: $0)) }
      .sorted { $0.queuedAt < $1.queuedAt }
  }

  static var count: Int { pending().count }

  static func remove(_ entry: QueuedShare) {
    try? FileManager.default.removeItem(at: jsonURL(entry.id))
    try? FileManager.default.removeItem(at: bytesURL(entry.id))
    try? FileManager.default.removeItem(at: lockURL(entry.id))
  }

  static func clear() {
    let files =
      (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
      ?? []
    for file in files { try? FileManager.default.removeItem(at: file) }
  }

  static func keepOnly(_ user: UUID) {
    for entry in pending() where entry.owner != nil && entry.owner != user { remove(entry) }
  }

  static var inbox: URL { AppGroup.directory("Inbox") }

  static func clearInbox(keepingRecent: Bool) {
    let folders =
      (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.creationDateKey])) ?? []
    let cutoff = keepingRecent ? Date.now.addingTimeInterval(-10 * 60) : .distantFuture
    for folder in folders {
      let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
      if created < cutoff { try? FileManager.default.removeItem(at: folder) }
    }
  }

  static func send(_ entry: QueuedShare, using api: APIClient = .shared) async -> Outcome {
    guard let lock = takeLock(entry) else { return .waiting(InProgress()) }
    defer { if lock >= 0 { close(lock) } }
    do {
      switch entry.kind {
      case .link(let url):
        _ = try await api.ingest(url, note: entry.note, picture: picture(of: entry))
      case .file(let name, let mimeType):
        _ = try await api.ingestFile(
          at: bytesURL(entry.id), name: name, mimeType: mimeType, note: entry.note,
          idempotencyKey: entry.id.lower)
      }
      remove(entry)
      return .sent
    } catch {
      if waits(after: error) {
        if let seconds = error.retryAfter { notBefore = max(notBefore ?? .distantPast, .now + seconds) }
        return .waiting(error)
      }
      remove(entry)
      return .refused(error)
    }
  }

  struct Sending {
    var sent = 0
    var refused: [(share: QueuedShare, error: Error)] = []
    var waiting: Error?
  }

  static func flush(using api: APIClient = .shared) async -> Sending {
    guard !isFlushing else { return Sending() }
    isFlushing = true
    defer { isFlushing = false }
    return await sendAll(pending()) { await send($0, using: api) }
  }

  static func sendAll(
    _ entries: [QueuedShare], send: (QueuedShare) async -> Outcome = { await ShareQueue.send($0) }
  ) async -> Sending {
    var result = Sending()
    for entry in entries {
      if Task.isCancelled || isHeldBack { break }
      switch await send(entry) {
      case .sent: result.sent += 1
      case .refused(let error): result.refused.append((entry, error))
      case .waiting(let error):
        if holdsUpQueue(error) {
          result.waiting = error
          return result
        }
        result.waiting = result.waiting ?? error
      }
    }
    return result
  }

  static func waits(after error: Error) -> Bool {
    if error is CancellationError || error is URLError || error is InProgress { return true }
    switch error as? APIError {
    case .signedOut?, .updateRequired?, .noAnswer?: return true
    case .http(let status, _, _)?: return status == 408 || status == 429 || status >= 500
    default: return false
    }
  }

  static func holdsUpQueue(_ error: Error) -> Bool {
    switch error as? APIError {
    case .signedOut?, .updateRequired?: return true
    case .http(let status, _, _)?: return status == 408 || status == 429 || error.isUnreachable
    default: return error.isUnreachable || error is CancellationError
    }
  }

  /// Nil when another sender has the entry or has already sent it.
  private static func takeLock(_ entry: QueuedShare) -> Int32? {
    let lock = open(lockURL(entry.id).path(percentEncoded: false), O_CREAT | O_RDWR, 0o600)
    if lock >= 0, flock(lock, LOCK_EX | LOCK_NB) != 0 {
      close(lock)
      return nil
    }
    guard FileManager.default.fileExists(atPath: jsonURL(entry.id).path(percentEncoded: false)) else {
      if lock >= 0 { close(lock) }
      try? FileManager.default.removeItem(at: lockURL(entry.id))
      return nil
    }
    return lock
  }

  private static func writeOrDropBytes(_ entry: QueuedShare) throws {
    do {
      try JSONEncoder().encode(entry).write(to: jsonURL(entry.id), options: .atomic)
    } catch {
      try? FileManager.default.removeItem(at: bytesURL(entry.id))
      throw error
    }
  }

  private static func jsonURL(_ id: UUID) -> URL { directory.appending(path: "\(id.lower).json") }
  private static func bytesURL(_ id: UUID) -> URL { directory.appending(path: "\(id.lower).bin") }
  private static func lockURL(_ id: UUID) -> URL { directory.appending(path: "\(id.lower).lock") }
}

enum ShareText {
  static func firstHTTPURL(in text: String) -> URL? {
    text.firstMatch(of: /https?:\/\/\S+/.ignoresCase()).flatMap { URL(string: String($0.output)) }
  }

  static func fileNote(from text: String?) -> String? {
    guard let text, firstHTTPURL(in: text) == nil else { return nil }
    return text.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
  }

  static func linkNote(from text: String?, url: URL) -> String? {
    guard let text, text != url.absoluteString else { return nil }
    var rest = text
    if let match = text.firstMatch(of: /https?:\/\/\S+/.ignoresCase()) {
      rest.removeSubrange(match.range)
    }
    return rest.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
  }
}

extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
}
