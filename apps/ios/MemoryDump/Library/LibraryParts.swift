import SwiftUI

struct Rediscover: View {
  let pool: [ItemSummary]
  @Environment(Router.self) private var router
  @State private var round = 0
  @State private var exclude: UUID?

  var body: some View {
    if pool.count >= 2, let pick {
      Button {
        router.push(.item(pick.id))
      } label: {
        HStack(alignment: .center, spacing: 12) {
          VStack(alignment: .leading, spacing: 4) {
            Text("Rediscover · \(Self.savedLabel(pick.createdAt).lowercased())")
              .font(.caption.weight(.bold)).foregroundStyle(Swatch.butter.ink)
            Text(pick.title ?? Format.domain(pick.url))
              .font(.display(19, .bold)).foregroundStyle(Palette.onPastel).lineLimit(2)
              .multilineTextAlignment(.leading)
          }
          Spacer(minLength: 0)
          Button {
            Haptics.selection()
            exclude = pick.id
            round += 1
          } label: {
            Image(systemName: "shuffle")
              .font(.callout.weight(.bold))
              .foregroundStyle(Swatch.butter.fill)
              .frame(width: 44, height: 44)
              .background(Palette.onPastel, in: .circle)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Shuffle")
        }
        .padding(EdgeInsets(top: 14, leading: 18, bottom: 14, trailing: 14))
        .background(Swatch.butter.fill, in: .rect(cornerRadius: 24))
      }
      .buttonStyle(PressableCardStyle())
      .accessibilityLabel("Rediscover: \(pick.title ?? Format.domain(pick.url))")
    }
  }

  private var pick: ItemSummary? {
    let key = pool.map(\.id.lower).joined(separator: ",") + "#\(round)"
    return Self.pickAgeWeighted(pool, r01: Self.seeded(key), exclude: exclude)
  }

  static func seeded(_ key: String) -> Double {
    Double(Format.fnv1a(key)) / 4_294_967_296
  }

  static func pickAgeWeighted(_ items: [ItemSummary], r01: Double, exclude: UUID?) -> ItemSummary? {
    let pool = items.count > 1 && exclude != nil ? items.filter { $0.id != exclude } : items
    guard !pool.isEmpty else { return nil }
    let weights = pool.map { Double(1 + Format.daysAgo($0.createdAt)) }
    var r = r01 * weights.reduce(0, +)
    for (item, w) in zip(pool, weights) {
      r -= w
      if r <= 0 { return item }
    }
    return pool.last
  }

  private static func savedLabel(_ date: Date) -> String {
    let d = Format.daysAgo(date)
    if d == 0 { return "Saved today" }
    if d == 1 { return "Saved yesterday" }
    return "Saved \(Format.plural(d, "day")) ago"
  }
}

struct SearchResultsView: View {
  let query: String
  let hits: [SearchHit]
  let isSearching: Bool
  let error: Error?
  @Environment(Router.self) private var router

  var body: some View {
    if isSearching && hits.isEmpty {
      ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if let error {
      ErrorNotice(title: "Search isn’t working right now", detail: error.localizedDescription)
        .padding(20)
        .frame(maxHeight: .infinity, alignment: .top)
    } else if hits.isEmpty {
      ContentUnavailableView.search(text: query)
    } else {
      List(hits, id: \.id) { hit in
        let destination = route(to: hit)
        Button {
          if let destination { router.push(destination) }
        } label: {
          HStack(alignment: .top, spacing: 12) {
            if hit.kind == .item {
              SourceThumb(source: "web", url: hit.url, size: 44)
            } else {
              WikiTile(slug: hit.slug, size: 44)
            }
            VStack(alignment: .leading, spacing: 3) {
              Text(title(of: hit)).font(.cardTitle).foregroundStyle(Palette.ink).lineLimit(2)
              Text(hit.snippet).font(.subheadline).foregroundStyle(Palette.ink2).lineLimit(2)
            }
            Spacer(minLength: 0)
          }
          .padding(12)
          .background(Palette.card, in: .rect(cornerRadius: 18))
          .contentShape(.rect)
        }
        .buttonStyle(PressableCardStyle())
        .disabled(destination == nil)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
    }
  }

  private func route(to hit: SearchHit) -> Route? {
    switch hit.kind {
    case .item: .item(hit.id)
    case .topicPage: hit.slug.map(Route.wiki)
    default: nil
    }
  }

  private func title(of hit: SearchHit) -> String {
    if hit.kind == .item { return hit.title ?? hit.url.map(Format.domain) ?? "Saved item" }
    return Format.topicTitle(hit.title ?? hit.slug ?? "")
  }
}

struct SaveLinkSheet: View {
  let onSaved: () async -> Void
  @Environment(AppModel.self) private var app
  @Environment(\.dismiss) private var dismiss
  @State private var text = ""
  @State private var saving: Task<Void, Never>?
  @State private var error: String?
  @FocusState private var focused: Bool

  var body: some View {
    NavigationStack {
      VStack(alignment: .leading, spacing: 12) {
        Text("Paste any article, video or post. It’s summarized and filed for you.")
          .font(.subheadline).foregroundStyle(Palette.ink2)
        TextField(verbatim("https://"), text: $text)
          .keyboardType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .focused($focused)
          .submitLabel(.done)
          .onSubmit(save)
          .padding(14)
          .background(Palette.fill, in: .rect(cornerRadius: 12))
        if let error { Text(error).font(.footnote).foregroundStyle(Palette.failed) }
        Spacer()
      }
      .padding(20)
      .navigationTitle("Save a link")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") {
            saving?.cancel()
            dismiss()
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save to Library", action: save)
            .disabled(Self.normalize(text) == nil || saving != nil)
        }
      }
    }
    .presentationDetents([.height(240)])
    .interactiveDismissDisabled(saving != nil)
    .onAppear { focused = true }
  }

