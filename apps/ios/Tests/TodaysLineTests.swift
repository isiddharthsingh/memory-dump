import Foundation
import Testing

@testable import MemoryDump

@Suite struct TodaysLineTests {
  private let newYork = TimeZone(identifier: "America/New_York")!
  private let english = Locale(identifier: "en_US")

  private var calendar: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = newYork
    return c
  }

  private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
  }

  private func line(postedBy: String?, saidBy: String?) -> TodaysLine {
    let saved = calendar.date(from: DateComponents(year: 2026, month: 11, day: 14, hour: 12))!
    let item = ItemSummary(
      id: UUID(), url: "https://www.instagram.com/p/x/", source: "instagram", status: .ready, title: nil,
      summary: nil, thumbnailUrl: nil, tags: nil, error: nil, createdAt: saved)
    return TodaysLine(
      itemId: item.id, day: "2026-12-14", text: "Keep going.", meaning: nil, saidBy: saidBy,
      postedBy: postedBy, language: "en", item: item)
  }

  @Test func theDayTurnsAtFiveInTheMorningNotMidnight() {
    #expect(HomeModel.lineDay(at(14, 13), timeZone: newYork) == "2026-12-14")
    #expect(HomeModel.lineDay(at(15, 2, 30), timeZone: newYork) == "2026-12-14")
    #expect(HomeModel.lineDay(at(15, 4, 59), timeZone: newYork) == "2026-12-14")
    #expect(HomeModel.lineDay(at(15, 5), timeZone: newYork) == "2026-12-15")
    #expect(HomeModel.lineDay(at(1, 3), timeZone: newYork) == "2026-11-30")
  }

  @Test func theDayTurnsTheSameOnAPhoneSetToAnotherCalendar() {
    var buddhist = Calendar(identifier: .buddhist)
    buddhist.timeZone = newYork
    #expect(buddhist.component(.year, from: at(14, 13)) != 2026)
    #expect(HomeModel.lineDay(at(14, 13), timeZone: newYork) == "2026-12-14")
  }

  @Test func theNextTurnIsTheComingFiveInTheMorning() {
    #expect(HomeModel.nextTurn(after: at(14, 13), timeZone: newYork) == at(15, 5))
    #expect(HomeModel.nextTurn(after: at(15, 2), timeZone: newYork) == at(15, 5))
    #expect(HomeModel.nextTurn(after: at(15, 5), timeZone: newYork) == at(16, 5))
  }

  @Test func theCreditSaysWhoPostedItAndWhoTheyQuote() {
    #expect(
      TodaysLineCard.credit(line(postedBy: "saikiransigdel", saidBy: "Krishna"), locale: english, timeZone: newYork)
        == "@saikiransigdel, quoting Krishna · saved Nov 14")
    #expect(TodaysLineCard.credit(line(postedBy: "rajshamani", saidBy: "Raj Shamani"), locale: english, timeZone: newYork) == "@rajshamani · saved Nov 14")
    #expect(TodaysLineCard.credit(line(postedBy: nil, saidBy: "Seneca"), locale: english, timeZone: newYork) == "Seneca · saved Nov 14")
    #expect(TodaysLineCard.credit(line(postedBy: nil, saidBy: nil), locale: english, timeZone: newYork) == "instagram.com · saved Nov 14")
  }

  @Test func hindiIsSetInTheDevanagariFace() {
    #expect(TodaysLineCard.isDevanagari("हर युग में लड़ना पड़ता है"))
    #expect(!TodaysLineCard.isDevanagari("Bas lage raho, jo hoga bahut acha hoga"))
    #expect(!TodaysLineCard.isDevanagari("ussi ko Muqaddar samajh liya"))
  }

  @Test func readsTheServersLine() throws {
    let json = """
      {"item_id": "5ddaffeb-4517-4c35-86d1-a60fd2665b08", "day": "2026-12-14",
       "text": "हर युग में लड़ना पड़ता है,\\nख़ुद को ख़ुद गढ़ना पड़ता है",
       "meaning": "In every age you have to fight.", "said_by": "Arjun Sisodia",
       "posted_by": "ankit_tripathi._", "language": "hi",
       "item": {"id": "5ddaffeb-4517-4c35-86d1-a60fd2665b08", "url": "https://www.instagram.com/p/x/",
                "source": "instagram", "status": "ready", "title": "A kavita", "summary": null,
                "thumbnail_url": null, "tags": null, "created_at": "2026-12-05T19:51:22Z"}}
      """
    let line = try JSONDecoder.api.decode(TodaysLine.self, from: Data(json.utf8))
    #expect(line.day == "2026-12-14")
    #expect(line.text.split(separator: "\n").count == 2)
    #expect(line.saidBy == "Arjun Sisodia")
    #expect(line.postedBy == "ankit_tripathi._")
    #expect(line.item.id == line.itemId)
  }
}
