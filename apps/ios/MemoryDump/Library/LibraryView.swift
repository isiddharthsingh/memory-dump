import SwiftUI

struct LibraryView: View {
  @Environment(AppModel.self) private var app
  @Environment(Router.self) private var router
  @State private var model = LibraryModel()
  @State private var query = ""
  @State private var noteTarget: ItemSummary?
  @State private var showSaveLink = false
  @State private var showMap = false
  @State private var showFilters = false
  @State private var afterFilters: LibraryFilterSheet.Next?
  @State private var editingList: SmartList??

  var body: some View {
    content
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Palette.ground)
      .navigationTitle("Library")
      .searchable(text: $query, prompt: "Search your library")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Menu {
            Button("Save a link", systemImage: "link") { showSaveLink = true }
            Button("New list", systemImage: "list.bullet") { editingList = .some(nil) }
          } label: {
            Label("Add", systemImage: "plus")
          }
        }
        ToolbarItem(placement: .topBarTrailing) { AccountButton() }
      }
      .task { await model.appeared() }
      .task { await model.pollWhileBusy() }
      .task(id: query.trimmingCharacters(in: .whitespacesAndNewlines)) { await model.search(query) }
      .onChange(of: app.libraryVersion) { Task { await model.appeared() } }
      .sheet(isPresented: Binding(get: { editingList != nil }, set: { if !$0 { editingList = nil } })) {
        let editing = editingList ?? nil
        SmartListEditor(list: editing) { saved in
          if let saved, editing == nil { router.push(.list(saved.id)) }
        }
        .closesOnShow()
      }
      .sheet(item: $noteTarget) { item in
        NoteEditor(itemId: item.id, title: item.title ?? Format.domain(item.url)) {
          await model.reload()
        }
        .closesOnShow()
      }
      .alert("Couldn’t retry", isPresented: .constant(model.retryError != nil)) {
        Button("OK") { model.retryError = nil }
      } message: {
        Text(model.retryError ?? "")
      }
      .sheet(isPresented: $showSaveLink) {
        SaveLinkSheet { await model.reload() }.closesOnShow()
      }
      .sheet(isPresented: $showMap) {
        PlacesMapView { id in router.push(.item(id)) }.closesOnShow()
      }
      .sheet(isPresented: $showFilters, onDismiss: leaveFilters) {
        LibraryFilterSheet(model: model) { afterFilters = $0 }.closesOnShow()
      }
  }

  private func leaveFilters() {
    defer { afterFilters = nil }
    guard router.tab == .library else { return }
    switch afterFilters {
    case .list(let id): router.push(.list(id))
    case .newList: editingList = .some(nil)
    case .wiki:
      router.wikiPath = []
      router.tab = .wiki
    case nil: break
    }
  }

  @ViewBuilder private var content: some View {
    if model.searchActive && query.count >= 2 {
      SearchResultsView(query: model.searchQuery, hits: model.hits, isSearching: model.isSearching, error: model.searchError)
    } else {
      wall
    }
  }

  private var wall: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 12) {
        // In the page, not as the navigation bar's subtitle: while the title
        // is pulled down to refresh, the bar draws its subtitle over the
        // search field.
        if let subtitle = model.subtitle {
          Text(subtitle).font(.footnote).foregroundStyle(Palette.ink2)
        }
        if !app.queued.isEmpty {
          let needsConsent = app.session?.user.aiConsentAt == nil
          QueuedShares(shares: app.queued, sending: app.isSendingQueue, needsConsent: needsConsent) {
            if needsConsent { app.asksForConsent = true } else { app.sendQueue() }
          }
        }
        if !model.loaded {
          ProgressView().frame(maxWidth: .infinity).padding(.top, 120)
        } else if let error = model.error, model.items.isEmpty {
          ErrorNotice(title: "Couldn’t load your library", detail: error.localizedDescription) {
            Task { await model.reload() }
          }
          .padding(.top, 4)
        } else if model.items.isEmpty && model.filter == .all {
          if !model.lists.isEmpty { chips.endsAtSideBars().padding(.horizontal, -16) }
          ContentUnavailableView {
            Label("Your library is empty", systemImage: "books.vertical")
          } description: {
            Text("Share any link to Memory Dump from another app, or tap + to paste one.")
          }
          .padding(.top, 60)
        } else {
          cards
        }
      }
      .padding(.horizontal, 16)
      .padding(.bottom, 24)
    }
    .scrollDismissesKeyboard(.immediately)
    .refreshable { await model.refreshAll() }
  }

  @ViewBuilder private var cards: some View {
    chips.endsAtSideBars().padding(.horizontal, -16)
    if model.filter == .kind("place"), !model.items.isEmpty {
      Button {
        showMap = true
      } label: {
        Label("See them on a map", systemImage: "map")
          .font(.subheadline.weight(.bold))
          .foregroundStyle(Palette.onInk)
          .frame(maxWidth: .infinity, minHeight: 46)
          .background(Palette.ink, in: .capsule)
      }
      .buttonStyle(PressableCardStyle())
    }
    if model.items.isEmpty {
      Text("Nothing saved matches this filter.")
        .font(.callout)
        .foregroundStyle(Palette.ink2)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }
    ItemWall(model: model) { noteTarget = $0 }
  }

  private var chips: some View {
    ScrollView(.horizontal, showsIndicators: false) {  // sidebars: taken where `chips` is placed, before its negative padding
      HStack(spacing: 8) {
        Button {
          showFilters = true
        } label: {
          Image(systemName: "line.3.horizontal.decrease")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Palette.ink)
            .frame(width: 40, height: 40)
            .background(Palette.card, in: .circle)
            .overlay { Circle().strokeBorder(Palette.hairline) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("All filters")
        Chip(label: "All", selected: model.filter == .all) { Task { await model.setFilter(.all) } }
        ForEach(model.rowOptions) { option in
          if case .list(let id) = option.filter {
            Chip(option) { router.push(.list(id)) }
              .contextMenu {
                if let list = model.lists.first(where: { $0.id == id }) {
                  Button("Edit list", systemImage: "slider.horizontal.3") { editingList = .some(list) }
                }
              }
          } else {
            Chip(option, selected: model.filter == option.filter) { Task { await model.setFilter(option.filter) } }
          }
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 2)
    }
  }
}
