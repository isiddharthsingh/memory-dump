import CoreLocation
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

/// Nearby: which places are watched, and when one may alert.
@Suite struct NearbyPlannerTests {
  private func spot(_ id: String, _ lat: Double, done: Bool = false, address: Bool = true) -> NearbyPlanner.Spot {
    NearbyPlanner.Spot(id: id, latitude: lat, longitude: 0, done: done, hasAddress: address)
  }

  @Test func watchesTheNearestUndonePlacesWithAnAddress() {
    let here = CLLocation(latitude: 0, longitude: 0)
    let spots = [spot("far", 0.5), spot("done", 0.001, done: true), spot("noaddress", 0.001, address: false), spot("near", 0.002)]
    #expect(NearbyPlanner.nearest(spots, to: here).map(\.id) == ["near", "far"])
    #expect(NearbyPlanner.nearest(spots, to: here, limit: 1).map(\.id) == ["near"])
  }

  @Test func namesConditionsWithLettersAndDigitsOnly() {
    let id = NearbyAlerts.conditionID("6f1c1b0e-6b8e-4c33-9f55-5a1b2c3d4e5f|Joe's Pizza|7 Carmine St, New York")
    #expect(id.wholeMatch(of: /p[0-9a-f]{24}/) != nil)
    #expect(id == NearbyAlerts.conditionID("6f1c1b0e-6b8e-4c33-9f55-5a1b2c3d4e5f|Joe's Pizza|7 Carmine St, New York"))
    #expect(id != NearbyAlerts.conditionID("other"))
  }

  @Test func alertsOncePerPlaceAndTwiceADay() {
    let now = Date.now
    #expect(NearbyPlanner.mayAlert("a", now: now, history: [:]))
    #expect(!NearbyPlanner.mayAlert("a", now: now, history: ["a": now.addingTimeInterval(-86_400 * 30)]))
    #expect(!NearbyPlanner.mayAlert("c", now: now, history: ["a": now, "b": now]))
    #expect(NearbyPlanner.mayAlert("c", now: now, history: ["a": now.addingTimeInterval(-86_400 * 2)]))
  }
}

/// This Week: when the weekly alert comes, and the page's shape.
@Suite struct WeekTests {
  @Test func theAlertComesAfterThePageIsWrittenAtAWakingHour() {
    // Saturday, November 28, 2026 at noon UTC: the coming Sunday is the 29th.
    func fire(_ zone: String, now: Date = Date(timeIntervalSince1970: 1_795_867_200)) -> DateComponents {
      WeekAlert.fireTime(timeZone: TimeZone(identifier: zone)!, now: now)
    }
    // Written Sunday 17:00 UTC.
    #expect(fire("Europe/London").weekday == 1 && fire("Europe/London").hour == 17)
    #expect(fire("America/New_York").weekday == 1 && fire("America/New_York").hour == 12)
    #expect(fire("America/Los_Angeles").weekday == 1 && fire("America/Los_Angeles").hour == 9)
    // 22:30 in India: the next morning instead.
    #expect(fire("Asia/Kolkata").weekday == 2 && fire("Asia/Kolkata").hour == 9)
    // 06:00 Monday in Auckland (UTC+13 in December): 9 AM that day.
    #expect(fire("Pacific/Auckland").weekday == 2 && fire("Pacific/Auckland").hour == 9)
    // In summer time it is still 17:00 UTC, not an hour earlier as the
    // server starts writing: Wednesday, July 1, 2026, the coming Sunday the 5th.
    let july = Date(timeIntervalSince1970: 1_782_907_200)
    #expect(fire("Europe/London", now: july).hour == 18)
    #expect(fire("America/New_York", now: july).hour == 13)
  }

  @Test func decodesThePage() throws {
    let a = "6f1c1b0e-6b8e-4c33-9f55-5a1b2c3d4e5f"
    let json = #"""
      {"id": "11111111-2222-3333-4444-555555555555", "starts_at": "2026-11-22T17:00:00Z",
       "ends_at": "2026-11-29T17:00:00Z", "saves": 56,
       "themes": [{"name": "Claude Code", "count": 21, "text": "Hooks run tests [item:\#(a)].", "items": ["\#(a)"]}],
       "repeats": [], "try": ["\#(a)"],
       "items": [{"id": "\#(a)", "url": "https://a.com", "source": "instagram", "status": "ready", "title": "Hooks",
                  "summary": null, "thumbnail_url": null, "tags": null, "created_at": "2026-11-25T10:00:00Z",
                  "remind_at": "2026-12-05T15:00:00Z"}],
       "created_at": "2026-11-29T17:01:00Z"}
      """#
    let brief = try JSONDecoder.api.decode(Brief.self, from: Data(json.utf8))
    #expect(brief.tryItems == [UUID(uuidString: a)!])
    #expect(brief.item(UUID(uuidString: a)!)?.remindAt != nil)
    #expect(WeekView.headline(brief) == "56 saves, 1 theme")
    let now = brief.endsAt.addingTimeInterval(3 * 86_400)
    #expect(LibraryModel.recent(brief, now: now) != nil)
    #expect(LibraryModel.recent(brief, now: brief.endsAt.addingTimeInterval(8 * 86_400)) == nil)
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
