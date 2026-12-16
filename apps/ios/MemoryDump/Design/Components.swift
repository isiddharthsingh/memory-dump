import ImageIO
import SwiftUI

/// A string literal passed to TextField is a LocalizedStringKey, which turns
/// "you@example.com" and URLs into blue links. A String is shown as it is.
func verbatim(_ s: String) -> String { s }

struct SourceThumb: View {
  let source: String
  let url: String?
  var thumbnailURL: String?
  var size: CGFloat = 56

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: size >= 48 ? 12 : 8)
    let platform = Platform(source: source, url: url)
    Group {
      if let thumbnailURL {
        CachedImage(url: thumbnailURL) { Palette.fill }
      } else if let platform {
        PlatformMark(platform: platform, size: size * 0.46)
          .foregroundStyle(platform.badgeInk)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(platform.badge)
      } else if let url, let letter = Format.domain(url).first, !Format.isUploadedFile(url) {
        Text(String(letter).uppercased())
          .font(.serif(size * 0.44, .medium))
          .foregroundStyle(Palette.ink2)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Palette.fill)
      } else {
        Image(systemName: Format.sourceKind(source).symbol)
          .font(.system(size: size * 0.36))
          .foregroundStyle(Palette.ink2)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Palette.fill)
      }
    }
    .frame(width: size, height: size)
    .clipShape(shape)
    .overlay { shape.strokeBorder(platform == nil ? .clear : Palette.postEdge) }
    .overlay(alignment: .bottomTrailing) {
      if thumbnailURL != nil, platform != nil {
        BadgeOnNeutral(source: source, url: url, size: size * 0.4)
          .padding(1.5)
          .background(Palette.card, in: .rect(cornerRadius: size * 0.15))
          .offset(x: 4, y: 4)
      }
    }
  }
}

struct ThumbnailFill: View {
  let url: String?
  let fallback: Color

  var body: some View {
    fallback
      .overlay {
        if let url {
          CachedImage(url: url) { fallback }
        }
      }
      .clipped()
  }
}

struct CachedImage<Placeholder: View>: View {
  let url: String
  @ViewBuilder let placeholder: Placeholder
  @Environment(\.displayScale) private var scale
  @State private var size = CGSize.zero
  @State private var image: UIImage?

  private struct Request: Equatable {
    let url: String
    let size: CGSize
    let scale: CGFloat
  }

  var body: some View {
    // A scaledToFill image reports its overflowing size, so the frame is measured on Color.clear.
    Color.clear
      .overlay {
        if let image {
          Image(uiImage: image).resizable().scaledToFill()
        } else {
          placeholder
        }
      }
      .onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
      .task(id: Request(url: url, size: size, scale: scale)) {
        // The decode isn't cancelled with the view's task, so a request for an
        // older size or address can finish after the current one.
        guard let decoded = await ImageCache.image(url, filling: size, scale: scale), !Task.isCancelled else { return }
        image = decoded
      }
  }
}

enum Thumbnail: Hashable {
  case kept(item: UUID)
  case web(URL)

  init?(_ raw: String) {
    if let path = raw.wholeMatch(of: /\/items\/([0-9a-f-]{36})\/thumbnail/), let item = UUID(uuidString: String(path.1)) {
      self = .kept(item: item)
    } else if let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased()) {
      self = .web(url)
    } else {
      return nil
    }
  }
}

enum ImageCache {
  private static let cache = URLCache(
    memoryCapacity: 32 << 20, diskCapacity: 300 << 20,
    directory: URL.cachesDirectory.appending(path: "Thumbnails"))

  static let session: URLSession = {
    let config = URLSessionConfiguration.default
    config.urlCache = cache
    config.requestCachePolicy = .returnCacheDataElseLoad
    return URLSession(configuration: config)
  }()

