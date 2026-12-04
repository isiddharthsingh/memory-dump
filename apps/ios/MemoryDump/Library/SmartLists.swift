import SwiftUI

/// How a list's rules read: "About “system design” or “interview”",
/// "Instagram & X", "How-tos", "Not done yet".
enum ListWording {
  static let sources: [(key: String, label: String)] = [
    ("instagram", "Instagram"), ("twitter", "X"), ("youtube", "YouTube"), ("web", "Articles"),
    ("reddit", "Reddit"), ("pdf", "PDFs"), ("image", "Images"),
  ]

  static func source(_ key: String) -> String {
    sources.first { $0.key == key }?.label ?? key.capitalized
  }

  static func rules(_ rules: ListRules) -> [String] {
    var out: [String] = []
    if !rules.words.isEmpty {
      out.append("About " + rules.words.map { "“\($0)”" }.formatted(.list(type: .or)))
    }
    if !rules.sources.isEmpty { out.append(rules.sources.map(source).formatted(.list(type: .and))) }
    if !rules.kinds.isEmpty {
      out.append(rules.kinds.map { Format.kind($0)?.plural ?? $0.capitalized }.formatted(.list(type: .and)))
    }
    if let done = rules.done { out.append(done ? "Done" : "Not done yet") }
    return out
  }
}

/// The row of lists above the Library's chips, ending in "New list".
struct ListsRow: View {
  let lists: [SmartList]
  let open: (SmartList) -> Void
  let edit: (SmartList?) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline) {
        Text("Your lists").font(.display(18, .heavy, relativeTo: .headline)).foregroundStyle(Palette.ink)
        Spacer()
        Button("New list") { edit(nil) }
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(Palette.accent)
      }
      .padding(.horizontal, 16)
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 10) {
          ForEach(lists) { list in
            Button { open(list) } label: { card(list) }
              .buttonStyle(PressableCardStyle())
              .contextMenu {
                Button("Edit list", systemImage: "slider.horizontal.3") { edit(list) }
              }
          }
          if lists.isEmpty {
            Button { edit(nil) } label: { empty }
              .buttonStyle(PressableCardStyle())
          }
        }
        .padding(.horizontal, 16)
      }
      .endsAtSideBars()
    }
  }

  private func card(_ list: SmartList) -> some View {
    let swatch = Swatch.topic(list.name.lowercased())
    return VStack(alignment: .leading, spacing: 0) {
      Image(systemName: "list.bullet").font(.callout.weight(.bold)).foregroundStyle(swatch.ink)
      Spacer(minLength: 12)
      Text(list.name).font(.display(17, .bold)).foregroundStyle(Palette.onPastel).lineLimit(2)
        .multilineTextAlignment(.leading)
      Text(Format.plural(list.count, "save")).font(.footnote).foregroundStyle(swatch.ink).padding(.top, 2)
    }
    .padding(14)
    .frame(width: 150, height: 104, alignment: .leading)
    .background(swatch.fill, in: .rect(cornerRadius: 22))
    .accessibilityElement(children: .combine)
  }

  private var empty: some View {
    VStack(alignment: .leading, spacing: 4) {
      Label("New list", systemImage: "plus").font(.display(17, .bold)).foregroundStyle(Palette.ink)
      Text("Saves about words you pick, filed as you save.")
        .font(.footnote).foregroundStyle(Palette.ink2).multilineTextAlignment(.leading)
    }
    .padding(14)
    .frame(width: 230, height: 104, alignment: .leading)
    .background(Palette.card, in: .rect(cornerRadius: 22))
    .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(Palette.hairlineStrong, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])) }
  }
}

/// One list's saves, newest first, in the Library's wall.
struct SmartListView: View {
  let id: UUID
  @Environment(\.dismiss) private var dismiss
  @State private var model: LibraryModel
  @State private var list: SmartList?
  @State private var editing = false
  @State private var noteTarget: ItemSummary?

