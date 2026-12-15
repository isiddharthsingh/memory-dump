import Foundation

enum Format {
  static let offline = "Offline · showing your saved copy"

  static func domain(_ url: String) -> String {
    if isUploadedFile(url) { return url.split(separator: "/").last.map(String.init) ?? url }
    let host = url.firstMatch(of: /^[a-z]+:\/\/([^\/?#]+)/.ignoresCase()).map { String($0.1) } ?? url
    return host.replacing(/^www\./.ignoresCase(), with: "")
  }

  static func path(_ url: String) -> String {
    let path = url.firstMatch(of: /^[a-z]+:\/\/[^\/?#]+([^?#]*)/.ignoresCase()).map { String($0.1) } ?? ""
    return path == "/" ? "" : path
  }

  struct Kind {
    let singular: String
    let plural: String
    let symbol: String
    let done: String
  }

  static let kinds = ["place", "recipe", "product", "media", "howto"]

  static func kind(_ kind: String?) -> Kind? {
    switch kind {
    case "place": Kind(singular: "Place", plural: "Places", symbol: "mappin.and.ellipse", done: "Been there")
    case "recipe": Kind(singular: "Recipe", plural: "Recipes", symbol: "fork.knife", done: "Made it")
    case "product": Kind(singular: "To buy", plural: "To buy", symbol: "bag", done: "Bought it")
    case "media": Kind(singular: "To watch or read", plural: "To watch & read", symbol: "play.rectangle", done: "Finished it")
    case "howto": Kind(singular: "How-to", plural: "How-tos", symbol: "checklist", done: "Tried it")
    default: nil
    }
  }

  static func doneLabel(_ kind: String?) -> String { Self.kind(kind)?.done ?? "Done" }

  static func isRightToLeft(_ text: String) -> Bool {
    let letters = text.unicodeScalars.lazy.filter(\.properties.isAlphabetic)
    let (rtl, all) = letters.reduce(into: (0, 0)) { count, letter in
      count.1 += 1
      switch letter.value {
      case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: count.0 += 1
      default: break
      }
    }
    return rtl * 2 > all
  }

  static func mapsURL(_ query: String) -> URL? {
    var parts = URLComponents(string: "https://maps.apple.com/")
    parts?.queryItems = [URLQueryItem(name: "q", value: query)]
    return parts?.url
  }

  static func youtubeURL(_ video: Keep.Row) -> URL? {
    let query = [video.name, video.by].map { $0.replacing(/(\.{3}|…)$/, with: "") }.joined(separator: " ")
    var parts = URLComponents(string: "https://www.youtube.com/results")
    parts?.queryItems = [URLQueryItem(name: "search_query", value: query.trimmingCharacters(in: .whitespaces))]
    let encoded = parts?.percentEncodedQuery?.replacing("+", with: "%2B")
    parts?.percentEncodedQuery = encoded
    return parts?.url
  }

  static func linkName(_ address: String) -> (name: String, at: String?) {
    let parts = address.split(separator: "/").map(String.init)
    guard parts.count == 3, ["github.com", "huggingface.co", "gitlab.com"].contains(parts[0]) else {
      return (address, nil)
    }
    return (parts[2], "\(parts[0]) · \(parts[1])")
  }

  struct SourceKind {
    let label: String
    let symbol: String
  }

  static func sourceKind(_ source: String) -> SourceKind {
    switch source {
    case "youtube": SourceKind(label: "Video", symbol: "play.fill")
    case "twitter": SourceKind(label: "Post", symbol: "xmark")
    case "instagram": SourceKind(label: "Post", symbol: "camera")
    case "reddit": SourceKind(label: "Post", symbol: "bubble.left.and.bubble.right")
    case "pdf": SourceKind(label: "PDF", symbol: "doc.text")
    case "image": SourceKind(label: "Image", symbol: "photo")
    default: SourceKind(label: "Article", symbol: "globe")
    }
  }

  static func source(ofURL url: String?) -> String {
    let host = url.map(domain) ?? ""
    if host.contains(/(^|\.)youtube\.com$|^youtu\.be$/) { return "youtube" }
    if host.contains(/(^|\.)(x|twitter)\.com$/) { return "twitter" }
    return "web"
  }

  /// Stable across launches, unlike Hasher.
  static func fnv1a(_ s: String) -> UInt32 {
    var h: UInt32 = 0x811C_9DC5
    for unit in s.utf16 {
      h ^= UInt32(unit)
      h = h &* 0x0100_0193
    }
    return h
  }

  static func sourceMeta(_ url: String, _ source: String) -> String {
    let kind = sourceKind(source).label
    return isUploadedFile(url) ? kind : "\(domain(url)) · \(kind)"
  }

  static func plural(_ n: Int, _ singular: String, _ pluralForm: String? = nil) -> String {
    "\(n) \(n == 1 ? singular : pluralForm ?? singular + "s")"
  }

  static func atLeast(_ n: Int) -> String {
    switch n {
    case ..<25: "\(n)+"
    case ..<50: "25+"
    default: "\(n / 50 * 50)+"
    }
  }

  static func money(_ usd: Double, short: Bool = false) -> String {
    if usd > 0, usd < 0.005 { return "<$0.01" }
    let amount = String(format: "%.2f", usd)
    return "$" + (short && amount.hasSuffix(".00") ? String(amount.dropLast(3)) : amount)
  }

  static func day(_ day: CalendarDay, calendar: Calendar = .current) -> String {
    var gregorian = Calendar(identifier: .gregorian)
    gregorian.timeZone = calendar.timeZone
    guard let noon = gregorian.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
    else { return day.text }
    return noon.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).month(.abbreviated).day())
  }

  static func daysAgo(_ date: Date, now: Date = .now) -> Int {
    let cal = Calendar.current
    let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day ?? 0
    return max(0, days)
  }

  static func relativeTime(_ date: Date, now: Date = .now) -> String {
    let minutes = Int(now.timeIntervalSince(date) / 60)
    let days = daysAgo(date, now: now)
    if days == 0 {
      if minutes < 1 { return "just now" }
      if minutes < 60 { return "\(minutes)m ago" }
      return "\(minutes / 60)h ago"
    }
    if days == 1 { return "yesterday" }
    if days < 30 { return "\(days) days ago" }
    let sameYear = Calendar.current.isDate(date, equalTo: now, toGranularity: .year)
    return date.formatted(sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
  }

  private static let acronyms: [String: String] = Dictionary(
    uniqueKeysWithValues: [
      "AI", "LLM", "LLMs", "ML", "NLP", "API", "APIs", "GPU", "GPUs", "CPU", "RAG", "UI",
      "UX", "SQL", "HTTP", "CSS", "HTML", "AWS", "GPT", "RL", "RLHF", "PDF", "URL", "CEO",
      "iOS", "macOS", "JS", "TS", "YC", "VC",
    ].map { ($0.lowercased(), $0) })

  private static func fixWord(_ word: String) -> String { acronyms[word.lowercased()] ?? word }

  static func topicTitle(_ titleOrSlug: String) -> String {
    let words = titleOrSlug.contains(" ") ? titleOrSlug.split(separator: " ") : titleOrSlug.split(separator: "-")
    return words.map { w in
      let word = String(w)
      let fixed = fixWord(word)
      return fixed != word ? fixed : word.prefix(1).uppercased() + word.dropFirst()
    }.joined(separator: " ")
  }

  static func humanizeTag(_ tag: String) -> String {
    let words = tag.split(separator: "-").map { fixWord(String($0)) }
    guard let first = words.first else { return tag }
    return ([first.prefix(1).uppercased() + first.dropFirst()] + words.dropFirst()).joined(separator: " ")
  }

  static func initials(_ nameOrEmail: String) -> String {
    let base = nameOrEmail.split(separator: "@").first.map(String.init) ?? nameOrEmail
    let parts = base.split(whereSeparator: { " ._-".contains($0) })
    let letters = parts.count >= 2 ? String(parts[0].prefix(1) + parts[1].prefix(1)) : String(base.prefix(2))
    return letters.uppercased()
  }

  static func isUploadedFile(_ url: String) -> Bool { url.hasPrefix("file://") }

  static func friendlyIngestError(_ raw: String?, url: String = "") -> String {
    if let refusal = Refusal(itemError: raw) { return refusal.title }
    if isUploadedFile(url) { return "Couldn’t process this file" }
    let e = raw ?? ""
    if e.hasPrefix("NotPublic") { return "This link points to a private network" }
    if e.hasPrefix("TooLarge") { return "This page is too large to save" }
    if e.hasPrefix("TimeoutError") { return "The site took too long to answer" }
    if e.contains(/(?i)name or service not known|nodename nor servname|getaddrinfo|connecterror|connection refused/) {
      return "Couldn’t reach this site"
    }
    if e.contains(/(?i)timed? ?out|timeout/) { return "The site took too long to respond" }
    if e.contains(/(?i)\b(401|403)\b|forbidden|unauthori[sz]ed/) { return "The site blocked access" }
    if e.contains(/(?i)\b404\b|not found/) { return "Page not found" }
    if e.contains(/(?i)credit balance/) { return "AI provider is out of credits" }
    return "Couldn’t save this link"
  }

  static func friendlyAskError(_ error: Error, scoped: Bool = false) -> (title: String, detail: String) {
    switch error {
    case is URLError: ("Can’t connect to Memory Dump", "Check your connection and try again.")
    case APIError.http(429, _, _): ("Hourly limit reached", "Try again in a little while.")
    case APIError.refused(let refusal): (refusal.title, refusal.detail)
    case APIError.http(503, let detail, _) where !detail.isEmpty: ("Ask is unavailable right now", detail)
    case APIError.updateRequired: ("Update Memory Dump", error.localizedDescription)
    case APIError.signedOut: ("You’ve been signed out", "Sign in again to keep asking.")
    case APIError.http(404, _, _) where scoped:
      ("It’s no longer in your library", "The item or topic this chat is about was deleted.")
    default: ("Couldn’t get an answer", "Something went wrong. Try again.")
    }
  }
}

extension Refusal {
  var title: String {
    switch reason {
    case .spendLimit: "This month’s limit is reached"
    case .consentOff: "AI processing is off"
    case .ownKey: "Your own API key couldn’t do this"
    }
  }
}

struct ReaderContent: Equatable {
  enum Section: String, CaseIterable {
    case body = "Body", transcript = "Transcript", tweet = "Tweet", description = "Description", summary = "Summary"
  }

  let body: String?
  let bodySection: Section?
  let post: String?
  let note: String?
  let author: String?
  let isStub: Bool
  var onScreen: String? = nil
  var transcript: String? = nil
  var caption: String? = nil

  var isEmptyPost: Bool { onScreen == nil && transcript == nil && caption == nil }

  func isReel(_ url: String) -> Bool { transcript != nil || url.contains("/reel/") }

  init(rawText: String?) {
    guard let rawText, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      self.init(body: nil, bodySection: nil, post: nil, note: nil, author: nil, isStub: true)
      return
    }
    var sections: [String: String] = [:]
    for chunk in rawText.split(separator: /\n\n+/) {
      let trimmed = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let m = trimmed.wholeMatch(of: /(?s)([A-Za-z][A-Za-z ]+?):\s*(.*)/) else { continue }
      let key = m.1.trimmingCharacters(in: .whitespaces)
      if sections[key] == nil { sections[key] = m.2.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    let section = Section.allCases.first { sections[$0.rawValue]?.isEmpty == false }
    let body = section.flatMap { sections[$0.rawValue] }
    self.init(
      body: body, bodySection: section, post: sections["Tweet"], note: sections["User note"],
      author: sections["Author"] ?? sections["Channel"], isStub: (body?.count ?? 0) < 40)
    let present = { (key: String) in sections[key].flatMap { $0.isEmpty ? nil : $0 } }
    onScreen = present("On screen")
    transcript = present("Transcript")
    caption = present("Description")
  }

  private init(
    body: String?, bodySection: Section?, post: String?, note: String?, author: String?, isStub: Bool
  ) {
    self.body = body
    self.bodySection = bodySection
    self.post = post
    self.note = note
    self.author = author
    self.isStub = isStub
  }
}
