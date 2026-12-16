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

  private static let reelSeam: UInt32 = 0xD62976
  static let reelTextColors: [UInt32] = [reelSeam, 0x8134AF]
  static let reelPicture = downward([0xFA7E1E, reelSeam])
  static let reelText = downward(reelTextColors)

  private static func downward(_ colors: [UInt32]) -> LinearGradient {
    LinearGradient(colors: colors.map { Color(hex: $0) }, startPoint: .top, endPoint: .bottom)
  }

  private static func fill(_ colors: [UInt32]) -> AnyShapeStyle {
    let colors = colors.map { Color(hex: $0) }
    guard colors.count > 1 else { return AnyShapeStyle(colors[0]) }
    return AnyShapeStyle(LinearGradient(colors: colors, startPoint: .topTrailing, endPoint: .bottomLeading))
  }

  var badgeInk: Color { self == .spotify ? Palette.onPastel : .white }

  fileprivate var letters: String? {
    switch self {
    case .x: "X"
    case .reddit: "r/"
    case .facebook: "f"
    case .linkedIn: "in"
    default: nil
    }
  }
}

extension ItemSummary {
  var platform: Platform? { Platform(source: source, url: url) }
}

extension ItemDetail {
  var platform: Platform? { Platform(source: source, url: url) }
}

struct PlatformMark: View {
  let platform: Platform
  let size: CGFloat

  var body: some View {
    Group {
      if let letters = platform.letters {
        Text(letters).font(.system(size: size * 1.05, weight: .black)).fixedSize()
      } else {
        Image("Platforms/\(platform.rawValue)").resizable().frame(width: size, height: size)
      }
    }
    .accessibilityHidden(true)
  }
}

struct BadgeOnColor: View {
  let platform: Platform
  var size: CGFloat = 18

  var body: some View {
    PlatformMark(platform: platform, size: size * 0.56)
      .foregroundStyle(platform.surface)
      .frame(width: size, height: size)
      .background(.white, in: .circle)
  }
}

struct BadgeOnNeutral: View {
  let source: String
  var url: String?
  var size: CGFloat = 18

  var body: some View {
    let platform = Platform(source: source, url: url)
    let isFile = source == "pdf" || source == "image"
    Group {
      if let platform {
        PlatformMark(platform: platform, size: size * 0.58)
      } else {
        Image(systemName: Format.sourceKind(source).symbol).font(.system(size: size * 0.54, weight: .semibold))
      }
    }
    .foregroundStyle(platform?.badgeInk ?? .white)
    .frame(width: size, height: size)
    .background(platform?.badge ?? AnyShapeStyle(isFile ? Palette.file : Palette.otherSite), in: .rect(cornerRadius: size * 0.3))
    .overlay { RoundedRectangle(cornerRadius: size * 0.3).strokeBorder(Palette.postEdge) }
    .accessibilityHidden(true)
  }
}

struct SiteLine: View {
  let platform: Platform?
  let text: String
  var font: Font = .caption
  @ScaledMetric(relativeTo: .caption) private var sign: CGFloat = 18

  var body: some View {
    HStack(spacing: 6) {
      if let platform { BadgeOnColor(platform: platform, size: min(sign, 26)) }
      Text(text).font(font).foregroundStyle(platform == nil ? Palette.ink2 : .white).lineLimit(1)
    }
  }
}

extension View {
  func saveCard(_ platform: Platform?, cornerRadius: CGFloat) -> some View {
    background(platform?.surface ?? AnyShapeStyle(Palette.card))
      .clipShape(.rect(cornerRadius: cornerRadius))
      .overlay {
        RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(platform == nil ? .clear : Palette.postEdge)
      }
  }
}
