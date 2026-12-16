import SwiftUI

struct ReaderHero: View {
  let item: ItemDetail
  let style: ItemCardView.Style
  let author: String?
  let postText: String
  let topInset: CGFloat
  let play: () -> Void

  private static let mediaHeight: CGFloat = 250
  private static let plainHeight: CGFloat = 180
  private static let shape = UnevenRoundedRectangle(bottomLeadingRadius: 34, bottomTrailingRadius: 34)

  var body: some View {
    switch style {
    case .post: post
    case .video, .reel: playable(media(play: true))
    case .file:
      if item.thumbnailUrl != nil { media(fallback: Swatch.sky.fill, play: false) } else { file }
    case .article(true): media(play: false)
    case .article(false), .failed: monogram
    }
  }

  private var platform: Platform? { item.platform }
  private var surface: AnyShapeStyle { platform?.surface ?? AnyShapeStyle(Palette.sand) }

  private func playable(_ card: some View) -> some View {
    Button(action: play) { card }
      .buttonStyle(.plain)
      .accessibilityLabel("Play on \(siteName)")
  }

  private func media(fallback: Color = .clear, play: Bool) -> some View {
    ThumbnailFill(url: item.thumbnailUrl, fallback: fallback)
      .frame(height: topInset + Self.mediaHeight)
      .background(surface)
      .overlay(alignment: .bottomTrailing) {
        if play { PlayBadge(size: 60, platform: platform, onPicture: item.thumbnailUrl != nil).padding(18) }
      }
      .overlay(alignment: .bottomLeading) { sticker.padding(16) }
      .clipShape(Self.shape)
      .contentShape(Self.shape)
  }

  private var monogram: some View {
    Group {
      if let platform {
        PlatformMark(platform: platform, size: 84).foregroundStyle(.white)
      } else {
        Text(Format.domain(item.url).prefix(1).uppercased())
          .font(.custom(Font.SerifWeight.medium.rawValue, fixedSize: 120))
          .foregroundStyle(Palette.onPastel.opacity(0.85))
      }
    }
    .frame(maxWidth: .infinity)
    .frame(height: Self.plainHeight)
    .padding(.top, topInset)
    .background(surface)
    .overlay(alignment: .bottomLeading) { sticker.padding(16) }
    .clipShape(Self.shape)
    .overlay { edge }
    .accessibilityHidden(true)
  }

  private var file: some View {
    Image(systemName: Format.sourceKind(item.source).symbol)
      .font(.system(size: 56, weight: .semibold))
      .foregroundStyle(Swatch.sky.ink)
      .frame(maxWidth: .infinity)
      .frame(height: Self.plainHeight)
      .padding(.top, topInset)
      .background(Swatch.sky.fill)
      .overlay(alignment: .bottomLeading) { sticker.padding(16) }
      .clipShape(Self.shape)
      .accessibilityHidden(true)
  }

  private var post: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 11) {
        if let author {
          Text(Format.initials(author.replacing(/^u\//, with: "")))
            .font(.subheadline.weight(.heavy))
            .foregroundStyle(Palette.onPastel)
            .frame(width: 40, height: 40)
            .background(Swatch.topic(author).fill, in: .circle)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 1) {
            Text(author).font(.callout.weight(.bold)).foregroundStyle(.white)
            if let handle { Text(handle).font(.subheadline).foregroundStyle(.white) }
          }
        } else if let handle {
          Text(handle).font(.callout.weight(.bold)).foregroundStyle(.white)
        }
        Spacer(minLength: 0)
        if let platform { BadgeOnColor(platform: platform, size: 30) }
      }
      Text(postText)
        .font(.display(22, .semibold, relativeTo: .title3))
        .foregroundStyle(.white)
        .lineSpacing(3)
        .accessibilityAddTraits(.isHeader)
      if item.thumbnailUrl != nil {
        ThumbnailFill(url: item.thumbnailUrl, fallback: .white.opacity(0.08))
          .frame(height: 200)
          .clipShape(.rect(cornerRadius: 20))
          .accessibilityHidden(true)
      }
      Text("\(Format.domain(item.url)) · Saved \(Format.relativeTime(item.createdAt))")
        .font(.footnote)
        .foregroundStyle(.white)
    }
    .padding(EdgeInsets(top: topInset + 18, leading: 22, bottom: 24, trailing: 22))
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(surface, in: Self.shape)
    .overlay { edge }
  }

  private var edge: some View {
    Self.shape.strokeBorder(platform == nil ? .clear : Palette.postEdge)
      .mask(alignment: .bottom) { Rectangle().frame(height: 40) }
  }

  private var sticker: some View {
    HStack(spacing: 7) {
      BadgeOnNeutral(source: item.source, url: item.url, size: 20)
      Text(siteName).lineLimit(1)
    }
    .font(.footnote.weight(.bold))
    .foregroundStyle(Palette.ink)
    .padding(.leading, 8)
    .padding(.trailing, 13)
    .frame(minHeight: 34)
    .background(Palette.card, in: .capsule)
    .overlay { Capsule().strokeBorder(Palette.postEdge) }
    .shadow(color: Palette.shadow(0.15), radius: 6, y: 4)
    .rotationEffect(.degrees(-3))
  }

  private var siteName: String {
    if Format.isUploadedFile(item.url) { return Format.sourceKind(item.source).label }
    if platform == .substack { return Format.domain(item.url) }
    return platform?.name ?? Format.domain(item.url)
  }

  /// "@handle" from an x.com link; links without one ("/i/status/…") give nil.
  private var handle: String? {
    guard item.source == "twitter", let first = Format.path(item.url).split(separator: "/").first, first != "i"
    else { return nil }
    return "@\(first)"
  }
}

struct MiniCard: View {
  let item: ItemSummary

