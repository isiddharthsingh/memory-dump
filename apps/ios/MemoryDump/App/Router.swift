import SwiftUI

enum AppTab: Hashable {
  case home
  case library
  case wiki
  case ask
}

enum Route: Hashable {
  case item(UUID)
  case wiki(String)
  case list(UUID)
  case week
}

@Observable
final class Router {
  var tab: AppTab = .home
  var homePath: [Route] = []
  var libraryPath: [Route] = []
  var wikiPath: [Route] = []
  var askPath: [Route] = []
  var askDraft: String?
  var askScope: AskScope?
  private(set) var shows = 0

  /// Back to Home with nothing open, so an account never starts where the last one left off.
  func reset() {
    tab = .home
    homePath = []
    libraryPath = []
    wikiPath = []
    askPath = []
    askDraft = nil
    askScope = nil
  }

  func push(_ route: Route) {
    Haptics.tap()
    switch tab {
    case .home: homePath.append(route)
    case .library: libraryPath.append(route)
    case .wiki: wikiPath.append(route)
    case .ask: askPath.append(route)
    }
  }

  func show(_ route: Route) {
    tab = .home
    homePath = [route]
    shows += 1
  }

  func ask(_ question: String, scope: AskScope? = nil) {
    askScope = scope
    askDraft = question
    tab = .ask
  }

  func open(_ url: URL) -> OpenURLAction.Result {
    let s = url.absoluteString
    if s.hasPrefix(LinkRewriter.wikiPrefix) {
      openTopic(String(s.dropFirst(LinkRewriter.wikiPrefix.count)))
      return .handled
    }
    if s.hasPrefix(LinkRewriter.citePrefix) {
      let key = s.dropFirst(LinkRewriter.citePrefix.count)
      if key.hasPrefix("wiki:") {
        openTopic(String(key.dropFirst(5)))
      } else if let id = UUID(uuidString: String(key.hasPrefix("item:") ? key.dropFirst(5) : key)) {
        push(.item(id))
      }
      return .handled
    }
    return Self.goesToSystem(url) ? .systemAction : .discarded
  }

  static func goesToSystem(_ url: URL) -> Bool {
    ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "")
  }

  static func isSlug(_ slug: String) -> Bool {
    slug.wholeMatch(of: /[a-z0-9][a-z0-9-]*/) != nil
  }

  private func openTopic(_ slug: String) {
    guard Self.isSlug(slug) else { return }
    push(.wiki(slug))
  }
}

extension View {
  func closesOnShow() -> some View {
    modifier(CloseOnShow())
  }
}

private struct CloseOnShow: ViewModifier {
  @Environment(Router.self) private var router
  @Environment(\.dismiss) private var dismiss

  func body(content: Content) -> some View {
    content.onChange(of: router.shows) { dismiss() }
  }
}

enum PublicPage {
  static var privacy: URL { Server.url.appending(path: "privacy") }
  static var terms: URL { Server.url.appending(path: "terms") }
  static var support: URL { Server.url.appending(path: "support") }
}
