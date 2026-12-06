import Foundation

extension APIClient {
  static func chatsQuery(limit: Int = chatPageSize, before: UUID? = nil) -> [String: String?] {
    ["limit": String(limit), "before": before?.lower]
  }
}

extension SavedResponses {
  private static let unsavedKey = "unsaved-chats"

  func keep(_ chat: Chat, as saved: ChatSummary, user: UUID, pageSize: Int = APIClient.chatPageSize) {
    var copy = chat
    copy.createdAt = saved.createdAt
    copy.updatedAt = saved.updatedAt
    copy.version = saved.version
    guard let data = try? JSONEncoder.api.encode(copy) else { return }
    write(data, "/chats/\(chat.id.lower)", user: user)

    let key = APIClient.savedKey("/chats", APIClient.chatsQuery(limit: pageSize))
    guard let page = read(key, user: user).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [[String: Any]],
      let row = (try? JSONEncoder.api.encode(saved)).flatMap({ try? JSONSerialization.jsonObject(with: $0) })
        as? [String: Any]
    else { return }
    // The server writes ids in lower case and JSONEncoder in upper.
    func id(_ row: [String: Any]?) -> String? { (row?["id"] as? String)?.lowercased() }
    let rows = [row] + page.filter { id($0) != saved.id.lower }
    // A full page says there's a next one, saved under this page's last row:
    // the list is left alone when the row would fill it or move its last row.
    guard rows.count < pageSize || (rows.count == page.count && id(rows.last) == id(page.last)),
      let list = try? JSONSerialization.data(withJSONObject: rows)
    else { return }
    write(list, key, user: user)
  }

  func chatVersion(_ id: UUID, user: UUID) -> Int? {
    struct Versioned: Decodable { let version: Int? }
    return read("/chats/\(id.lower)", user: user)
      .flatMap { try? JSONDecoder().decode(Versioned.self, from: $0) }?.version
  }

  func unsavedChats(user: UUID) -> [UUID: Chat] {
    let chats =
      read(Self.unsavedKey, user: user).flatMap { try? JSONDecoder.api.decode([Chat].self, from: $0) } ?? []
    return Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
  }

  func keepUnsaved(_ chats: [UUID: Chat], user: UUID) {
    guard !chats.isEmpty, let data = try? JSONEncoder.api.encode(Array(chats.values)) else {
      remove(Self.unsavedKey, user: user)
      return
    }
    write(data, Self.unsavedKey, user: user)
  }
}

extension Chat {
  func isCurrent(for listed: ChatSummary) -> Bool {
    id == listed.id && version == listed.version
  }
}