  private func save() {
    guard let url = Self.normalize(text), saving == nil else { return }
    guard app.session?.user.aiConsentAt != nil else {
      Haptics.error()
      error = "AI processing is off. Allow it in Settings › Privacy, then save this link."
      return
    }
    saving = Task {
      defer { saving = nil }
      do {
        switch try await app.queueThenSend(url) {
        case .saved:
          Haptics.success()
          refreshEvenIfCancelled()
        case .queued(let reason):
          app.show("Saved for later. \(reason)", ok: true, symbol: "clock.fill")
        }
        dismiss()
      } catch {
        guard !Task.isCancelled else { return }
        Haptics.error()
        self.error = "Couldn’t save: \(error.localizedDescription)"
      }
    }
  }

  private func refreshEvenIfCancelled() {
    Task { await onSaved() }
  }

  static func normalize(_ input: String) -> URL? {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let withScheme = trimmed.contains(/^[a-zA-Z]+:\/\//) ? trimmed : "https://\(trimmed)"
    guard withScheme.contains(/^(?i)https?:\/\/[^\s\/]+\.[^\s]+/) else { return nil }
    return URL(string: withScheme)
  }
}

/// The phone's copy of a note shows at once. The server's replaces it only while nothing has been typed.
@Observable
final class NoteDraft {
  var text = ""
  private(set) var shown: String?
  private(set) var canSave = false
  private var failure: String?
  private var changedElsewhere = false

  var problem: String? {
    guard let shown else { return failure }
    guard changedElsewhere, !shown.isEmpty, text != shown else { return nil }
    return "This note was changed somewhere else, and saving replaces it with yours. It now says: \(shown)"
  }

  func load(_ read: (APIClient) async throws -> String?) async {
    failure = nil
    if let saved = try? await read(.saved) ?? "" { show(saved) }
    do {
      show(try await read(.shared) ?? "")
    } catch {
      failure = "Couldn’t load your note. \(error.localizedDescription)"
    }
    canSave = shown != nil
  }

  private func show(_ note: String) {
    guard note != shown else { return }
    changedElsewhere = text != shown ?? ""
    if !changedElsewhere { text = note }
    shown = note
  }
}

struct NoteEditor: View {
  let itemId: UUID
  let title: String
  let onSaved: () async -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var draft = NoteDraft()
  @State private var saving = false
  @State private var error: String?
  @FocusState private var focused: Bool

  var body: some View {
    NavigationStack {
      VStack(alignment: .leading, spacing: 10) {
        Text(title).font(.subheadline).foregroundStyle(Palette.ink2).lineLimit(2)
        TextEditor(text: $draft.text)
          .focused($focused)
          .disabled(draft.shown == nil)
          .scrollContentBackground(.hidden)
          .padding(10)
          .background(Palette.fill, in: .rect(cornerRadius: 12))
          .overlay(alignment: .topLeading) {
            if draft.text.isEmpty {
              Text(placeholder)
                .foregroundStyle(Palette.ink3)
                .padding(.horizontal, 15)
                .padding(.vertical, 18)
                .allowsHitTesting(false)
            }
          }
        if let problem = draft.problem {
          ScrollView {
            Text(problem).font(.footnote).foregroundStyle(Palette.failed).textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxHeight: 96)
          .fixedSize(horizontal: false, vertical: true)
        }
        if let error { Text(error).font(.footnote).foregroundStyle(Palette.failed) }
      }
      .padding(20)
      .navigationTitle("Your note")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save note") { Task { await save() } }.disabled(!draft.canSave || saving)
        }
      }
    }
    .presentationDetents([.medium, .large])
    .onChange(of: draft.shown == nil) { focused = true }
    .task { await draft.load { try await $0.item(itemId).shareText } }
  }

  private var placeholder: String {
    if draft.shown != nil { return "Key idea, follow-up, who mentioned it…" }
    return draft.problem == nil ? "Loading your note…" : ""
  }

  private func save() async {
    saving = true
    error = nil
    defer { saving = false }
    do {
      let note = draft.text.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
      _ = try await APIClient.shared.updateNote(itemId, note: note)
      Haptics.success()
      await onSaved()
      dismiss()
    } catch {
      Haptics.error()
      self.error = error.localizedDescription
    }
  }
}

