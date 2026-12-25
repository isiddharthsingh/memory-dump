import SwiftUI

protocol ReaderSource {
  func item(_ id: UUID) async throws -> ItemDetail
  func related(_ id: UUID) async throws -> RelatedResponse
  func wikiPage(_ slug: String) async throws -> TopicPageDetail
}

extension APIClient: ReaderSource {}

@Observable
final class ItemReaderModel {
  let id: UUID
  private(set) var item: ItemDetail?
  private(set) var error: Error?
  private(set) var related: RelatedResponse?
  private(set) var reader = ReaderContent(rawText: nil)
  private(set) var fullBlocks: [MarkdownBlock] = []
  private(set) var previewBlocks: [MarkdownBlock]?
  private(set) var readMinutes = 0
  var retrying = false
  private(set) var retryError: String?

  private let api: any ReaderSource & Sendable
  private let phone: any ReaderSource
  private var hasLatestRelated = false

  private static let relatedCards = 5
  private static let previewMaxChars = 1200
  private static let collapseThreshold = 1600

  init(
    id: UUID, api: any ReaderSource & Sendable = APIClient.shared, phone: any ReaderSource = APIClient.saved
  ) {
    self.id = id
    self.api = api
    self.phone = phone
  }

  func load() async {
    if item == nil, let saved = try? await phone.item(id) { apply(saved) }
    // Both are asked for before the stored cards show, whose pictures can take every connection.
    let isReady = item?.status == .ready, asksForRelated = isReady && !hasLatestRelated
    async let latestItem = api.item(id)
    async let latestRelated = asksForRelated ? try? api.related(id) : nil
    if isReady, related == nil { related = await savedRelated(whole: true) }
    do {
      let item = try await latestItem
      apply(item)
      error = nil
      guard item.status == .ready, !hasLatestRelated else { return }
      var latest = await latestRelated
      if latest == nil {
        if related == nil { related = await savedRelated(whole: false) }
        latest = try? await api.related(id)
      }
      if let latest {
        related = RelatedResponse(
          inWiki: latest.inWiki.keepingPlaces(of: related?.inWiki ?? []),
          related: Array(latest.related.prefix(Self.relatedCards)).keepingPlaces(of: related?.related ?? []))
        hasLatestRelated = true
      }
    } catch {
      if item == nil { self.error = error }
    }
  }

  /// A save or topic that isn't on the phone may be deleted. It's left out, and `whole` gives nothing then.
  private func savedRelated(whole: Bool) async -> RelatedResponse? {
    guard let saved = try? await phone.related(id) else { return nil }
    let cards = saved.related.prefix(Self.relatedCards)
    var topicsHere: [TopicPageSummary] = [], cardsHere: [ItemSummary] = []
    for topic in saved.inWiki {
      if (try? await phone.wikiPage(topic.slug)) != nil { topicsHere.append(topic) }
    }
    for card in cards {
      if (try? await phone.item(card.id)) != nil { cardsHere.append(card) }
    }
    if whole, topicsHere.count < saved.inWiki.count || cardsHere.count < cards.count { return nil }
    return RelatedResponse(inWiki: topicsHere, related: cardsHere)
  }

  func pollWhileBusy() async {
    while !Task.isCancelled {
      try? await Task.sleep(for: .seconds(2))
      if item?.status.isBusy == true { await load() }
    }
  }

  func retry() async {
    retrying = true
    defer { retrying = false }
    do {
      apply(try await APIClient.shared.retryItem(id))
      retryError = nil
    } catch {
      Haptics.error()
      retryError = error.localizedDescription
    }
  }

  func setDone(_ done: Bool) async {
    if let item = try? await APIClient.shared.setDone(id, done) {
      apply(item)
      Haptics.success()
    } else {
      Haptics.error()
    }
  }

  func delete() async -> Bool {
    guard (try? await APIClient.shared.deleteItem(id)) != nil else { return false }
    await AppModel.forgetDeleted(id)
    ImageCache.forget(item?.thumbnailUrl)
    return true
  }

