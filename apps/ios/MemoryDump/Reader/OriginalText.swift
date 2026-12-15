import SwiftUI

struct OriginalTextRow: View {
  let content: ReaderContent
  @State private var open = false

  var body: some View {
    if let title = Self.title(content) {
      Button { open = true } label: {
        HStack(spacing: 10) {
          Image(systemName: "text.alignleft").font(.subheadline).accessibilityHidden(true)
          Text(title).font(.subheadline.weight(.medium)).multilineTextAlignment(.leading)
          Spacer()
          Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Palette.ink3)
            .accessibilityHidden(true)
        }
        .foregroundStyle(Palette.ink2)
        .padding(.horizontal, 18)
        .frame(minHeight: 48)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .padding(.horizontal, 16)
      .padding(.top, 8)
      .sheet(isPresented: $open) { OriginalTextSheet(content: content).closesOnShow() }
    }
  }

  static func title(_ content: ReaderContent) -> String? {
    switch (content.caption, content.transcript) {
    case (_?, _?): "Caption and transcript"
    case (_?, nil): "Caption"
    case (nil, _?): "Transcript"
    case (nil, nil): nil
    }
  }
}

private struct OriginalTextSheet: View {
  let content: ReaderContent
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 28) {
          if let caption = content.caption { part("Caption", caption) }
          if let transcript = content.transcript {
            part("Transcript", transcript, hint: "Written down automatically, so some words may be wrong.")
          }
        }
        .padding(20)
      }
      .background(Palette.ground)
      .navigationTitle("Original text")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
    .presentationDetents([.medium, .large])
  }

  private func part(_ title: String, _ text: String, hint: String? = nil) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Eyebrow(title)
        Spacer()
        CopyButton(text: text, of: title)
      }
      if let hint { Text(hint).font(.footnote).foregroundStyle(Palette.ink3) }
      Text(text)
        .font(.body)
        .lineSpacing(4)
        .foregroundStyle(Palette.inkReading)
        .textSelection(.enabled)
        .readingDirection(of: text)
    }
  }
}
