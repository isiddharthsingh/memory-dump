import Foundation
import Testing

@testable import MemoryDump

@Suite struct PlaceLocatorTests {
  private let foundAt = 1_764_000_000.123456

  private func read(_ json: String) throws -> [String: PlaceLocator.Located] {
    try JSONDecoder().decode([String: PlaceLocator.Located].self, from: Data(json.utf8))
  }

  @Test func readsAFoundPlaceAndAnUnknownOneWithTheirTime() throws {
    let known = try read(#"{"a":[1.5,2.5,\#(foundAt)],"b":[\#(foundAt)]}"#)
    let at = Date(timeIntervalSince1970: foundAt)
    #expect(known["a"] == PlaceLocator.Located(spot: .init(latitude: 1.5, longitude: 2.5), at: at))
    #expect(known["b"] == PlaceLocator.Located(spot: nil, at: at))
  }

  @Test func aPlaceAnOlderBuildKeptWithoutItsTimeHasExpiredAndTheOthersStay() throws {
    let known = try read(#"{"old":[1.5,2.5],"a":[1.5,2.5,\#(foundAt)]}"#)
    let old = try #require(known["old"])
    #expect(Date.now.timeIntervalSince(old.at) > PlaceLocator.keep)
    #expect(known["a"]?.at == Date(timeIntervalSince1970: foundAt))
  }

  @Test func writesTheArraysEarlierBuildsRead() throws {
    let known = try read(#"{"a":[1.5,2.5,\#(foundAt)],"b":[\#(foundAt)]}"#)
    let written = try JSONDecoder().decode([String: [Double]].self, from: JSONEncoder().encode(known))
    #expect(written == ["a": [1.5, 2.5, foundAt], "b": [foundAt]])
  }
}
