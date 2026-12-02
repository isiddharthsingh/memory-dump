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

/// Try One: which how-to each day brings.
@Suite struct TryOnePlanTests {
  private static var calendar: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
  }()
  private let now = Date(timeIntervalSinceReferenceDate: 820_000_000)  // a day at 00:00 + offset

  @Test func eachDayBringsADifferentSave() {
    let plan = TryOne.plan(
      ["a", "b", "c", "d", "e", "f", "g", "h"], from: now, minutes: 19 * 60, skipped: [], pinned: [:], kept: [:],
      calendar: Self.calendar)
    #expect(plan.count == 7)
    #expect(Set(plan.map(\.item)).count == 7)
    #expect(plan.allSatisfy { Self.calendar.component(.hour, from: $0.fire) == 19 })
  }

  @Test func skippedSavesAreNeverPicked() {
    let plan = TryOne.plan(
      ["a", "b", "c"], from: now, minutes: 600, skipped: ["b"], pinned: [:], kept: [:], calendar: Self.calendar)
    #expect(!plan.map(\.item).contains("b"))
  }

  @Test func aDayKeepsItsPickAndAPinnedSaveWaitsForItsDay() {
    let today = TryOne.dayKey(now, calendar: Self.calendar)
    let tomorrow = TryOne.dayKey(now.addingTimeInterval(86_400), calendar: Self.calendar)
    let kept = TryOne.plan(
      ["a", "b", "c"], from: now, minutes: 600, skipped: [], pinned: [:], kept: [today: "c"], calendar: Self.calendar)
    #expect(kept.first?.item == "c")
    // "Tomorrow" on today's pick: not today, but tomorrow.
    let snoozed = TryOne.plan(
      ["a", "b", "c"], from: now, minutes: 600, skipped: [], pinned: [tomorrow: "c"], kept: [today: "c"],
      calendar: Self.calendar)
    #expect(snoozed[0].item != "c")
    #expect(snoozed[1].item == "c")
  }

  @Test func nothingToPickPlansNothing() {
    #expect(TryOne.plan([], from: now, minutes: 600, skipped: [], pinned: [:], kept: [:]).isEmpty)
    #expect(TryOne.plan(["a"], from: now, minutes: 600, skipped: ["a"], pinned: [:], kept: [:]).isEmpty)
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