  var body: some View {
    let style = ItemCardView.style(source: item.source, url: item.url, hasImage: item.thumbnailUrl != nil)
    Group {
      if case .post = style {
        VStack(alignment: .leading, spacing: 8) {
          Text(item.source == "twitter" ? "X" : "r/")
            .font(.caption2.weight(.heavy))
            .foregroundStyle(Palette.onPastel)
            .frame(width: 22, height: 22)
            .background(.white, in: .circle)
          Text(title).font(.display(15, .semibold, relativeTo: .subheadline)).foregroundStyle(.white).lineLimit(5)
          Text(meta).font(.caption2).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.post)
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(Palette.postEdge) }
      } else {
        VStack(alignment: .leading, spacing: 0) {
          band(style)
          VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.display(14, .bold, relativeTo: .subheadline)).foregroundStyle(Palette.ink).lineLimit(3)
            Text(meta).font(.caption2).foregroundStyle(Palette.ink2).lineLimit(1)
          }
          .multilineTextAlignment(.leading)
          .padding(EdgeInsets(top: 9, leading: 11, bottom: 12, trailing: 11))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card)
      }
    }
    .frame(width: 150)
    .clipShape(.rect(cornerRadius: 20))
  }

  var title: String { item.title ?? Format.domain(item.url) }
  var meta: String { Format.sourceMeta(item.url, item.source) }

  private func band(_ style: ItemCardView.Style) -> some View {
    let fill: Color =
      switch style {
      case .video: Palette.video
      case .reel: Swatch.lilac.fill
      case .file: Swatch.sky.fill
      default: Palette.sand
      }
    return ThumbnailFill(url: item.thumbnailUrl, fallback: fill)
      .frame(height: 84)
      .overlay {
        if item.thumbnailUrl == nil {
          if case .file = style {
            Image(systemName: Format.sourceKind(item.source).symbol).font(.title2).foregroundStyle(Swatch.sky.ink)
          } else if case .article = style {
            Text(Format.domain(item.url).prefix(1).uppercased())
              .font(.custom(Font.SerifWeight.medium.rawValue, fixedSize: 44))
              .foregroundStyle(Palette.onPastel.opacity(0.85))
          }
        }
      }
      .overlay {
        switch style {
        case .video, .reel: PlayBadge(size: 36, platform: item.platform, onPicture: item.thumbnailUrl != nil)
        default: EmptyView()
        }
      }
  }
}

struct Pill: View {
  let label: String
  var fill: Color = Palette.card
  var ink: Color = Palette.ink
  var initials: String?

  var body: some View {
    HStack(spacing: 7) {
      if let initials {
        Text(initials)
          .font(.caption2.weight(.heavy))
          .foregroundStyle(Palette.onInk)
          .frame(width: 26, height: 26)
          .background(Palette.ink, in: .circle)
          .accessibilityHidden(true)
      }
      Text(label).lineLimit(1)
    }
    .font(.subheadline.weight(.semibold))
    .foregroundStyle(ink)
    .padding(.leading, initials == nil ? 14 : 4)
    .padding(.trailing, 14)
    .frame(minHeight: 34)
    .background(fill, in: .capsule)
  }
}

struct KindCard: View {
  let item: ItemDetail
  let setDone: (Bool) -> Void
  @Environment(\.openURL) private var openURL

  var body: some View {
    if let kind = Format.kind(item.kind) {
      let details = item.details ?? ItemDetails()
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          Label((details.places?.count ?? 0) > 1 ? kind.plural : kind.singular, systemImage: kind.symbol)
            .font(.footnote.weight(.bold)).foregroundStyle(Palette.accent)
          Spacer()
          if let price = details.price { Pill(label: price, fill: Palette.ground) }
        }
        ForEach(details.places ?? [], id: \.self) { place in
          Button {
            if let url = Format.mapsURL(place.query) { openURL(url) }
          } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
              VStack(alignment: .leading, spacing: 2) {
                Text(place.name).font(.body.weight(.semibold)).foregroundStyle(Palette.ink)
                if !place.address.isEmpty {
                  Text(place.address).font(.subheadline).foregroundStyle(Palette.ink2)
                }
              }
              .multilineTextAlignment(.leading)
              Spacer()
              Image(systemName: "map").font(.subheadline.weight(.semibold)).foregroundStyle(Palette.accent)
            }
          }
          .buttonStyle(.plain)
          .accessibilityHint("Opens in Maps")
        }
        if let ingredients = details.ingredients {
          listed("Ingredients", ingredients.map { ("•", $0) })
        }
        if let steps = details.steps, !steps.isEmpty {
          StepsChecklist(item: item, steps: steps, setDone: setDone)
        }
        Button {
          setDone(!item.isDone)
        } label: {
          Label(kind.done, systemImage: item.isDone ? "checkmark.circle.fill" : "circle")
            .font(.subheadline.weight(.bold))
            .foregroundStyle(item.isDone ? Palette.onInk : Palette.ink)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(item.isDone ? Palette.ready : Palette.fill, in: .capsule)
        }
        .buttonStyle(PressableCardStyle())
        .accessibilityAddTraits(item.isDone ? .isSelected : [])
      }
      .padding(EdgeInsets(top: 18, leading: 20, bottom: 20, trailing: 20))
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Palette.card, in: .rect(cornerRadius: 24))
      .padding(.horizontal, 16)
      .padding(.top, 16)
    }
  }

  private func listed(_ title: String, _ rows: [(String, String)]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Eyebrow(title)
      ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(row.0).foregroundStyle(Palette.ink3).frame(minWidth: 18, alignment: .leading)
          Text(row.1).foregroundStyle(Palette.inkReading)
        }
        .font(.body)
      }
    }
  }
}