  private static let decoded: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.totalCostLimit = 25 << 20
    return cache
  }()

  static func image(_ thumbnailURL: String, filling frame: CGSize, scale: CGFloat) async -> UIImage? {
    guard frame.width > 0, frame.height > 0 else { return nil }
    let key = "\(thumbnailURL) \(Int((frame.width * scale).rounded(.up)))x\(Int((frame.height * scale).rounded(.up)))" as NSString
    if let image = decoded.object(forKey: key) { return image }
    if let running = decoding[key] { return await running.value }
    let started = generation
    let running = Task { () -> UIImage? in
      guard let data = await data(thumbnailURL), let image = await decode(data, filling: frame, scale: scale) else { return nil }
      if started == generation {
        decoded.setObject(image, forKey: key, cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
      }
      return image
    }
    decoding[key] = running
    defer { decoding[key] = nil }
    return await running.value
  }

  private static var decoding: [NSString: Task<UIImage?, Never>] = [:]
  /// Bumped by forget and clear, so a decode already running doesn't put its image back.
  private static var generation = 0

  /// kCGImageSourceThumbnailMaxPixelSize caps the long side, so this is the long
  /// side at which the fill-cropped image still covers `frame`.
  nonisolated static func maxPixelSize(filling frame: CGSize, scale: CGFloat, image: CGSize) -> Int {
    let width = Int((frame.width * scale).rounded(.up)), height = Int((frame.height * scale).rounded(.up))
    let (imageWidth, imageHeight) = (Int(image.width), Int(image.height))
    let long = max(imageWidth, imageHeight)
    let needed = max((width * long).divided(roundingUpBy: imageWidth), (height * long).divided(roundingUpBy: imageHeight))
    return min(long, needed)
  }

  @concurrent nonisolated static func decode(_ data: Data, filling frame: CGSize, scale: CGFloat) async -> UIImage? {
    let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, noCache),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
    else { return nil }
    let orientation = (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init)
    let turned = orientation.map { [.left, .right, .leftMirrored, .rightMirrored].contains($0) } ?? false
    let size = turned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    let options = [
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize(filling: frame, scale: scale, image: size),
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options).map { UIImage(cgImage: $0) }
  }

  private static func data(_ thumbnailURL: String) async -> Data? {
    switch Thumbnail(thumbnailURL) {
    case .kept(let item): await keptData(item)
    case .web(let url): await webData(url)
    case nil: nil
    }
  }

  private static func webData(_ url: URL) async -> Data? {
    guard let (data, response) = try? await session.data(from: url) else { return nil }
    // Under this cache policy a cached error would come back forever.
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      cache.removeCachedResponse(for: URLRequest(url: url))
      return nil
    }
    return data
  }

  static func forget(_ thumbnailURL: String?) {
    guard let thumbnail = thumbnailURL.flatMap(Thumbnail.init), let key = key(thumbnail) else { return }
    cache.removeCachedResponse(for: key)
    generation += 1
    decoded.removeAllObjects()
  }

  private static func key(_ thumbnail: Thumbnail) -> URLRequest? {
    switch thumbnail {
    case .kept(let item):
      (try? APIClient.shared.request(APIClient.thumbnailPath(item), token: nil).url).map { URLRequest(url: $0) }
    case .web(let url): URLRequest(url: url)
    }
  }

  private static func keptData(_ item: UUID) async -> Data? {
    guard let key = key(.kept(item: item)) else { return nil }
    let cache = self.cache
    let saved = await Task.detached { cache.cachedResponse(for: key)?.data }.value
    if let saved { return saved }
    let user = SessionStore.shared.current()?.user.id
    guard let (data, response) = try? await APIClient.shared.thumbnail(item: item) else { return nil }
    if response.mimeType?.hasPrefix("image/") == true, SessionStore.shared.current()?.user.id == user {
      cache.storeCachedResponse(CachedURLResponse(response: response, data: data), for: key)
    }
    return data
  }

  static func clear() {
    cache.removeAllCachedResponses()
    generation += 1
    decoded.removeAllObjects()
  }
}

struct StatusBadge: View {
  let status: ItemStatus
  var onDark = false

