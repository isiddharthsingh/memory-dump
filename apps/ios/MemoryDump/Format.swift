import Foundation

/// Display helpers, ported from the Expo app's lib/format.ts.
enum Format {
  /// Subtitle for a list showing its saved copy because the server is out of reach.
  static let offline = "Offline · showing your saved copy"

  /// "https://www.karpathy.github.io/2019/..." → "karpathy.github.io". Uploaded
  /// files give their name: "file://<id>/report.pdf" → "report.pdf".
  static func domain(_ url: String) -> String {
    if isUploadedFile(url) { return url.split(separator: "/").last.map(String.init) ?? url }
    let host = url.firstMatch(of: /^[a-z]+:\/\/([^\/?#]+)/.ignoresCase()).map { String($0.1) } ?? url
    return host.replacing(/^www\./.ignoresCase(), with: "")
  }

  /// Path part of a URL, for rows whose only identity is the link itself.
  static func path(_ url: String) -> String {
    let path = url.firstMatch(of: /^[a-z]+:\/\/[^\/?#]+([^?#]*)/.ignoresCase()).map { String($0.1) } ?? ""
    return path == "/" ? "" : path
  }

  /// How a kind of save (a place, a recipe…) reads in the app.
  struct Kind {
    /// One save of the kind, on its card in the reader.
    let singular: String
    /// The Library chip: every save of the kind.
    let plural: String
    let symbol: String
    /// What marking it done says.
    let done: String
  }

  /// The kinds the Library lists by, in chip order. "other" and saves with no
  /// kind yet have no list of their own.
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

  /// "Been there" for a place, "Done" for a save with no kind of its own.
  static func doneLabel(_ kind: String?) -> String { Self.kind(kind)?.done ?? "Done" }

  /// Whether the text's first letter is in a script written right to left
  /// (Urdu, Arabic, Hebrew), so a line of it aligns to the right.
  static func isRightToLeft(_ text: String) -> Bool {
    guard let first = text.unicodeScalars.first(where: { $0.properties.isAlphabetic }) else { return false }
    return (0x0590...0x08FF).contains(first.value) || (0xFB1D...0xFDFF).contains(first.value)
      || (0xFE70...0xFEFF).contains(first.value)
  }

  /// Apple Maps, searching for a place by its name and address.
  static func mapsURL(_ query: String) -> URL? {
    var parts = URLComponents(string: "https://maps.apple.com/")
    parts?.queryItems = [URLQueryItem(name: "q", value: query)]
    return parts?.url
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

  /// The source a link is filed under, from its host alone: "youtube",
  /// "twitter" or "web". For search hits and citations, which carry no source.
  static func source(ofURL url: String?) -> String {
    let host = url.map(domain) ?? ""
    if host.contains(/(^|\.)youtube\.com$|^youtu\.be$/) { return "youtube" }
    if host.contains(/(^|\.)(x|twitter)\.com$/) { return "twitter" }
    return "web"
  }

  /// FNV-1a over UTF-16 units. Stable across launches, unlike Hasher, so a
  /// pick or a color keyed on it stays put.
  static func fnv1a(_ s: String) -> UInt32 {
    var h: UInt32 = 0x811C_9DC5
    for unit in s.utf16 {
      h ^= UInt32(unit)
      h = h &* 0x0100_0193
    }
    return h
  }

  /// "karpathy.github.io · Article". Shared files are stored as `file://<id>/<name>`
  /// with the name as their title, so they get only the kind.
  static func sourceMeta(_ url: String, _ source: String) -> String {
    let kind = sourceKind(source).label
    return isUploadedFile(url) ? kind : "\(domain(url)) · \(kind)"
  }

  static func plural(_ n: Int, _ singular: String, _ pluralForm: String? = nil) -> String {
    "\(n) \(n == 1 ? singular : pluralForm ?? singular + "s")"
  }

  /// "At least n" in round steps: 25+, 50+, then every 50 (100+, 150+, …).
  static func atLeast(_ n: Int) -> String {
    switch n {
    case ..<25: "\(n)+"
    case ..<50: "25+"
    default: "\(n / 50 * 50)+"
    }
  }

  /// US dollars: "$0.42", "$12.50", "$0.00" for nothing, and "<$0.01" for an
  /// amount that would round to nothing. `short` drops the cents of a whole
  /// amount: "$3".
  static func money(_ usd: Double, short: Bool = false) -> String {
    if usd > 0, usd < 0.005 { return "<$0.01" }
    let amount = String(format: "%.2f", usd)
    return "$" + (short && amount.hasSuffix(".00") ? String(amount.dropLast(3)) : amount)
  }

  /// "2026-12-01" → "Dec 1": a day the server names without a time, so it is
  /// that day wherever the phone is.
  static func day(_ ymd: String) -> String {
    let parts = ymd.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3,
      let date = Calendar(identifier: .gregorian).date(
        from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    else { return ymd }
    return date.formatted(.dateTime.month(.abbreviated).day())
  }

  static func daysAgo(_ date: Date, now: Date = .now) -> Int {
    let cal = Calendar.current
    let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day ?? 0
    return max(0, days)
  }

  /// "just now", "3h ago", "yesterday", "5 days ago", "Apr 25".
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

  /// Topic titles come from slugs on older pages ("Llm Scaling"); fix acronym casing.
  static func topicTitle(_ titleOrSlug: String) -> String {
    let words = titleOrSlug.contains(" ") ? titleOrSlug.split(separator: " ") : titleOrSlug.split(separator: "-")
    return words.map { w in
      let word = String(w)
      let fixed = fixWord(word)
      return fixed != word ? fixed : word.prefix(1).uppercased() + word.dropFirst()
    }.joined(separator: " ")
  }

  /// Tags are kebab-case slugs: "neural-network-training" → "Neural network training".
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

  /// Shared PDFs and images are stored as `file://<id>/<name>` and deleted once processed.
  static func isUploadedFile(_ url: String) -> Bool { url.hasPrefix("file://") }

  /// A failed save whose reason is the account and not the link: the month's
  /// spend limit, the user's own key at their provider, or AI processing the
  /// account hasn't agreed to. For each the server writes the sentence to show
  /// after the error's name, saying which and what to do. Nil for every other
  /// failure.
  static func accountIngestError(_ raw: String?) -> (title: String, detail: String)? {
    let titles = [
      ("SpendLimitReached: ", "This month’s limit is reached"),
      ("ProviderError: ", "Your own API key couldn’t do this"),
      ("ConsentRequired: ", "AI processing is off"),
    ]
    let e = raw ?? ""
    guard let (prefix, title) = titles.first(where: { e.hasPrefix($0.0) }) else { return nil }
    return (title, String(e.dropFirst(prefix.count)))
  }

  /// The worker stores exception text; show people what happened instead.
  static func friendlyIngestError(_ raw: String?, url: String = "") -> String {
    if let account = accountIngestError(raw) { return account.title }
    if isUploadedFile(url) { return "Couldn’t process this file" }
    let e = raw ?? ""
    // The server only fetches addresses on the open internet, pages up to
    // 5 MB, and waits only so long for a site.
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

  static func friendlyAskError(_ error: Error) -> (title: String, detail: String) {
    let raw = error.localizedDescription
    if raw.contains(/(?i)credit balance/) {
      return ("Ask is unavailable right now", "The AI service turned the request down. Try again later.")
    }
    if error is URLError {
      return ("Can’t connect to Memory Dump", "Check your connection and try again.")
    }
    if case APIError.http(429, _, _) = error {
      return ("Hourly limit reached", "Try again in a little while.")
    }
    // The month's free amount is used up, or the limit on their own key is
    // reached; the server says which.
    if case APIError.http(402, let detail, _) = error, !detail.isEmpty {
      return ("This month’s limit is reached", detail)
    }
    // Their own key was turned down by its provider; the server says how.
    if case APIError.http(424, let detail, _) = error, !detail.isEmpty {
      return ("Your own API key couldn’t do this", detail)
    }
    // The account withdrew its consent to AI processing (or never gave it).
    if case APIError.http(403, let detail, _) = error, !detail.isEmpty {
      return ("AI processing is off", detail)
    }
    // Claude or Voyage is out for a moment, and the server says so.
    if case APIError.http(503, let detail, _) = error, !detail.isEmpty {
      return ("Ask is unavailable right now", detail)
    }
    if case APIError.updateRequired = error {
      return ("Update Memory Dump", error.localizedDescription)
    }
    if (error as? APIError) == .signedOut {
      return ("You’ve been signed out", "Sign in again to keep asking.")
    }
    // A chat about one item or topic that has since been deleted: the server's
    // two answers for it, not any 404.
    if case APIError.http(404, let detail, _) = error, ["Item not found", "Topic page not found"].contains(detail) {
      return ("It’s no longer in your library", "The item or topic this chat is about was deleted.")
    }
    return ("Couldn’t get an answer", "Something went wrong. Try again.")
  }
}

/// Picks the readable part of `raw_text`, which extractors write as sections
/// like "Title: …", "Body:\n…", "Transcript:\n…", "User note:\n…".
/// Ported from the Expo app's lib/readerContent.ts.
struct ReaderContent: Equatable {
  let body: String?
  /// The section the body came from: "Body", "Transcript", "Tweet"…
  let bodySection: String?
  /// A post's own text. Its body is the article it links to, when there is one.
  let post: String?
  let note: String?
  /// The video's channel or the post's author.
  let author: String?
  let isStub: Bool
  /// A reel's text read from its frames, what was said in it, and the
  /// post's caption: what "From the reel" shows, ready to copy.
  var onScreen: String? = nil
  var transcript: String? = nil
  var caption: String? = nil

  private static let bodyPriority = ["Body", "Transcript", "Tweet", "Description", "Summary"]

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
    let section = Self.bodyPriority.first { sections[$0]?.isEmpty == false }
    let body = section.flatMap { sections[$0] }
    // A post that links to a video carries the video's Channel too, after its own Author.
    self.init(
      body: body, bodySection: section, post: sections["Tweet"], note: sections["User note"],
      author: sections["Author"] ?? sections["Channel"], isStub: (body?.count ?? 0) < 40)
    let present = { (key: String) in sections[key].flatMap { $0.isEmpty ? nil : $0 } }
    onScreen = present("On screen")
    transcript = present("Transcript")
    caption = present("Description")
  }

  private init(
    body: String?, bodySection: String?, post: String?, note: String?, author: String?, isStub: Bool
  ) {
    self.body = body
    self.bodySection = bodySection
    self.post = post
    self.note = note
    self.author = author
    self.isStub = isStub
  }
}
