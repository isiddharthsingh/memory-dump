import Foundation
import Testing

@testable import MemoryDump

/// Copy from a reel: the parts a saved reel's text is split into.
@Suite struct ReelTextTests {
  private static let reel = """
    Author: @devreels

    Description:
    4 steps to make Claude Code run your tests after every edit.

    Transcript:
    پہلے اپنی سیٹنگز فائل کھولیں

    User note:
    try on the side project

    On screen:
    ~/.claude/settings.json
    "matcher": "Edit|Write"

    "command": "npm test"
    """

  @Test func readsTheOnScreenTextTheTranscriptAndTheCaption() {
    let content = ReaderContent(rawText: Self.reel)
    #expect(content.onScreen == "~/.claude/settings.json\n\"matcher\": \"Edit|Write\"")
    #expect(content.transcript == "پہلے اپنی سیٹنگز فائل کھولیں")
    #expect(content.caption == "4 steps to make Claude Code run your tests after every edit.")
    #expect(content.note == "try on the side project")
    #expect(ReelTextCard.parts(content) == [.onScreen, .said, .caption])
  }
}