  var body: some View {
    HStack(spacing: 6) {
      Circle().fill(onDark ? Swatch.butter.fill : Palette.processingDot).frame(width: 7, height: 7)
      Text(status == .pending ? "Saving…" : "Analyzing…")
        .font(.footnote.weight(.semibold))
        .foregroundStyle(onDark ? Swatch.butter.fill : Palette.processing)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(onDark ? Swatch.butter.fill.opacity(0.16) : Palette.processingSoft, in: .capsule)
  }
}

struct ErrorNotice: View {
  let title: String
  var detail: String?
  var retry: (() -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(title, systemImage: "exclamationmark.circle")
        .font(.headline)
        .foregroundStyle(Palette.failed)
      if let detail { Text(detail).font(.subheadline).foregroundStyle(Palette.ink2) }
      if let retry {
        Button("Try again", action: retry)
          .buttonStyle(.bordered)
          .tint(Palette.ink)
          .padding(.top, 4)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .background(Palette.failedSoft, in: .rect(cornerRadius: 14))
  }
}

struct Chip: View {
  let label: String
  var count: Int?
  var dot: Color?
  var source: String?
  var symbol: String?
  var swatch: Swatch?
  var selected = false
  let action: () -> Void
  @ScaledMetric(relativeTo: .subheadline) private var badge: CGFloat = 20

  var body: some View {
    let platform = source.flatMap { Platform(source: $0) }
    let selectedInk = platform == nil ? Palette.onInk : .white
    Button(action: action) {
      HStack(spacing: 7) {
        if let platform, selected {
          BadgeOnColor(platform: platform, size: min(badge, 28))
        } else if let source {
          BadgeOnNeutral(source: source, size: min(badge, 28))
        }
        if let dot {
          Circle().fill(dot).frame(width: 10, height: 10)
            .overlay { Circle().strokeBorder(Palette.ink.opacity(0.18)) }
        }
        if let symbol {
          Image(systemName: symbol).font(.footnote.weight(.semibold))
            .foregroundStyle(selected ? selectedInk : swatch?.ink ?? Palette.accent)
        }
        Text(label)
        if let count { Text("\(count)").foregroundStyle(selected ? selectedInk.opacity(0.7) : swatch?.ink ?? Palette.ink3) }
      }
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(selected ? selectedInk : swatch == nil ? Palette.ink : Palette.onPastel)
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .frame(minHeight: 40)
      .background(fill(platform), in: Self.wrappingCapsule)
      .overlay { Self.wrappingCapsule.strokeBorder(edge(platform)) }
      .contentShape(Self.wrappingCapsule)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func fill(_ platform: Platform?) -> AnyShapeStyle {
    selected ? platform?.surface ?? AnyShapeStyle(Palette.ink) : AnyShapeStyle(swatch?.fill ?? Palette.card)
  }

  private func edge(_ platform: Platform?) -> Color {
    if selected { return platform == nil ? .clear : Palette.postEdge }
    return swatch == nil ? Palette.hairline : .clear
  }

  private static let wrappingCapsule = RoundedRectangle(cornerRadius: 20)
}

struct AccountButton: View {
  @Environment(AppModel.self) private var app
  @State private var showSettings = false

  var body: some View {
    Button {
      showSettings = true
    } label: {
      Text(Format.initials(app.session?.user.displayName ?? app.session?.user.email ?? "").nilIfEmpty ?? "?")
        .font(.footnote.weight(.semibold))
        .foregroundStyle(Palette.onInk)
        .frame(width: 32, height: 32)
        .background(Palette.ink, in: .circle)
    }
    .accessibilityLabel("Account and settings")
    .sheet(isPresented: $showSettings) { SettingsView().closesOnShow() }
  }
}

struct Eyebrow: View {
  let text: String
  let color: Color

  init(_ text: String, color: Color = Palette.ink2) {
    self.text = text
    self.color = color
  }

  var body: some View {
    Text(text.uppercased())
      .font(.caption.weight(.semibold))
      .tracking(0.6)
      .foregroundStyle(color)
  }
}

struct WikiTile: View {
  var slug: String?
  var size: CGFloat = 40

  var body: some View {
    let swatch = slug.map(Swatch.topic)
    Image(systemName: "book.closed")
      .font(.system(size: size * 0.42, weight: .semibold))
      .foregroundStyle(swatch?.ink ?? Palette.accent)
      .frame(width: size, height: size)
      .background(swatch?.fill ?? Palette.accentSoft, in: .rect(cornerRadius: size >= 40 ? 12 : 8))
  }
}

struct PressableCardStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .scaleEffect(configuration.isPressed ? 0.97 : 1)
      .animation(.snappy(duration: 0.18), value: configuration.isPressed)
  }
}

extension View {
  func endsAtSideBars() -> some View {
    clipped().contentShape(.rect)
  }
}

struct Masonry<Item: Identifiable, Content: View>: View {
  let items: [Item]
  var columns = 2
  let estimate: (Item) -> CGFloat
  @ViewBuilder let content: (Item) -> Content
  var spacing: CGFloat = 10