struct QueuedShares: View {
  let shares: [QueuedShare]
  let sending: Bool
  var needsConsent = false
  let retry: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        Image(systemName: "clock.arrow.circlepath")
          .font(.callout.weight(.semibold))
          .foregroundStyle(Palette.accent)
        Text("\(Format.plural(shares.count, "share")) waiting \(needsConsent ? "for AI processing" : "to send")")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(Palette.ink)
        Spacer(minLength: 0)
        if sending {
          ProgressView().controlSize(.small)
        } else {
          Button(needsConsent ? "Allow" : "Retry", action: retry)
            .font(.subheadline.weight(.semibold))
            .tint(Palette.accent)
        }
      }
      ForEach(shares.prefix(3)) { share in
        Text(Self.label(share))
          .font(.footnote)
          .foregroundStyle(Palette.ink2)
          .lineLimit(1)
      }
      if shares.count > 3 {
        Text("and \(shares.count - 3) more").font(.footnote).foregroundStyle(Palette.ink3)
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Palette.card, in: .rect(cornerRadius: 18))
  }

  static func label(_ share: QueuedShare) -> String {
    switch share.kind {
    case .link(let url): share.title ?? Format.domain(url.absoluteString)
    case .file(let name, _): share.title ?? name
    }
  }
}

struct ItemWall: View {
  let model: LibraryModel
  let onNote: (ItemSummary) -> Void
  @Environment(AppModel.self) private var app
  @Environment(Router.self) private var router
  @Environment(\.horizontalSizeClass) private var sizeClass

  var body: some View {
    ForEach(model.sections) { section in
      HStack(alignment: .firstTextBaseline) {
        Text(section.title).font(.display(21, .heavy, relativeTo: .title2)).foregroundStyle(Palette.ink)
        Spacer()
        Text(Format.plural(section.items.count, "item")).font(.footnote).foregroundStyle(Palette.ink3)
      }
      .padding(.top, 8)
      .accessibilityAddTraits(.isHeader)
      Masonry(items: section.items, columns: sizeClass == .regular ? 3 : 2, estimate: ItemCardView.estimatedHeight) { item in
        ItemCardView(
          item: item,
          onOpen: { router.push(.item(item.id)) },
          onNote: { onNote(item) },
          onDone: { done in app.attempt { try await model.setDone(item, done) } },
          onRetry: { Task { await model.retry(item) } },
          onDelete: { app.attempt { try await model.delete(item) } },
          onRemind: { app.remind(ReminderTarget(item)) }
        )
        .onAppear {
          if item.id == model.items.last?.id { Task { await model.loadMore() } }
        }
      }
    }
    if model.isLoadingMore {
      ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12)
    }
  }
}

extension Chip {
  init(_ option: LibraryModel.FilterOption, selected: Bool = false, action: @escaping () -> Void) {
    self.init(
      label: option.label, count: option.count, source: option.source, symbol: option.symbol, swatch: option.swatch,
      selected: selected, action: action)
  }
}

struct LibraryFilterSheet: View {
  enum Next { case list(UUID), newList, wiki }

  let model: LibraryModel
  let then: (Next) -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 22) {
          ForEach(LibraryModel.FilterGroup.allCases, id: \.self) { group in
            let options = model.options(group)
            if group == .lists || !options.isEmpty {
              VStack(alignment: .leading, spacing: 10) {
                Eyebrow(group.title).accessibilityAddTraits(.isHeader)
                FlowLayout(spacing: 8) {
                  ForEach(options) { chip($0) }
                  if group == .lists { newList }
                }
              }
            }
          }
          Button {
            leave(.wiki)
          } label: {
            Label("All topics in the Wiki", systemImage: "book.closed")
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(Palette.accent)
              .frame(minHeight: 44)
              .contentShape(.rect)
          }
          .buttonStyle(.plain)
        }
        .padding(20)
      }
      .background(Palette.ground)
      .navigationTitle("Filter")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
    .presentationDetents([.medium, .large])
  }

  @ViewBuilder private func chip(_ option: LibraryModel.FilterOption) -> some View {
    if case .list(let id) = option.filter {
      Chip(option) { leave(.list(id)) }
    } else {
      Chip(option, selected: model.filter == option.filter) {
        Task { await model.setFilter(option.filter) }
        dismiss()
      }
    }
  }

  private var newList: some View {
    Button {
      leave(.newList)
    } label: {
      Label("New list", systemImage: "plus")
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Palette.ink)
        .padding(.horizontal, 14)
        .frame(minHeight: 40)
        .overlay {
          RoundedRectangle(cornerRadius: 20).strokeBorder(Palette.hairlineStrong, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
        }
        .contentShape(RoundedRectangle(cornerRadius: 20))
    }
    .buttonStyle(.plain)
  }

  private func leave(_ next: Next) {
    then(next)
    dismiss()
  }
}
