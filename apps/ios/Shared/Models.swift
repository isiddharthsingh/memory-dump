import Foundation

nonisolated struct ItemStatus: RawRepresentable, Codable, Hashable, Sendable {
  let rawValue: String

  static let pending = Self(rawValue: "pending")
  static let processing = Self(rawValue: "processing")
  static let ready = Self(rawValue: "ready")
  static let failed = Self(rawValue: "failed")

  var isBusy: Bool { self == .pending || self == .processing }
}

struct RecordKind: RawRepresentable, Codable, Hashable, Sendable {
  let rawValue: String

  static let item = Self(rawValue: "item")
  static let topicPage = Self(rawValue: "topic_page")
}

nonisolated struct ItemSummary: Codable, Identifiable, Hashable {
  let id: UUID
  let url: String
  let source: String
  let status: ItemStatus
  let title: String?
  let summary: String?
  let thumbnailUrl: String?
  let tags: [String]?
  let error: String?
  let createdAt: Date
  var kind: String? = nil
  var doneAt: Date? = nil
  var remindAt: Date? = nil

  var isDone: Bool { doneAt != nil }
}

struct ItemDetail: Codable, Identifiable, Hashable {
  let id: UUID
  let url: String
  let source: String
  let status: ItemStatus
  let title: String?
  let summary: String?
  let thumbnailUrl: String?
  let tags: [String]?
  let error: String?
  let createdAt: Date
  let rawText: String?
  let people: [String]?
  let handles: [String]?
  let brandsProducts: [String]?
  let topics: [String]?
  let shareText: String?
  var kind: String? = nil
  var doneAt: Date? = nil
  var details: ItemDetails? = nil
  var keeps: [Keep]? = nil
  var remindAt: Date? = nil

  var isDone: Bool { doneAt != nil }
}

struct Keep: Codable, Hashable {
  struct Row: Codable, Hashable {
    let name: String
    let by: String
    var url: String? = nil
  }

  let type: String
  let label: String
  var text: String? = nil
  var url: String? = nil
  var rows: [Row]? = nil

  var copied: String {
    text
      ?? (rows ?? []).map { row in
        [row.name, row.url ?? row.by].filter { !$0.isEmpty }.joined(separator: " — ")
      }.joined(separator: "\n")
  }
}

struct ItemDetails: Codable, Hashable {
  struct Place: Codable, Hashable {
    let name: String
    let address: String

    var query: String { address.isEmpty ? name : "\(name), \(address)" }
  }

  var places: [Place]? = nil
  var ingredients: [String]? = nil
  var steps: [String]? = nil
  var price: String? = nil
}

struct SavedPlace: Codable, Hashable, Identifiable {
  let item: UUID
  let title: String?
  let name: String
  let address: String
  let done: Bool
  var saved: Date? = nil
  var source: String? = nil

  var id: String { "\(item.lower)|\(name)|\(address)" }
  var query: String { ItemDetails.Place(name: name, address: address).query }
}

struct SmartList: Codable, Identifiable, Hashable {
  let id: UUID
  let name: String
  let words: [String]
  let sources: [String]
  let kinds: [String]
  let done: Bool?
  let count: Int
  let createdAt: Date
  let updatedAt: Date

  var rules: ListRules { ListRules(words: words, sources: sources, kinds: kinds, done: done) }
}

struct ListRules: Codable, Hashable {
  static let maxWords = 10
  static let maxWordScalars = 40

  var words: [String] = []
  var sources: [String] = []
  var kinds: [String] = []
  var done: Bool? = nil

  var isEmpty: Bool { words.isEmpty && sources.isEmpty && kinds.isEmpty && done == nil }
}

struct ListPreview: Codable, Hashable {
  let count: Int
  let items: [ItemSummary]
}

struct KindProgress: Codable, Hashable {
  let total: Int
  let done: Int
}

struct Brief: Codable, Identifiable, Hashable {
  struct Theme: Codable, Hashable {
    let name: String
    let count: Int
    let text: String
    let items: [UUID]
  }

  let id: UUID
  let startsAt: Date
  let endsAt: Date
  let saves: Int
  let themes: [Theme]
  let repeats: [UUID]
  let tryItems: [UUID]
  let items: [ItemSummary]
  let createdAt: Date

  enum CodingKeys: String, CodingKey {
    case id, startsAt, endsAt, saves, themes, repeats, items, createdAt
    case tryItems = "try"
  }

  func item(_ id: UUID) -> ItemSummary? { items.first { $0.id == id } }
}

struct TodaysLine: Codable, Hashable {
  let itemId: UUID
  let day: String
  let text: String
  let meaning: String?
  let saidBy: String?
  let postedBy: String?
  let language: String?
  let item: ItemSummary
}

