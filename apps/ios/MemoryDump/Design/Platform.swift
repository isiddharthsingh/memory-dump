import SwiftUI

enum Platform: String, CaseIterable {
  case instagram, x, reddit, youtube, github, facebook, googleMaps, linkedIn, tikTok, spotify, substack

  init?(source: String, url: String? = nil) {
    switch source {
    case "instagram": self = .instagram
    case "twitter": self = .x
    case "reddit": self = .reddit
    case "youtube": self = .youtube
    default:
      guard let url, let platform = Self.hosting(url) else { return nil }
      self = platform
    }
  }

  private static let hosts: [(host: String, platform: Platform)] = [
    ("instagram.com", .instagram), ("x.com", .x), ("twitter.com", .x), ("reddit.com", .reddit), ("redd.it", .reddit),
    ("youtube.com", .youtube), ("youtu.be", .youtube), ("github.com", .github), ("facebook.com", .facebook),
    ("fb.com", .facebook), ("fb.watch", .facebook), ("fb.me", .facebook), ("maps.app.goo.gl", .googleMaps),
    ("linkedin.com", .linkedIn), ("lnkd.in", .linkedIn), ("tiktok.com", .tikTok), ("spotify.com", .spotify),
    ("spotify.link", .spotify), ("substack.com", .substack),
  ]

  private static func hosting(_ url: String) -> Platform? {
    guard !Format.isUploadedFile(url), let link = URL(string: url), var host = link.host()?.lowercased() else { return nil }
    if host.hasSuffix(".") { host.removeLast() }
    if let match = hosts.first(where: { host == $0.host || host.hasSuffix(".\($0.host)") }) { return match.platform }
    let path = link.path()
    guard host.hasPrefix("maps.") || path == "/maps" || path.hasPrefix("/maps/") else { return nil }
    return host.contains(/^(goo\.gl|((www|maps)\.)?google\.(com|cat|[a-z]{2}|com?\.[a-z]{2}))$/) ? .googleMaps : nil
  }

  var name: String {
    switch self {
    case .instagram: "Instagram"
    case .x: "X"
    case .reddit: "Reddit"
    case .youtube: "YouTube"
    case .github: "GitHub"
    case .facebook: "Facebook"
    case .googleMaps: "Google Maps"
    case .linkedIn: "LinkedIn"
    case .tikTok: "TikTok"
    case .spotify: "Spotify"
    case .substack: "Substack"
    }
  }

  var openLabel: String {
    switch self {
    case .youtube: "Watch on YouTube"
    case .googleMaps: "Open Google Maps"
    default: "Open on \(name)"
    }
  }
}

extension ItemSummary {
  var platform: Platform? { Platform(source: source, url: url) }
}

extension ItemDetail {
  var platform: Platform? { Platform(source: source, url: url) }
}
