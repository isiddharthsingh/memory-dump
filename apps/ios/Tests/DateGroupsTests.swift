import Foundation
import Testing

@testable import MemoryDump

@Suite struct DateGroupsTests {
  private struct Save: Equatable {
    let id: Int
    let at: Date
  }

  private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!

  private func daysAgo(_ days: Int, at hour: Int = 9) -> Date {
    let day = Calendar.current.date(byAdding: .day, value: -days, to: now)!
    return Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: day)!
  }

  private func groups(_ dates: [Date]) -> [(title: String, values: [Save])] {
    LibraryModel.grouped(dates.enumerated().map { Save(id: $0.offset, at: $0.element) }, by: \.at, now: now)
  }

  @Test func savesAreGroupedByAgeNewestFirst() {
    let november = daysAgo(17).formatted(.dateTime.month(.wide).year())
    let lastYear = daysAgo(400).formatted(.dateTime.month(.wide).year())
    let made = groups([0, 0, 1, 2, 6, 7, 16, 17, 40, 400].map { daysAgo($0) })
    #expect(made.map(\.title) == ["Today", "Yesterday", "This week", "This month", november, lastYear])
    #expect(made.map { $0.values.map(\.id) } == [[0, 1], [2], [3, 4], [5, 6], [7, 8], [9]])
  }

  @Test func midnightStartsANewDay() {
    let midnight = Calendar.current.startOfDay(for: now)
    let made = groups([midnight.addingTimeInterval(1), midnight, midnight.addingTimeInterval(-0.001), midnight.addingTimeInterval(-1)])
    #expect(made.map(\.title) == ["Today", "Yesterday"])
    #expect(made.map { $0.values.map(\.id) } == [[0, 1], [2, 3]])
  }

  @Test func everySaveIsUnderItsOwnLabelInAnyOrder() {
    let newestFirst = (0..<900).map { now.addingTimeInterval(Double($0) * -40_000 + 200_000) }
    let sameTime = newestFirst.flatMap { [$0, $0] }
    for dates in [newestFirst, sameTime, newestFirst.reversed(), newestFirst.filter { $0 < now } + newestFirst, []] {
      let labels = dates.map { LibraryModel.sectionLabel($0, now: now) }
      let made = groups(dates)
      #expect(made.map(\.title) == labels.reduce(into: []) { if !$0.contains($1) { $0.append($1) } })
      for group in made { #expect(group.values.map(\.id) == dates.indices.filter { labels[$0] == group.title }) }
    }
  }
}
