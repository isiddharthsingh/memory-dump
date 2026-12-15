import SwiftUI
import UIKit

struct KeepsCard: View {
  let title: String
  let keeps: [Keep]

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Eyebrow(title)
      ForEach(Array(keeps.enumerated()), id: \.offset) { _, keep in
        switch keep.type {
        case "link": KeptLink(keep: keep)
        case "list", "videos": KeptList(keep: keep)
        case "poem": KeptPoem(keep: keep)
        default: KeptBlock(keep: keep)
        }
      }
    }
    .padding(18)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Palette.card, in: .rect(cornerRadius: 24))
    .padding(.horizontal, 16)
    .padding(.top, 16)
  }
}

private struct KeptLink: View {
  let keep: Keep
  @Environment(AppModel.self) private var app
  @Environment(\.openURL) private var openURL
  @ScaledMetric private var badge: CGFloat = 44

  var body: some View {
    let link = Format.linkName(keep.text ?? "")
    Button {
      if let url = keep.url.flatMap(URL.init) { openURL(url) }
    } label: {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text(keep.label).font(.footnote.weight(.semibold)).foregroundStyle(Palette.ink2)
          Text(link.name).font(.headline).foregroundStyle(Palette.ink)
          if let at = link.at { Text(at).font(.footnote).foregroundStyle(Palette.ink3) }
        }
        .multilineTextAlignment(.leading)
        Spacer(minLength: 0)
        Image(systemName: "arrow.up.right")
          .font(.subheadline.weight(.bold))
          .foregroundStyle(Palette.accent)
          .frame(width: badge, height: badge)
          .background(Palette.accentSoft, in: .circle)
          .accessibilityHidden(true)
      }
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button("Copy link", systemImage: "doc.on.doc") {
        UIPasteboard.general.string = keep.url
        app.show("Link copied", ok: true, symbol: "doc.on.doc")
      }
    }
    .accessibilityHint("Opens the link")
  }
}

private struct KeptBlock: View {
  let keep: Keep
  @State private var expanded = false
  @State private var shownHeight: CGFloat = 0
  @State private var fullHeight: CGFloat = 0

  private static let shownLines = 12
  private static let unhyphenated = Locale.Language(identifier: "zxx")

  var body: some View {
    let text = keep.copied
    let isPrompt = keep.type == "prompt"
    let font: Font = isPrompt ? .callout : .callout.monospaced()
    let language: TypesettingLanguage = isPrompt ? .automatic : .explicit(Self.unhyphenated)
    VStack(alignment: .leading, spacing: 4) {
      KeptHeader(label: keep.label) { CopyButton(text: text, of: keep.label, filled: true) }
      Text(text)
        .font(font)
        .typesettingLanguage(language)
        .foregroundStyle(Palette.inkReading)
        .lineLimit(expanded ? nil : Self.shownLines)
        .textSelection(.enabled)
        .readingDirection(of: isPrompt ? text : "")
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shownHeight = $0 }
        .background(alignment: .topLeading) {
          Text(text)
            .font(font)
            .typesettingLanguage(language)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
            .hidden()
        }
        .padding(.trailing, 8)
      if !expanded, fullHeight > shownHeight + 1 {
        Button("Show all") { expanded = true }
          .font(.subheadline.weight(.bold))
          .foregroundStyle(Palette.accent)
          .frame(minHeight: 44)
          .contentShape(.rect)
          .buttonStyle(.plain)
      }
    }
    .padding(EdgeInsets(top: 8, leading: 14, bottom: 12, trailing: 8))
    .background(Palette.surfaceMuted, in: .rect(cornerRadius: 14))
  }
}

private struct KeptList: View {
  let keep: Keep
  @Environment(\.openURL) private var openURL

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      KeptHeader(label: keep.label) { CopyButton(text: keep.copied, title: "Copy list", of: keep.label) }
      ForEach(Array((keep.rows ?? []).enumerated()), id: \.offset) { index, row in
        Divider().overlay(Palette.hairline)
        if let url = keep.type == "videos" ? Format.youtubeURL(row) : row.url.flatMap(URL.init) {
          Button { openURL(url) } label: {
            line(index + 1, row, symbol: keep.type == "videos" ? "play.fill" : "arrow.up.right")
          }
          .buttonStyle(.plain)
          .accessibilityHint(keep.type == "videos" ? "Searches YouTube" : "Opens the link")
        } else {
          line(index + 1, row, symbol: nil)
        }
      }
    }
  }

  private func line(_ number: Int, _ row: Keep.Row, symbol: String?) -> some View {
    HStack(spacing: 10) {
      Text("\(number)")
        .font(.footnote.weight(.bold).monospacedDigit())
        .foregroundStyle(Palette.ink3)
        .frame(minWidth: 18, alignment: .leading)
      VStack(alignment: .leading, spacing: 2) {
        Text(row.name).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
        if !row.by.isEmpty { Text(row.by).font(.footnote).foregroundStyle(Palette.ink3) }
      }
      .multilineTextAlignment(.leading)
      Spacer(minLength: 0)
      if let symbol {
        Image(systemName: symbol)
          .font(.footnote.weight(.bold))
          .foregroundStyle(Palette.accent)
          .accessibilityHidden(true)
      }
    }
    .padding(.vertical, 10)
    .frame(minHeight: 44)
    .contentShape(.rect)
    .accessibilityElement(children: .combine)
  }
}

private struct KeptPoem: View {
  let keep: Keep

  var body: some View {
    let text = keep.text ?? ""
    VStack(alignment: .leading, spacing: 4) {
      KeptHeader(label: keep.label) { CopyButton(text: text, of: keep.label) }
      Text(text)
        .font(TodaysLineCard.isDevanagari(text) ? .devanagari(17) : .serif(19))
        .lineSpacing(5)
        .foregroundStyle(Palette.inkReading)
        .textSelection(.enabled)
        .readingDirection(of: text)
    }
  }
}

private struct KeptHeader<Copy: View>: View {
  let label: String
  @ViewBuilder let copy: Copy
  @Environment(\.dynamicTypeSize) private var size

  var body: some View {
    let layout =
      size.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout())
    layout {
      Text(label)
        .font(.footnote.weight(.semibold))
        .foregroundStyle(Palette.ink2)
        .frame(maxWidth: .infinity, alignment: .leading)
      copy
    }
  }
}

extension View {
  func readingDirection(of text: String) -> some View {
    multilineTextAlignment(.leading)
      .frame(maxWidth: .infinity, alignment: .leading)
      .environment(\.layoutDirection, Format.isRightToLeft(text) ? .rightToLeft : .leftToRight)
  }
}

struct CopyButton: View {
  let text: String
  var title = "Copy"
  let of: String
  var filled = false
  @State private var copied = false

  var body: some View {
    Button {
      UIPasteboard.general.string = text
      Haptics.success()
      copied = true
      Task {
        try? await Task.sleep(for: .seconds(2))
        copied = false
      }
    } label: {
      Label(copied ? "Copied" : title, systemImage: copied ? "checkmark" : "doc.on.doc")
        .font(.footnote.weight(.semibold))
        .foregroundStyle(copied ? Palette.ready : filled ? Palette.ink : Palette.accent)
        .padding(.horizontal, filled ? 11 : 0)
        .frame(minHeight: 34)
        .background(filled ? Palette.fill : .clear, in: .capsule)
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(copied ? "Copied" : "\(title), \(of)")
  }
}