  private func apply(_ item: ItemDetail) {
    let rawChanged = item.rawText != self.item?.rawText || self.item?.title != item.title
    self.item = item
    guard rawChanged else { return }
    reader = ReaderContent(rawText: item.rawText)
    var body = reader.body
    if let b = body, let t = item.title?.trimmingCharacters(in: .whitespaces), !t.isEmpty, b.hasPrefix(t) {
      body = String(b.dropFirst(t.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    body = body.map(Self.paragraphs)
    fullBlocks = body.map(MarkdownBlocks.parse) ?? []
    readMinutes = body.map { max(1, ($0.split(whereSeparator: \.isWhitespace).count + 115) / 230) } ?? 0
    previewBlocks = body.flatMap(Self.preview).map(MarkdownBlocks.parse)
  }

  static func paragraphs(_ body: String) -> String {
    var out: [String] = []
    var fence: Substring?
    for line in body.split(separator: "\n") {
      let start = line.drop { $0 == " " }
      if let open = fence {
        out[out.count - 1] += "\n" + line
        if start.hasPrefix(open) { fence = nil }
      } else {
        out.append(String(line))
        if start.hasPrefix("```") || start.hasPrefix("~~~") { fence = start.prefix(3) }
      }
    }
    return out.joined(separator: "\n\n")
  }

  static func preview(of body: String) -> String? {
    guard body.count > collapseThreshold else { return nil }
    let slice = String(body.prefix(previewMaxChars))
    if let r = slice.range(of: "\n\n", options: .backwards), slice.distance(from: slice.startIndex, to: r.lowerBound) > 400 {
      return String(slice[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let r = slice.range(of: ". ", options: .backwards), slice.distance(from: slice.startIndex, to: r.lowerBound) > 400 {
      return String(slice[...r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return slice.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
  }
}

extension Array where Element: Identifiable {
  /// The same elements, with those already in `shown` left where they are on screen.
  func keepingPlaces(of shown: [Element]) -> [Element] {
    let latest = Dictionary(map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let before = Set(shown.map(\.id))
    var new = filter { !before.contains($0.id) }[...]
    return shown.compactMap { latest[$0.id] ?? new.popFirst() } + new
  }
}

struct ItemReaderView: View {
  @Environment(AppModel.self) private var app
  @Environment(Router.self) private var router
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var model: ItemReaderModel
  @State private var expanded = false
  @State private var noteOpen = false
  @State private var confirmDelete = false
  @State private var topInset: CGFloat = 0
  @State private var heroUnderBars = true

  private static let maxTags = 3

  init(id: UUID) {
    _model = State(initialValue: ItemReaderModel(id: id))
  }

  var body: some View {
    Group {
      if let item = model.item {
        reader(item)
      } else if let error = model.error {
        ErrorNotice(title: "Couldn’t open this item", detail: error.localizedDescription) {
          Task { await model.load() }
        }
        .padding(20)
      } else {
        ProgressView()
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topInset = $0 }
    .background(Palette.ground)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.hidden, for: .tabBar)
    .task { await model.load() }
    .task { await model.pollWhileBusy() }
    .onChange(of: app.libraryVersion) { Task { await model.load() } }
  }

  private func reader(_ it: ItemDetail) -> some View {
    let title = it.title ?? Format.domain(it.url)
    let note = it.shareText ?? model.reader.note
    let style = ItemCardView.style(source: it.source, url: it.url, hasImage: it.thumbnailUrl != nil)
    let isPost = if case .post = style { true } else { false }
    let post = it.source == "twitter" ? model.reader.post : nil
    let heroIsColored = isPost || (it.thumbnailUrl == nil && it.platform != nil)
    let hasArticle = it.source != "twitter" || (model.reader.bodySection.map { $0 != .tweet } ?? false)
    return ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        ReaderHero(
          item: it, style: style, author: model.reader.author,
          postText: post ?? title, topInset: topInset
        ) { open(it) }

        if !isPost {
          Text(title)
            .font(.readingTitle)
            .foregroundStyle(Palette.ink)
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .accessibilityAddTraits(.isHeader)
          byline(it)
        }
        if let at = it.remindAt {
          Button { app.remind(ReminderTarget(it)) } label: { ReminderTag(date: at) }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .accessibilityLabel("Reminder \(ReminderChoice.describe(at)). Change it.")
        }
        if TryOne.shared.isTodaysPick(it.id), !it.isDone {
          TodaysTryBanner(item: it)
        }
        tags(it.tags ?? []).padding(.top, isPost ? 18 : 14)
        status(it).padding(.horizontal, 16).padding(.top, 20)
        if let note { noteCard(note) }
        if let summary = it.summary { gist(summary) }
        if it.status == .ready {
          KindCard(item: it) { done in Task { await model.setDone(done) } }
        }
        if it.status == .ready, it.source == "instagram", !model.reader.isEmptyPost || it.keeps?.isEmpty == false {
          if let keeps = it.keeps, !keeps.isEmpty {
            KeepsCard(title: model.reader.isReel(it.url) ? "From the reel" : "From the post", keeps: keeps)
          }
          OriginalTextRow(content: model.reader)
        } else if it.status == .ready, hasArticle {
          article
        }
        connections
        details(it)
      }
      .padding(.bottom, 24)
    }
    .ignoresSafeArea(edges: .top)
    .contentMargins(.top, topInset, for: .scrollIndicators)
    .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top < 150 } action: {
      heroUnderBars = $1
    }
    .scrollEdgeEffectHidden(heroUnderBars, for: .top)
    .safeAreaBar(edge: .bottom) { actionBar(it, title: title) }
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu("More actions", systemImage: "ellipsis") {
          if it.status != .failed {
            Button(it.remindAt == nil ? "Remind me…" : "Change reminder…", systemImage: "bell") {
              app.remind(ReminderTarget(it))
            }
          }
          Button("Add note", systemImage: "square.and.pencil") { noteOpen = true }
          if it.status == .ready {
            if it.isDone {
              Button("Not done", systemImage: "arrow.uturn.backward") { Task { await model.setDone(false) } }
            } else {
              Button(Format.doneLabel(it.kind), systemImage: "checkmark.circle") {
                Task { await model.setDone(true) }
              }
            }
          }
          ShareLink(item: it.url, subject: Text(title)) { Label("Share", systemImage: "square.and.arrow.up") }
          Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
        }
        .tint(heroIsColored && heroUnderBars ? .white : nil)
      }
    }
    .confirmationDialog("Delete this item?", isPresented: $confirmDelete, titleVisibility: .visible) {
      Button("Delete", role: .destructive) {
        Task { if await model.delete() { Haptics.success(); dismiss() } else { Haptics.error() } }
      }
    }
    .sheet(isPresented: $noteOpen) {
      NoteEditor(itemId: it.id, title: title) { await model.load() }.closesOnShow()
    }
  }

  private func open(_ it: ItemDetail) {
    if let url = URL(string: it.url) { openURL(url) }
  }

  private func byline(_ it: ItemDetail) -> some View {
    let saved = "Saved \(Format.relativeTime(it.createdAt))"
    let name = (model.reader.author ?? it.people?.first).map {
      Text($0).fontWeight(.semibold).foregroundStyle(Palette.ink)
    }
    return Group {
      if let name, it.source == "youtube" {
        Text("\(name) · \(saved)")
      } else if let name {
        Text("By \(name) · \(saved)")
      } else {
        Text(saved)
      }
    }
    .font(.subheadline)
    .foregroundStyle(Palette.ink2)
    .padding(.horizontal, 20)
    .padding(.top, 10)
  }

  @ViewBuilder private func tags(_ tags: [String]) -> some View {
    if !tags.isEmpty {
      FlowLayout(spacing: 8) {
        ForEach(tags.prefix(Self.maxTags), id: \.self) {
          Pill(label: Format.humanizeTag($0), fill: Swatch.topic($0).fill, ink: Palette.onPastel)
        }
        if tags.count > Self.maxTags { Pill(label: "+\(tags.count - Self.maxTags)") }
      }
      .padding(.horizontal, 20)
    }
  }

  @ViewBuilder private func status(_ it: ItemDetail) -> some View {
    if it.status == .failed {
      if Format.isUploadedFile(it.url) {
        ErrorNotice(
          title: Format.friendlyIngestError(it.error, url: it.url),
          detail: "The file isn’t kept after a failed save. Share it to Memory Dump again to try once more.")
      } else {
        ErrorNotice(
          title: Format.friendlyIngestError(it.error, url: it.url),
          detail: model.retryError ?? Refusal(itemError: it.error)?.detail
            ?? "We couldn’t fetch \(Format.domain(it.url)). Check the link, or try again."
        ) { Task { await model.retry() } }
      }
    } else if it.status != .ready {
      HStack(spacing: 10) {
        StatusBadge(status: it.status)
        Text("Summarizing and filing this link. It’ll be ready in a moment.")
          .font(.subheadline).foregroundStyle(Palette.ink2)
      }
      .padding(.horizontal, 4)
    }
  }

  private func noteCard(_ note: String) -> some View {
    Button {
      noteOpen = true
    } label: {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Eyebrow("Your note", color: Swatch.mint.ink)
          Spacer()
          Image(systemName: "square.and.pencil").font(.footnote.weight(.semibold)).foregroundStyle(Swatch.mint.ink)
        }
        Text(note)
          .font(.display(19, .semibold, relativeTo: .body))
          .foregroundStyle(Palette.onPastel)
          .multilineTextAlignment(.leading)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(EdgeInsets(top: 16, leading: 18, bottom: 18, trailing: 18))
      .background(Swatch.mint.fill, in: .rect(cornerRadius: 22))
      .shadow(color: Palette.shadow(0.08), radius: 8, y: 6)
      .rotationEffect(.degrees(-1.5))
    }
    .buttonStyle(PressableCardStyle())
    .accessibilityHint("Edit your note")
    .padding(.horizontal, 22)
    .padding(.top, 24)
  }

  private func gist(_ summary: String) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Label("The gist", systemImage: "sparkle").font(.footnote.weight(.bold)).foregroundStyle(Palette.accent)
      Text(summary).font(.body).foregroundStyle(Palette.inkReading).lineSpacing(4)
    }
    .padding(EdgeInsets(top: 18, leading: 20, bottom: 20, trailing: 20))
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Palette.card, in: .rect(cornerRadius: 24))
    .padding(.horizontal, 16)
    .padding(.top, 22)
  }

  private var article: some View {
    let readable = !model.fullBlocks.isEmpty && !model.reader.isStub
    return VStack(alignment: .leading, spacing: 12) {
      Eyebrow(readable ? articleLabel : "The article")
      if readable {
        MarkdownView(blocks: model.previewBlocks != nil && !expanded ? model.previewBlocks! : model.fullBlocks)
        if model.previewBlocks != nil {
          Button {
            expanded.toggle()
          } label: {
            Text(expanded ? "Show less" : "Continue reading")
              .font(.subheadline.weight(.bold))
              .foregroundStyle(Palette.onInk)
              .frame(maxWidth: .infinity, minHeight: 46)
              .background(Palette.ink, in: .capsule)
          }
          .buttonStyle(PressableCardStyle())
          .padding(.top, 4)
        }
      } else {
        Text("There’s no readable version of this page. It may be paywalled or behind a bot wall. Open the original to read it.")
          .font(.callout)
          .foregroundStyle(Palette.ink2)
      }
    }
    .padding(20)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Palette.card, in: .rect(cornerRadius: 24))
    .padding(.horizontal, 16)
    .padding(.top, 16)
  }

