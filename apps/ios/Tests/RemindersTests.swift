import Foundation
import Testing

@testable import MemoryDump

@Suite struct RemindersTests {
  private let away = URLError(.cannotFindHost)
  private let monday = Date(timeIntervalSince1970: 1_797_000_000)

  private func save(_ title: String, at: Date?) -> ItemSummary {
    ItemSummary(
      id: UUID(), url: "https://example.com", source: "web", status: .ready, title: title, summary: nil,
      thumbnailUrl: nil, tags: nil, error: nil, createdAt: monday, remindAt: at)
  }

  /// `saved` is the phone's list and `times` its copies of the saves, when they differ from the list.
  private func load(
    _ reminders: Reminders, saved: [ItemSummary], times: [UUID: Date?] = [:],
    server: Result<[ItemSummary], any Error>, meanwhile: () -> Void = {}
  ) async -> Bool {
    await reminders.load { api in
      if api === APIClient.saved { return saved }
      meanwhile()
      return try server.get()
    } savedTime: { id in
      times[id] ?? saved.first { $0.id == id }?.remindAt
    }
  }

  @Test func theSavedListShowsBeforeTheServerAnswers() async {
    let reminders = Reminders()
    let (old, new) = (save("Old", at: monday), save("New", at: monday + 60))
    var before: [ItemSummary] = []
    let answered = await load(reminders, saved: [old], server: .success([new, old])) { before = reminders.items }
    #expect(before == [old])
    #expect(answered)
    #expect(reminders.items == [old, new])
  }

  @Test func onlyTheServersAnswerSchedules() async {
    let reminders = Reminders()
    let old = save("Old", at: monday)
    #expect(await load(reminders, saved: [old], server: .failure(away)) == false)
    #expect(reminders.items == [old])
  }

  @Test func aReminderChangedHereSinceTheListWasSavedWaitsForTheServer() async {
    let reminders = Reminders()
    let (kept, cleared, moved) = (save("Kept", at: monday), save("Cleared", at: monday), save("Moved", at: monday))
    _ = await load(
      reminders, saved: [cleared, kept, moved], times: [cleared.id: nil, moved.id: monday + 86_400],
      server: .failure(away))
    #expect(reminders.items == [kept])
  }

  @Test func theSavedListNeverReplacesTheOneOnScreen() async {
    let reminders = Reminders()
    let (old, new) = (save("Old", at: monday), save("New", at: monday))
    _ = await load(reminders, saved: [], server: .success([new]))
    _ = await load(reminders, saved: [old], server: .failure(away))
    #expect(reminders.items == [new])
  }

  @Test func signingOutLeavesNothingOnScreen() async {
    let reminders = Reminders()
    let old = save("Old", at: monday)
    #expect(await load(reminders, saved: [old], server: .success([old])) { reminders.clear() } == false)
    #expect(reminders.items.isEmpty)

    let answered = await reminders.load { api in
      guard api === APIClient.saved else { throw URLError(.cannotFindHost) }
      return [old]
    } savedTime: { _ in
      reminders.clear()
      return monday
    }
    #expect(!answered)
    #expect(reminders.items.isEmpty)
  }
}
