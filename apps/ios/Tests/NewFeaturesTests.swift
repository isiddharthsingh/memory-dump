import CoreLocation
import Foundation
import Testing

@testable import MemoryDump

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
    #expect(OriginalTextRow.title(content) == "Caption and transcript")
    #expect(!content.isEmptyPost && content.isReel("https://www.instagram.com/p/abc/"))
  }

  @Test func theRowNamesOnlyTheTextThePostHas() {
    let photo = ReaderContent(rawText: "Title: A post\n\nDescription: 14 channels")
    #expect(OriginalTextRow.title(photo) == "Caption")
    #expect(!photo.isReel("https://www.instagram.com/p/abc/"))
    let onlyFrames = ReaderContent(rawText: "Author: @a\n\nOn screen:\nYou can")
    #expect(OriginalTextRow.title(onlyFrames) == nil)
    #expect(!onlyFrames.isEmptyPost)
    #expect(ReaderContent(rawText: "Author: @a").isEmptyPost)
  }
}

@Suite struct KeepTests {
  @Test func decodesEveryKindAndOneThisVersionDoesntKnow() throws {
    let json = """
      [{"type": "link", "label": "The repo", "text": "github.com/a/b", "url": "https://github.com/a/b"},
       {"type": "videos", "label": "Videos", "rows": [{"name": "LLMs", "by": "Karpathy"}, {"name": "RAG", "by": ""}]},
       {"type": "recipe", "label": "Later", "text": "x"}]
      """
    let keeps = try JSONDecoder().decode([Keep].self, from: Data(json.utf8))
    #expect(keeps.map(\.copied) == ["github.com/a/b", "LLMs — Karpathy\nRAG", "x"])
    let site = Keep.Row(name: "Docs", by: "example.org/docs", url: "http://www.example.org/docs")
    #expect(Keep(type: "list", label: "Sites", rows: [site]).copied == "Docs — http://www.example.org/docs")
  }

  @Test func urduIsReadFromTheRightEvenAfterAnEnglishWord() {
    #expect(Format.isRightToLeft("Mirza Ghalib\nہزاروں خواہشیں ایسی کہ ہر خواہش پہ دم نکلے"))
    #expect(Format.isRightToLeft("AI کے بارے میں"))
    #expect(!Format.isRightToLeft("The poet میر wrote this line in Delhi"))
    #expect(!Format.isRightToLeft("अटल रहो") && !Format.isRightToLeft("123"))
  }

  @Test func aVideoIsSearchedOnYouTubeWithoutTheDotsOfACutOffTitle() {
    let url = Format.youtubeURL(Keep.Row(name: "Learn RAG & more from a Lan...", by: "freeCodeCamp.org"))
    #expect(url?.absoluteString.hasSuffix("search_query=Learn%20RAG%20%26%20more%20from%20a%20Lan%20freeCodeCamp.org") == true)
    #expect(Format.youtubeURL(Keep.Row(name: "LLMs", by: ""))?.query() == "search_query=LLMs")
    let plus = Format.youtubeURL(Keep.Row(name: "C++ in an hour", by: ""))
    #expect(plus?.absoluteString.hasSuffix("search_query=C%2B%2B%20in%20an%20hour") == true)
  }

  @Test func aRepositoryIsNamedByItsNameAndOtherLinksByTheirAddress() {
    #expect(Format.linkName("github.com/bilawalsidhu/gods-eye-view") == ("gods-eye-view", "github.com · bilawalsidhu"))
    #expect(Format.linkName("getkhaos.dev/docs") == ("getkhaos.dev/docs", nil))
    #expect(Format.linkName("github.com/a") == ("github.com/a", nil))
  }
}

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
    #expect(!Reminders.isCurrent(monday, date(2026, 12, 11, 9)))
    #expect(!Reminders.isCurrent(monday, nil))
    #expect(!Reminders.isCurrent(nil, monday))
  }
}

@Suite struct TryOnePlanTests {
  private static var calendar: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
  }()
  private let now = Date(timeIntervalSinceReferenceDate: 820_000_000)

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

