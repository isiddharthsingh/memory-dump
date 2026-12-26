import Foundation
import Testing

@testable import MemoryDump

@Suite struct RemindersTests {
  /// With no server at all, APIClient.shared answers with the phone's list instead of failing.
  private let serverError = APIError.http(500, "")
  private let monday = Date(timeIntervalSince1970: 1_797_000_000)

  private func save(_ title: String, at: Date?) -> ItemSummary {
    ItemSummary(
      id: UUID(), url: "https://example.com", source: "web", status: .ready, title: title, summary: nil,
      thumbnailUrl: nil, tags: nil, error: nil, createdAt: monday, remindAt: at)
  }

  /// `saved` is the phone's list and `times` its copies of the saves, when they differ from the list.
  private func load(
    _ reminders: Reminders, saved: [ItemSummary], times: [UUID: Date?] = [:],
    server: Result<[ItemSummary], any Error>, meanwhile: () async -> Void = {}
  ) async -> Bool {
    await reminders.load { api in
      if api === APIClient.saved { return saved }
      await meanwhile()
      return try server.get()
    } savedTime: { id in
      times[id] ?? saved.first { $0.id == id }?.remindAt
    }
  }

  @Test func theSavedListShowsBeforeTheServerAnswers() async {
    let reminders = Reminders()
    let (old, later, new) = (save("Old", at: monday), save("Later", at: monday + 120), save("New", at: monday + 60))
    var before: [ItemSummary] = []
    let answered = await load(reminders, saved: [later, old], server: .success([new, later, old])) {
      before = reminders.items
    }
    #expect(before == [old, later])
    #expect(answered)
    #expect(reminders.items == [old, new, later])
  }

  @Test func aServerErrorLeavesTheSavedListUp() async {
    let reminders = Reminders()
    let old = save("Old", at: monday)
    #expect(await load(reminders, saved: [old], server: .failure(serverError)) == false)
    #expect(reminders.items == [old])
  }

  @Test func aTappedReminderIsCheckedOnlyAgainstTheServersAnswer() async {
    let reminders = Reminders()
    let old = save("Old", at: monday)
    _ = await load(reminders, saved: [old], server: .failure(serverError))
    #expect(reminders.time(of: old.id) == nil)
    _ = await load(reminders, saved: [old], server: .success([old]))
    #expect(reminders.time(of: old.id) == monday)
    _ = await load(reminders, saved: [old], server: .failure(serverError))
    #expect(reminders.time(of: old.id) == monday)
  }

  @Test func theSavedListIsCheckedAgainUntilTheServerAnswers() async {
    let reminders = Reminders()
    let (kept, cleared) = (save("Kept", at: monday), save("Cleared", at: monday))
    _ = await load(reminders, saved: [kept, cleared], server: .failure(serverError))
    #expect(reminders.items == [kept, cleared])
    _ = await load(reminders, saved: [kept, cleared], times: [cleared.id: nil], server: .failure(serverError))
    #expect(reminders.items == [kept])
  }

  @Test func aSaveDeletedWhileWaitingStaysGone() async {
    let reminders = Reminders()
    let (kept, deleted) = (save("Kept", at: monday), save("Deleted", at: monday))
    let server: Result<[ItemSummary], any Error> = .success([kept, deleted])
    _ = await load(reminders, saved: [kept, deleted], server: server) { await reminders.forget(deleted.id) }
    #expect(reminders.items == [kept])
  }

  @Test func aReminderChangedHereSinceTheListWasSavedWaitsForTheServer() async {
    let reminders = Reminders()
    let (kept, cleared, moved) = (save("Kept", at: monday), save("Cleared", at: monday), save("Moved", at: monday))
    _ = await load(
      reminders, saved: [cleared, kept, moved], times: [cleared.id: nil, moved.id: monday + 86_400],
      server: .failure(serverError))
    #expect(reminders.items == [kept])
  }

  @Test func theSavedListNeverReplacesTheOneOnScreen() async {
    let reminders = Reminders()
    let (old, new) = (save("Old", at: monday), save("New", at: monday))
    _ = await load(reminders, saved: [], server: .success([new]))
    _ = await load(reminders, saved: [old], server: .failure(serverError))
    #expect(reminders.items == [new])
  }

  @Test func signingOutLeavesNothingOnScreen() async {
    let reminders = Reminders()
    let old = save("Old", at: monday)
    #expect(await load(reminders, saved: [old], server: .success([old])) { reminders.clear() } == false)
    #expect(reminders.items.isEmpty)

    let answered = await reminders.load { api in
      guard api === APIClient.saved else { throw serverError }
      return [old]
    } savedTime: { _ in
      reminders.clear()
      return monday
    }
    #expect(!answered)
    #expect(reminders.items.isEmpty)
  }
}