struct TopicPageSummary: Codable, Identifiable, Hashable {
  let id: UUID
  let slug: String
  let title: String
  let backlinks: [String]?
  let sourceItemIds: [UUID]?
  let version: Int
  let updatedAt: Date
}

struct TopicPageDetail: Codable, Identifiable, Hashable {
  let id: UUID
  let slug: String
  let title: String
  let backlinks: [String]?
  let sourceItemIds: [UUID]?
  let version: Int
  let updatedAt: Date
  let bodyMd: String
  var corrections: [Correction]? = nil
}

struct Correction: Codable, Hashable, Identifiable {
  let id: UUID
  let text: String
  let at: Date
}

struct SearchHit: Codable, Hashable {
  let kind: RecordKind
  let id: UUID
  let title: String?
  let url: String?
  let slug: String?
  let snippet: String
  let score: Double
}

struct Citation: Codable, Hashable {
  let kind: RecordKind
  let id: UUID
  let title: String?
  let url: String?
  let slug: String?

  var key: String { kind == .item ? "item:\(id.lower)" : "wiki:\(slug ?? id.lower)" }
}

struct ChatTurn: Codable, Identifiable, Equatable {
  enum Status: Equatable {
    case streaming
    case done
    case failed(title: String, detail: String)
  }

  let id: UUID
  let question: String
  var answer = ""
  var citations: [Citation] = []
  var status: Status = .streaming

  var isStreaming: Bool { if case .streaming = status { true } else { false } }

  private enum CodingKeys: String, CodingKey { case id, question, answer, citations, status, error }
  private struct Failure: Codable {
    let title: String
    let detail: String
  }
}

extension ChatTurn {
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    question = try c.decode(String.self, forKey: .question)
    answer = try c.decodeIfPresent(String.self, forKey: .answer) ?? ""
    citations = try c.decodeIfPresent([Citation].self, forKey: .citations) ?? []
    switch try c.decode(String.self, forKey: .status) {
    case "streaming": status = .streaming
    case "failed":
      let f = try c.decodeIfPresent(Failure.self, forKey: .error)
      status = .failed(title: f?.title ?? "Couldn’t answer", detail: f?.detail ?? "")
    default: status = .done
    }
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(question, forKey: .question)
    try c.encode(answer, forKey: .answer)
    try c.encode(citations, forKey: .citations)
    switch status {
    case .streaming: try c.encode("streaming", forKey: .status)
    case .done: try c.encode("done", forKey: .status)
    case .failed(let title, let detail):
      try c.encode("failed", forKey: .status)
      try c.encode(Failure(title: title, detail: detail), forKey: .error)
    }
  }
}

struct Chat: Codable, Identifiable {
  let id: UUID
  var turns: [ChatTurn]
  var createdAt: Date
  var updatedAt: Date
  var version: Int?

  mutating func settle() {
    for i in turns.indices where turns[i].isStreaming {
      turns[i].status =
        turns[i].answer.isEmpty
        ? .failed(title: "No answer", detail: "This answer stopped before it started.") : .done
    }
  }

  static func merge(server: [ChatTurn], local: [ChatTurn], base: [ChatTurn] = []) -> [ChatTurn] {
    let changed = local.filter { !base.contains($0) }
    let mine = Dictionary(changed.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    let theirs = Set(server.map(\.id))
    return server.map { mine[$0.id] ?? $0 } + local.filter { !theirs.contains($0.id) }
  }
}

enum AskScope: Hashable {
  case item(id: UUID, title: String)
  case topic(slug: String, title: String)

  var title: String {
    switch self {
    case .item(_, let title), .topic(_, let title): title
    }
  }
}

struct AskBody: Encodable {
  struct Exchange: Encodable, Equatable {
    let question: String
    let answer: String
  }

  static let historyLimit = 6

  let question: String
  let history: [Exchange]
  let item: String?
  let topic: String?
  let zone: String

  init(question: String, earlier: [ChatTurn], scope: AskScope?, zone: TimeZone = .current) {
    self.question = question
    self.zone = zone.identifier
    history = earlier
      .filter { if case .done = $0.status { !$0.answer.isEmpty } else { false } }
      .suffix(Self.historyLimit)
      .map { Exchange(question: $0.question, answer: $0.answer) }
    switch scope {
    case .item(let id, _):
      item = id.lower
      topic = nil
    case .topic(let slug, _):
      item = nil
      topic = slug
    case nil:
      item = nil
      topic = nil
    }
  }
}

struct ChatSummary: Codable, Identifiable {
  let id: UUID
  var questions: [String]
  let createdAt: Date
  var updatedAt: Date
  let version: Int

  var title: String { questions.first ?? "New chat" }
}

struct ItemChanges: Codable {
  let full: Bool
  let changed: [UUID]
  let deleted: [UUID]
  let until: String
}

struct CalendarDay: Codable, Hashable {
  let year: Int
  let month: Int
  let day: Int