@Suite struct WeekTests {
  @Test func theAlertComesAfterThePageIsWrittenAtAWakingHour() {
    func fire(_ zone: String, now: Date = Date(timeIntervalSince1970: 1_795_867_200)) -> DateComponents {
      WeekAlert.fireTime(timeZone: TimeZone(identifier: zone)!, now: now)
    }
    #expect(fire("Europe/London").weekday == 1 && fire("Europe/London").hour == 17)
    #expect(fire("America/New_York").weekday == 1 && fire("America/New_York").hour == 12)
    #expect(fire("America/Los_Angeles").weekday == 1 && fire("America/Los_Angeles").hour == 9)
    #expect(fire("Asia/Kolkata").weekday == 2 && fire("Asia/Kolkata").hour == 9)
    #expect(fire("Pacific/Auckland").weekday == 2 && fire("Pacific/Auckland").hour == 9)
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
    #expect(HomeModel.recent(brief, now: now) != nil)
    #expect(HomeModel.recent(brief, now: brief.endsAt.addingTimeInterval(8 * 86_400)) == nil)
  }
}

@Suite struct HomeTests {
  private func howto(_ id: String, savedDaysAgo days: Double) -> ItemSummary {
    ItemSummary(
      id: UUID(uuidString: id)!, url: "https://a.com/\(id)", source: "web", status: .ready, title: nil, summary: nil,
      thumbnailUrl: nil, tags: nil, error: nil, createdAt: Date(timeIntervalSince1970: 1_790_000_000 - days * 86_400),
      kind: "howto")
  }

  @Test func tryOnePrefersTodaysPickThenTheOldestHowTo() {
    let newer = howto("11111111-1111-1111-1111-111111111111", savedDaysAgo: 2)
    let oldest = howto("22222222-2222-2222-2222-222222222222", savedDaysAgo: 30)
    let picked = howto("33333333-3333-3333-3333-333333333333", savedDaysAgo: 5)
    let all = [newer, oldest, picked]
    #expect(HomeModel.pickHowTo(all, isTodaysPick: { $0 == picked.id }) == picked)
    #expect(HomeModel.pickHowTo(all, isTodaysPick: { _ in false }) == oldest)
    #expect(HomeModel.pickHowTo(all, isTodaysPick: { _ in false }, isSetAside: { $0 == oldest.id }) == picked)
    #expect(HomeModel.pickHowTo([], isTodaysPick: { _ in true }) == nil)
  }

  @Test func remindersNearestToNowComeFirst() {
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    func reminder(_ id: String, hoursFromNow hours: Double?) -> ItemSummary {
      ItemSummary(
        id: UUID(uuidString: id)!, url: "https://a.com/\(id)", source: "web", status: .ready, title: nil, summary: nil,
        thumbnailUrl: nil, tags: nil, error: nil, createdAt: .distantPast,
        remindAt: hours.map { now.addingTimeInterval($0 * 3600) })
    }
    let stale = reminder("11111111-1111-1111-1111-111111111111", hoursFromNow: -21 * 24)
    let justNow = reminder("22222222-2222-2222-2222-222222222222", hoursFromNow: -1)
    let tonight = reminder("33333333-3333-3333-3333-333333333333", hoursFromNow: 3)
    let nextWeek = reminder("44444444-4444-4444-4444-444444444444", hoursFromNow: 7 * 24)
    let unset = reminder("55555555-5555-5555-5555-555555555555", hoursFromNow: nil)
    let all = [stale, justNow, tonight, nextWeek, unset]
    #expect(HomeModel.nearest(all, now: now, limit: 3) == [justNow, tonight, nextWeek])
    #expect(HomeModel.nearest(all, now: now, limit: 10) == [justNow, tonight, nextWeek, stale])
  }
}

@Suite struct LibraryFilterTests {
  @Test func topicsWaitInTheSheetUnlessOneIsChosen() {
    let model = LibraryModel(tags: [TagCount(tag: "claude-code", count: 21), TagCount(tag: "cooking", count: 4)])
    #expect(model.options(.topics).map(\.filter) == [.tag("claude-code"), .tag("cooking")])
    #expect(model.options(.topics).map(\.label) == ["Claude code", "Cooking"])
    #expect(model.options(.topics).map(\.count) == [21, 4])
    #expect(!model.rowOptions.contains { if case .tag = $0.filter { true } else { false } })
    model.filter = .tag("cooking")
    #expect(model.rowOptions.filter { if case .tag = $0.filter { true } else { false } }.map(\.filter) == [.tag("cooking")])
    #expect(model.rowOptions.first?.count == 4)
  }

  @Test func theSheetOffersAtMostThirtyTopics() {
    let tags = (1...31).map { TagCount(tag: "tag-\($0)", count: 100 - $0) }
    #expect(LibraryModel(tags: tags).options(.topics).count == 30)
  }
}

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