  init(id: UUID) {
    self.id = id
    _model = State(initialValue: LibraryModel(filter: .list(id)))
  }

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 12) {
        if let list {
          VStack(alignment: .leading, spacing: 6) {
            Text(list.name).font(.display(34, .heavy, relativeTo: .largeTitle)).foregroundStyle(Palette.ink)
            Text("\(Format.plural(list.count, "save")) · fills itself as you save")
              .font(.subheadline).foregroundStyle(Palette.ink2)
          }
          FlowLayout(spacing: 8) {
            let swatch = Swatch.topic(list.name.lowercased())
            ForEach(ListWording.rules(list.rules), id: \.self) { Pill(label: $0, fill: swatch.fill, ink: Palette.onPastel) }
          }
        }
        if model.loaded, model.items.isEmpty {
          Text("Nothing saved matches this list yet. Saves that do join it as you save them.")
            .font(.callout).foregroundStyle(Palette.ink2)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
        } else if !model.loaded {
          ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
        }
        ItemWall(model: model) { noteTarget = $0 }
      }
      .padding(.horizontal, 16)
      .padding(.bottom, 24)
    }
    .background(Palette.ground)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("Edit") { editing = true }.disabled(list == nil)
      }
    }
    .refreshable { await load() }
    .task { await load() }
    .task { await model.pollWhileBusy() }
    .sheet(isPresented: $editing) {
      SmartListEditor(list: list) { saved in
        if let saved {
          list = saved
          Task { await model.restart() }
        } else {
          dismiss()
        }
      }
      .closesOnShow()
    }
    .sheet(item: $noteTarget) { item in
      NoteEditor(itemId: item.id, title: item.title ?? Format.domain(item.url)) { await model.reload() }
        .closesOnShow()
    }
  }

  private func load() async {
    if list == nil { list = (try? await APIClient.saved.lists())?.first { $0.id == id } }
    async let lists = try? APIClient.shared.lists()
    async let items: Void = model.reload()
    if let found = await lists?.first(where: { $0.id == id }) { list = found }
    await items
  }
}

/// Makes or changes a list: its name, the words its saves are about, where
/// they came from, their kind and whether they're done, with a live count.
struct SmartListEditor: View {
  /// Nil makes a new list.
  let list: SmartList?
  /// Called with the saved list, or nil once it was deleted.
  let done: (SmartList?) -> Void
  @Environment(AppModel.self) private var app
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var rules = ListRules()
  @State private var word = ""
  @State private var preview: ListPreview?
  @State private var saving = false
  @State private var error: String?
  @State private var confirmDelete = false

