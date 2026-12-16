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

  var badgeColors: [UInt32] {
    switch self {
    case .instagram: [0x4F5BD5, 0x962FBF, 0xD62976, 0xFA7E1E, 0xFEDA75]
    case .reddit: [0xFF4500]
    case .youtube: [0xFF0000]
    case .googleMaps: [0x1E8E3E]
    case .spotify: [0x1DB954]
    case .substack: [0xFF6719]
    default: textSafeColors
    }
  }

  var textSafeColors: [UInt32] {
    switch self {
    case .instagram: [0xD93A2B, 0xD62976, 0x8134AF]
    case .x, .tikTok: [0x000000]
    case .reddit: [0xD93900]
    case .youtube: [0xE00000]
    case .github: [0x1F2328]
    case .facebook: [0x0866FF]
    case .googleMaps: [0x188038]
    case .linkedIn: [0x0A66C2]
    case .spotify: [0x117A37]
    case .substack: [0xC94A0C]
    }
  }

  var badge: AnyShapeStyle { Self.badges[self]! }
  var surface: AnyShapeStyle { Self.surfaces[self]! }

  private static let badges = Dictionary(uniqueKeysWithValues: allCases.map { ($0, fill($0.badgeColors)) })
  private static let surfaces = Dictionary(uniqueKeysWithValues: allCases.map { ($0, fill($0.textSafeColors)) })

  private static func fill(_ colors: [UInt32]) -> AnyShapeStyle {
    let colors = colors.map { Color(hex: $0) }
    guard colors.count > 1 else { return AnyShapeStyle(colors[0]) }
    return AnyShapeStyle(LinearGradient(colors: colors, startPoint: .topTrailing, endPoint: .bottomLeading))
  }

  var badgeInk: Color { self == .spotify ? Palette.onPastel : .white }
}

extension ItemSummary {
  var platform: Platform? { Platform(source: source, url: url) }
}

extension ItemDetail {
  var platform: Platform? { Platform(source: source, url: url) }
}
