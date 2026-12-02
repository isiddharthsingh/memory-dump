import SwiftUI
import UIKit

/// What a saved reel or post carried as text: the words on screen (read from
/// its frames), what was said, and its caption. Each line can be copied, and
/// the text selected, so a setting shown for a second can be typed on a Mac.
struct ReelTextCard: View {
  enum Part: String, CaseIterable, Identifiable {
    case onScreen = "On screen"
    case said = "Said"
    case caption = "Caption"

    var id: Self { self }

    var hint: String {
      switch self {
      case .onScreen: "Text read from the video. Check the reel if a character looks off."
      case .said: "What was said, as heard."
      case .caption: "The post’s caption."
      }
    }
  }

  let content: ReaderContent
  @State private var part: Part?
  /// The line just copied, for a moment, so its button says so.
  @State private var copied: String?

  /// The parts this save has, in tab order.
  static func parts(_ content: ReaderContent) -> [Part] {
    Part.allCases.filter { text($0, in: content) != nil }
  }

  static func text(_ part: Part, in content: ReaderContent) -> String? {
    switch part {
    case .onScreen: content.onScreen
    case .said: content.transcript
    case .caption: content.caption
    }
  }

  /// One row per line of the text; blank lines dropped.
  static func lines(_ text: String) -> [String] {
    text.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
  }

  var body: some View {
    let parts = Self.parts(content)
    if let shown = part ?? parts.first, let text = Self.text(shown, in: content) {
      VStack(alignment: .leading, spacing: 12) {
        Eyebrow(content.onScreen != nil || content.transcript != nil ? "From the reel" : "From the post")
        if parts.count > 1 {
          Picker("Show", selection: Binding(get: { shown }, set: { part = $0; copied = nil })) {
            ForEach(parts) { Text($0.rawValue).tag($0) }
          }
          .pickerStyle(.segmented)
        }
        Text(shown.hint).font(.caption).foregroundStyle(Palette.ink3)
        VStack(spacing: 6) {
          ForEach(Array(Self.lines(text).enumerated()), id: \.offset) { _, line in
            row(line, mono: shown == .onScreen)
          }
        }
        Button {
          copy(text, key: "all")
        } label: {
          Label(copied == "all" ? "Copied" : "Copy all", systemImage: copied == "all" ? "checkmark" : "doc.on.doc")
            .font(.subheadline.weight(.bold))
            .foregroundStyle(Palette.accent)
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
      }
      .padding(18)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Palette.card, in: .rect(cornerRadius: 24))
      .padding(.horizontal, 16)
      .padding(.top, 16)
    }
  }

  private func row(_ line: String, mono: Bool) -> some View {
    let done = copied == line
    let rtl = Format.isRightToLeft(line)
    return HStack(alignment: .center, spacing: 8) {
      Text(line)
        .font(mono ? .callout.monospaced() : .callout)
        .foregroundStyle(Palette.inkReading)
        .multilineTextAlignment(rtl ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: rtl ? .trailing : .leading)
        .textSelection(.enabled)
      Button {
        copy(line, key: line)
      } label: {
        Label(done ? "Copied" : "Copy", systemImage: done ? "checkmark" : "doc.on.doc")
          .font(.caption.weight(.semibold))
          .foregroundStyle(done ? Palette.onInk : Palette.ink)
          .padding(.horizontal, 10)
          .frame(minHeight: 32)
          .background(done ? Palette.ready : Palette.card, in: .capsule)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(done ? "Copied" : "Copy this line")
    }
    .padding(.leading, 12)
    .padding(.trailing, 6)
    .padding(.vertical, 6)
    .frame(minHeight: 44)
    .background(Palette.surfaceMuted, in: .rect(cornerRadius: 12))
  }

  private func copy(_ text: String, key: String) {
    UIPasteboard.general.string = text
    Haptics.success()
    copied = key
    Task {
      try? await Task.sleep(for: .seconds(2))
      if copied == key { copied = nil }
    }
  }
}