  var text: String { String(format: "%04d-%02d-%02d", year, month, day) }
}

extension CalendarDay {
  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(String.self)
    guard let parts = raw.wholeMatch(of: /([0-9]{4})-([0-9]{2})-([0-9]{2})/) else {
      throw DecodingError.dataCorruptedError(in: container, debugDescription: "Bad day: \(raw)")
    }
    self.init(year: Int(parts.1)!, month: Int(parts.2)!, day: Int(parts.3)!)
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(text)
  }
}

struct AISettings: Codable, Hashable {
  struct Free: Codable, Hashable {
    let limit: Double?
    let spent: Double
    let resets: CalendarDay
  }

  struct Own: Codable, Hashable {
    var limit: Double?
    let spent: Double
  }

  struct Provider: Codable, Hashable, Identifiable {
    struct Key: Codable, Hashable {
      let hint: String
      let region: String?
      let added: Date
    }

    struct Model: Codable, Hashable, Identifiable {
      let id: String
      let name: String
    }

    struct Chosen: Codable, Hashable {
      var analysis: String
      var synthesis: String
      var ask: String
    }

    let id: String
    let name: String
    let placeholder: String
    let help: String
    let region: Bool
    let key: Key?
    let models: [Model]
    var chosen: Chosen
  }

  struct Voyage: Codable, Hashable {
    let id: String
    let name: String
    let placeholder: String
    let help: String
    let key: Provider.Key?
    let limit: Double?
    let spent: Double
  }

  let admin: Bool
  let keys: Bool
  var provider: String?
  let free: Free
  var own: Own
  var voyage: Voyage? = nil
  var providers: [Provider]
}

struct TagCount: Codable, Hashable {
  let tag: String
  let count: Int
}

struct User: Codable, Hashable {
  let id: UUID
  let email: String
  let displayName: String?
  var phone: String? = nil
  let createdAt: Date
  var aiConsentAt: Date? = nil
}

struct Session: Codable, Equatable {
  let accessToken: String
  let refreshToken: String
  let user: User
}

/// The body of SuperTokens' sign-in and sign-up responses. A refusal is still
/// a 200, with a status instead of "OK". Its keys are camelCase, so it is read
/// with a plain JSONDecoder.
struct AuthResult: Decodable {
  struct FieldError: Decodable {
    let id: String
    let error: String
  }

  let status: String
  let formFields: [FieldError]?
  let message: String?
  let reason: String?

  var problem: String? {
    switch status {
    case "OK": nil
    case "WRONG_CREDENTIALS_ERROR": "Incorrect email or password."
    case "FIELD_ERROR": formFields?.first?.error ?? "Check your email and password."
    default: message ?? reason ?? "Something went wrong. Try again."
    }
  }
}

struct IngestResponse: Codable { let item: ItemSummary }
struct SearchResponse: Codable { let hits: [SearchHit] }
struct TagsResponse: Codable { let tags: [TagCount] }
struct RelatedResponse: Codable {
  let inWiki: [TopicPageSummary]
  let related: [ItemSummary]
}
struct DeviceResponse: Codable { let id: String }
struct BusyCount: Codable { let count: Int }

extension UUID {
  nonisolated var lower: String { uuidString.lowercased() }
}

extension JSONDecoder {
  nonisolated static var api: JSONDecoder {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    d.dateDecodingStrategy = .custom { decoder in
      let raw = try decoder.singleValueContainer().decode(String.self)
      guard let date = ISODate.parse(raw) else {
        throw DecodingError.dataCorrupted(
          .init(codingPath: decoder.codingPath, debugDescription: "Bad date: \(raw)"))
      }
      return date
    }
    return d
  }
}

extension JSONEncoder {
  static var api: JSONEncoder {
    let e = JSONEncoder()
    e.keyEncodingStrategy = .convertToSnakeCase
    e.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
    return e
  }
}

/// Pydantic writes datetimes with microseconds ("…T19:54:13.728123Z"), with
/// no fraction on a whole second, and with no zone when the value has none
/// (UTC).
nonisolated enum ISODate {
  private static let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
  private static let whole = Date.ISO8601FormatStyle()

  static func parse(_ raw: String) -> Date? {
    let zoned = raw.hasSuffix("Z") || raw.drop { $0 != "T" }.contains { $0 == "+" || $0 == "-" }
    let s = zoned ? raw : raw + "Z"
    return read(s, withFraction) ?? read(s, whole)
  }

  /// `ISO8601FormatStyle.parse` stops where the timestamp ends and takes whatever
  /// follows it.
  private static func read(_ s: String, _ style: Date.ISO8601FormatStyle) -> Date? {
    guard let (end, date) = try? style.consuming(s, startingAt: s.startIndex, in: s.startIndex..<s.endIndex),
      end == s.endIndex
    else { return nil }
    return date
  }
}
