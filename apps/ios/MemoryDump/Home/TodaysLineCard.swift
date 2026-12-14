import SwiftUI
import UIKit

struct TodaysLineCard: View {
  let line: TodaysLine
  let open: () -> Void
  let hide: () -> Void
  @Environment(AppModel.self) private var app

  private static let shape = RoundedRectangle(cornerRadius: 24)

  var body: some View {
    Button(action: open) {
      VStack(alignment: .leading, spacing: 12) {
        Eyebrow("Today’s line", color: Palette.sand)
        Text(spoken)
          .font(devanagari ? .devanagari(25, relativeTo: .title2) : .serif(27, relativeTo: .title2))
          .lineSpacing(devanagari ? 0 : 4)
          .foregroundStyle(.white)
          .multilineTextAlignment(rightToLeft ? .trailing : .leading)
          .frame(maxWidth: .infinity, alignment: rightToLeft ? .trailing : .leading)
          .fixedSize(horizontal: false, vertical: true)
        if let meaning = line.meaning {
          Text(meaning)
            .font(.serif(16, relativeTo: .callout))
            .foregroundStyle(.white.opacity(0.82))
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        Text(Self.credit(line))
          .font(.footnote)
          .foregroundStyle(.white.opacity(0.7))
          .multilineTextAlignment(.leading)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(EdgeInsets(top: 22, leading: 22, bottom: 20, trailing: 22))
      .background(Palette.post, in: Self.shape)
      .overlay { Self.shape.strokeBorder(Palette.postEdge) }
      .contentShape(.contextMenuPreview, Self.shape)
    }
    .buttonStyle(PressableCardStyle())
    .contextMenu {
      Button("Open the save", systemImage: "arrow.up.forward", action: open)
      Button("Copy line", systemImage: "doc.on.doc") {
        UIPasteboard.general.string = line.text
        app.show("Line copied", ok: true, symbol: "doc.on.doc")
      }
      Divider()
      Button(action: hide) {
        Text("Don’t show this line again")
        Text("The save stays in your Library")
        Image(systemName: "eye.slash")
      }
    }
    .accessibilityHint("Opens the save it’s from")
  }

  private var rightToLeft: Bool { Format.isRightToLeft(line.text) }
  private var devanagari: Bool { Self.isDevanagari(line.text) }

  private var spoken: AttributedString {
    var text = AttributedString(line.text)
    if let language = line.language { text.languageIdentifier = language }
    return text
  }

  static func isDevanagari(_ text: String) -> Bool {
    text.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) }
  }

  static func credit(_ line: TodaysLine, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
    var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
    style.locale = locale
    style.timeZone = timeZone
    let saved = "saved " + line.item.createdAt.formatted(style)
    let said = line.saidBy.flatMap { said in
      line.postedBy.map { sameName(said, $0) } == true ? nil : said
    }
    let who: String? =
      switch (line.postedBy, said) {
      case let (posted?, said?): "@\(posted), quoting \(said)"
      case let (posted?, nil): "@\(posted)"
      case let (nil, said?): said
      case (nil, nil): nil
      }
    return [who ?? Format.domain(line.item.url), saved].joined(separator: " · ")
  }

  private static func sameName(_ name: String, _ handle: String) -> Bool {
    let letters = { (s: String) in s.lowercased().filter(\.isLetter) }
    return letters(name) == letters(handle)
  }
}