  private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    NavigationStack {
      Form {
        Section("Name") {
          TextField("Interview prep", text: $name).font(.body)
        }
        .listRowBackground(Palette.card)

        Section {
          FlowLayout(spacing: 8) {
            ForEach(rules.words, id: \.self) { w in
              Button {
                rules.words.removeAll { $0 == w }
              } label: {
                Label(w, systemImage: "xmark").labelStyle(TrailingIcon())
              }
              .buttonStyle(.plain)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(Swatch.mint.ink)
              .padding(.horizontal, 12)
              .frame(minHeight: 32)
              .background(Swatch.mint.fill, in: .capsule)
              .accessibilityLabel("Remove \(w)")
            }
          }
          HStack {
            TextField("Add a word", text: $word).onSubmit(addWord).submitLabel(.done)
            Button("Add", action: addWord).disabled(word.trimmingCharacters(in: .whitespaces).isEmpty)
          }
        } header: {
          Text("Saves about")
        } footer: {
          Text("Matches a save’s title, summary, tags and text. Any one word is enough.")
        }
        .listRowBackground(Palette.card)

        Section("From") {
          FlowLayout(spacing: 8) {
            ForEach(ListWording.sources, id: \.key) { s in
              Chip(label: s.label, dot: Palette.sourceDot(s.key), selected: rules.sources.contains(s.key)) {
                toggle(s.key, in: \.sources)
              }
            }
          }
        }
        .listRowBackground(Palette.card)

        Section("Kind") {
          FlowLayout(spacing: 8) {
            ForEach(Format.kinds, id: \.self) { k in
              if let kind = Format.kind(k) {
                Chip(label: kind.plural, symbol: kind.symbol, selected: rules.kinds.contains(k)) {
                  toggle(k, in: \.kinds)
                }
              }
            }
          }
        }
        .listRowBackground(Palette.card)

        Section("Show") {
          Picker("Show", selection: $rules.done) {
            Text("All").tag(Bool?.none)
            Text("Not done yet").tag(Bool?.some(false))
            Text("Done").tag(Bool?.some(true))
          }
          .pickerStyle(.segmented)
        }
        .listRowBackground(Palette.card)

        Section {
          if let preview {
            Text(Format.plural(preview.count, "save matches", "saves match"))
              .font(.display(17, .heavy, relativeTo: .headline))
            ForEach(preview.items) { item in
              HStack(spacing: 10) {
                Circle().fill(Palette.sourceDot(item.source)).frame(width: 8, height: 8)
                Text(item.title ?? Format.domain(item.url)).lineLimit(1)
              }
              .font(.subheadline)
            }
          } else {
            ProgressView()
          }
        } footer: {
          Text("The list updates as you save.")
        }
        .listRowBackground(Palette.card)

        if list != nil {
          Section {
            Button("Delete list", role: .destructive) { confirmDelete = true }
          }
          .listRowBackground(Palette.card)
        }
      }
      .scrollContentBackground(.hidden)
      .background(Palette.ground)
      .navigationTitle(list == nil ? "New list" : "Edit list")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button(list == nil ? "Create" : "Save") { Task { await save() } }
            .disabled(trimmedName.isEmpty || saving)
        }
      }
      .task(id: rules) { await loadPreview() }
      .alert("Couldn’t save the list", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
        Button("OK") {}
      } message: {
        Text(error ?? "")
      }
      .confirmationDialog("Delete “\(list?.name ?? "")”?", isPresented: $confirmDelete, titleVisibility: .visible) {
        Button("Delete list", role: .destructive) { Task { await delete() } }
      } message: {
        Text("The saves stay in your library.")
      }
    }
    .onAppear {
      guard let list, name.isEmpty else { return }
      name = list.name
      rules = list.rules
    }
  }

  private func addWord() {
    let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
    // The server counts code points, not characters as `count` does: "é"
    // typed as e and an accent is two.
    guard !w.isEmpty, w.unicodeScalars.count <= 40, rules.words.count < 10 else { return }
    if !rules.words.contains(where: { $0.caseInsensitiveCompare(w) == .orderedSame }) { rules.words.append(w) }
    word = ""
  }

  private func toggle(_ value: String, in path: WritableKeyPath<ListRules, [String]>) {
    Haptics.selection()
    if rules[keyPath: path].contains(value) {
      rules[keyPath: path].removeAll { $0 == value }
    } else {
      rules[keyPath: path].append(value)
    }
  }

  private func loadPreview() async {
    try? await Task.sleep(for: .milliseconds(300))
    guard !Task.isCancelled else { return }
    if let p = try? await APIClient.shared.previewList(rules), !Task.isCancelled { preview = p }
  }

  private func save() async {
    saving = true
    defer { saving = false }
    addWord()
    do {
      let saved =
        if let list {
          try await APIClient.shared.updateList(list.id, name: trimmedName, rules: rules)
        } else {
          try await APIClient.shared.createList(name: trimmedName, rules: rules)
        }
      Haptics.success()
      app.bumpLibrary()
      done(saved)
      dismiss()
    } catch {
      self.error = error.localizedDescription
    }
  }

  private func delete() async {
    guard let list else { return }
    do {
      try await APIClient.shared.deleteList(list.id)
      Haptics.success()
      app.bumpLibrary()
      dismiss()
      done(nil)
    } catch {
      self.error = error.localizedDescription
    }
  }
}

/// A label with its icon after the title, for removable word chips.
private struct TrailingIcon: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 6) {
      configuration.title
      configuration.icon.font(.caption.weight(.bold))
    }
  }
}
