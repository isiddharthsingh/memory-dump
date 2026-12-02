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

/// Remind me: the quick choices and how a time reads.
@Suite struct ReminderChoiceTests {
  private static var calendar: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "America/New_York")!
    return c
  }()

  private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
    Self.calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
  }

  @Test func aWeekdayAfternoonOffersTonightTomorrowTheWeekendAndNextWeek() {
    // Wednesday, December 2, 2026, 2 PM.
    let choices = ReminderChoice.presets(now: date(2026, 12, 2, 14), calendar: Self.calendar)
    #expect(choices.map(\.label) == ["Tonight", "Tomorrow morning", "This weekend", "Next week"])
    #expect(choices.map(\.date) == [date(2026, 12, 2, 20), date(2026, 12, 3, 9), date(2026, 12, 5, 10), date(2026, 12, 7, 9)])
  }

  @Test func lateInTheDayThereIsNoTonight() {
    let choices = ReminderChoice.presets(now: date(2026, 12, 2, 19, 30), calendar: Self.calendar)
    #expect(!choices.map(\.label).contains("Tonight"))
  }

  @Test func onlyTheCurrentReminderIsClearedOrMoved() {
    let monday = date(2026, 12, 7, 9)
    #expect(Reminders.isCurrent(monday, monday))
    // Moved to Friday since Monday's rang: Monday's tap leaves it alone.
    #expect(!Reminders.isCurrent(monday, date(2026, 12, 11, 9)))
    // Cleared since, or a notification from before the time was carried.
    #expect(!Reminders.isCurrent(monday, nil))
    #expect(!Reminders.isCurrent(nil, monday))
  }
}

/// Smart Lists: what the editor sends and how a list reads.
@Suite struct SmartListTests {
  @Test func decodesAList() throws {
    let json = #"""
      {"id": "11111111-2222-3333-4444-555555555555", "name": "Interview prep", "words": ["interview"],
       "sources": [], "kinds": [], "done": null, "count": 25,
       "created_at": "2026-12-01T10:00:00Z", "updated_at": "2026-12-01T10:00:00Z"}
      """#
    let list = try JSONDecoder.api.decode(SmartList.self, from: Data(json.utf8))
    #expect(list.count == 25)
    #expect(list.rules == ListRules(words: ["interview"]))
  }
}