  private var articleLabel: String {
    switch model.reader.bodySection {
    case .transcript: "Transcript"
    case .description, .summary: "Description"
    default: model.item?.source == "reddit" ? "The post" : "The article · \(model.readMinutes) min read"
    }
  }

  @ViewBuilder private var connections: some View {
    if let related = model.related {
      if !related.inWiki.isEmpty {
        section("In your wiki") {
          LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(related.inWiki) { tp in
              Button { router.push(.wiki(tp.slug)) } label: { TopicTile(page: tp) }
                .buttonStyle(PressableCardStyle())
            }
          }
          .padding(.horizontal, 16)
        }
      }
      if !related.related.isEmpty {
        section("More like this") {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 10) {
              ForEach(related.related) { r in
                let card = MiniCard(item: r)
                Button { router.push(.item(r.id)) } label: { card }
                  .buttonStyle(PressableCardStyle())
                  .accessibilityLabel("\(card.title), \(card.meta)")
              }
            }
            .padding(.horizontal, 16)
          }
          .endsAtSideBars()
        }
      }
    }
  }

  @ViewBuilder private func details(_ it: ItemDetail) -> some View {
    let people = it.people ?? []
    let mentions = (it.handles ?? []) + (it.brandsProducts ?? [])
    let topics = (it.topics ?? []).map(Format.humanizeTag)
    if !(people.isEmpty && mentions.isEmpty && topics.isEmpty) {
      section("Pulled from this save") {
        VStack(alignment: .leading, spacing: 16) {
          ForEach([("People", people), ("Mentioned", mentions), ("Topics", topics)], id: \.0) { label, values in
            if !values.isEmpty {
              VStack(alignment: .leading, spacing: 8) {
                Eyebrow(label)
                FlowLayout(spacing: 6) {
                  ForEach(values, id: \.self) {
                    Pill(label: $0, fill: Palette.ground, initials: label == "People" ? Format.initials($0) : nil)
                  }
                }
              }
            }
          }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card, in: .rect(cornerRadius: 24))
        .padding(.horizontal, 16)
      }
    }
  }

  private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(title)
        .font(.display(22, .heavy, relativeTo: .title2))
        .foregroundStyle(Palette.ink)
        .padding(.horizontal, 20)
        .accessibilityAddTraits(.isHeader)
      content()
    }
    .padding(.top, 30)
  }

  private func actionBar(_ it: ItemDetail, title: String) -> some View {
    let uploaded = Format.isUploadedFile(it.url)
    let ask = { router.ask("What are the key ideas in “\(title)”?", scope: .item(id: it.id, title: title)) }
    return HStack(spacing: 4) {
      if uploaded {
        wide("Ask about this", short: "Ask", symbol: "sparkle", fill: AnyShapeStyle(Palette.accent), action: ask)
      } else {
        wide(
          it.platform?.openLabel ?? "Open original", short: it.platform?.name ?? "Open",
          symbol: it.platform == .youtube ? "play.fill" : "arrow.up.right",
          ink: it.platform == nil ? Palette.onInk : .white, fill: it.platform?.surface ?? AnyShapeStyle(Palette.ink)
        ) {
          open(it)
        }
      }
      Button("Add a note", systemImage: "square.and.pencil") { noteOpen = true }
        .buttonStyle(BarIconStyle())
      if !uploaded {
        Button("Ask about this item", systemImage: "sparkle", action: ask)
          .buttonStyle(BarIconStyle(tint: Palette.accent, fill: Palette.accentSoft))
      }
      ShareLink(item: it.url, subject: Text(title)) { Label("Share", systemImage: "square.and.arrow.up") }
        .buttonStyle(BarIconStyle())
    }
    .padding(6)
    .background(Palette.raised, in: .capsule)
    .overlay { Capsule().strokeBorder(Palette.raisedEdge) }
    .shadow(color: Palette.shadow(0.14), radius: 15, y: 10)
    .padding(.horizontal, 16)
    .padding(.bottom, 8)
  }

  private func wide(
    _ label: String, short: String, symbol: String, ink: Color = Palette.onInk, fill: AnyShapeStyle,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      ViewThatFits(in: .horizontal) {
        Label(label, systemImage: symbol).font(.subheadline.weight(.bold))
        Label(label, systemImage: symbol).font(.caption.weight(.bold))
        Label(short, systemImage: symbol).font(.subheadline.weight(.bold))
      }
      .lineLimit(1)
      .minimumScaleFactor(0.7)
      .foregroundStyle(ink)
      .padding(.horizontal, 12)
      .frame(maxWidth: .infinity, minHeight: 52)
      .background(fill, in: .capsule)
      .overlay { Capsule().strokeBorder(Palette.postEdge) }
    }
    .buttonStyle(PressableCardStyle())
    .accessibilityLabel(label)
  }
}

private struct BarIconStyle: ButtonStyle {
  var tint = Palette.ink2
  var fill = Color.clear

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .labelStyle(.iconOnly)
      .font(.title3)
      .foregroundStyle(tint)
      .frame(width: 58, height: 52)
      .background(fill, in: .capsule)
      .contentShape(.capsule)
      .opacity(configuration.isPressed ? 0.6 : 1)
  }
}