  var body: some View {
    let split = Self.split(items, columns: columns, estimate: estimate)
    HStack(alignment: .top, spacing: spacing) {
      ForEach(split.indices, id: \.self) { c in
        LazyVStack(spacing: spacing) {
          ForEach(split[c]) { content($0) }
        }
        .frame(maxWidth: .infinity, alignment: .top)
      }
    }
  }

  static func split(_ items: [Item], columns: Int = 2, estimate: (Item) -> CGFloat) -> [[Item]] {
    var split = [[Item]](repeating: [], count: max(columns, 1))
    var heights = [CGFloat](repeating: 0, count: split.count)
    for item in items {
      let c = heights.indices.min { heights[$0] < heights[$1] }!
      split[c].append(item)
      heights[c] += estimate(item)
    }
    return split
  }
}

struct LinkRow<Leading: View>: View {
  let title: String
  var subtitle: String?
  @ViewBuilder let leading: Leading

  var body: some View {
    HStack(spacing: 12) {
      leading
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.headline).foregroundStyle(Palette.ink).lineLimit(2)
        if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(Palette.ink3).lineLimit(1) }
      }
      Spacer(minLength: 0)
      Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Palette.hairlineStrong)
    }
    .contentShape(.rect)
  }
}

struct FlowLayout: Layout {
  var spacing: CGFloat = 8

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
    return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: rows.last.map { $0.y + $0.height } ?? 0)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for row in arrange(width: bounds.width, subviews: subviews) {
      var x = bounds.minX
      for (index, size) in zip(row.indices, row.sizes) {
        subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
        x += size.width + spacing
      }
    }
  }

  private func size(of view: LayoutSubview, in width: CGFloat) -> CGSize {
    let ideal = view.sizeThatFits(.unspecified)
    return ideal.width <= width ? ideal : view.sizeThatFits(ProposedViewSize(width: width, height: nil))
  }

  private struct Row {
    var indices: [Int] = []
    var sizes: [CGSize] = []
    var y: CGFloat = 0
    var width: CGFloat = 0
    var height: CGFloat = 0
  }

  private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
    var rows: [Row] = [Row()]
    for (i, view) in subviews.enumerated() {
      let size = size(of: view, in: width)
      if rows[rows.count - 1].width + size.width > width, !rows[rows.count - 1].indices.isEmpty {
        let last = rows[rows.count - 1]
        rows.append(Row(y: last.y + last.height + spacing))
      }
      rows[rows.count - 1].indices.append(i)
      rows[rows.count - 1].sizes.append(size)
      rows[rows.count - 1].width += size.width + spacing
      rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
    }
    return rows
  }
}

private extension Int {
  nonisolated func divided(roundingUpBy divisor: Int) -> Int {
    (self + divisor - 1) / divisor
  }
}
