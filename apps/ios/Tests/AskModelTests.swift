import Foundation
import Testing

@testable import MemoryDump

private final class FakeServer {
  var user: UUID? = UUID()
  var chats: [UUID: Chat] = [:]
  var puts: [Chat] = []
  var gets: [UUID] = []
  var deletes: [UUID] = []
  var isDown = false
  var askFailure: Error?
  var failures: [Error] = []
  var listFailures: [Error] = []
  var duringSave: (() -> Void)?
  var isSilent = false
  var savesWait = false
  var savedList: [ChatSummary]? = []
  var lists = 0
  var checksVersions = false
  var wiki: [TopicPageSummary] = []
  var savedWiki: [TopicPageSummary]?
  let saves = SavedResponses(
    root: FileManager.default.temporaryDirectory.appending(path: "saved-\(UUID().uuidString)"))

  private var unreachable: Error { URLError(.notConnectedToInternet) }

  private func reached() async throws {
    while isSilent { try? await Task.sleep(for: .milliseconds(1)) }
    if isDown { throw unreachable }
  }

  func summary(_ chat: Chat) -> ChatSummary {
    ChatSummary(
      id: chat.id, questions: chat.turns.map(\.question), createdAt: chat.createdAt, updatedAt: chat.updatedAt,
      version: chat.version ?? 0)
  }

  func has(_ chat: Chat, version: Int, copyOnPhone: Bool = true) {
    var saved = chat
    saved.version = version
    chats[chat.id] = saved
    if copyOnPhone, let user { saves.keep(saved, as: summary(saved), user: user) }
  }

  var backend: AskBackend {
    AskBackend(
      user: { self.user },
      ask: { _, _, _ in
        AsyncThrowingStream { continuation in
          if self.isDown {
            continuation.finish(throwing: self.unreachable)
          } else if let failure = self.askFailure {
            continuation.finish(throwing: failure)
          } else {
            continuation.yield(.token("An answer"))
            continuation.yield(.done([]))
            continuation.finish()
          }
        }
      },
      chats: {
        self.lists += 1
        try await self.reached()
        if !self.listFailures.isEmpty { throw self.listFailures.removeFirst() }
        return self.chats.values.map(self.summary).sorted { $0.updatedAt > $1.updatedAt }
      },
      chat: { id in
        self.gets.append(id)
        let found = self.chats[id]
        try await self.reached()
        guard let chat = found else { throw APIError.http(404, "Chat not found") }
        return chat
      },
      saveChat: { chat in
        self.puts.append(chat)
        let user = self.user
        self.duringSave?()
        self.duringSave = nil
        while self.savesWait { try? await Task.sleep(for: .milliseconds(1)) }
        if self.isDown { throw self.unreachable }
        if !self.failures.isEmpty { throw self.failures.removeFirst() }
        if self.checksVersions, let has = self.chats[chat.id], (has.version ?? 0) != (chat.version ?? 0) {
          throw APIError.http(409, "Chat changed on another device")
        }
        var saved = chat
        saved.version = (self.chats[chat.id]?.version ?? 0) + 1
        self.chats[chat.id] = saved
        if let user, self.user == user { self.saves.keep(saved, as: self.summary(saved), user: user) }
        return self.summary(saved)
      },
      deleteChat: { id in
        self.deletes.append(id)
        if self.isDown { throw self.unreachable }
        guard self.chats.removeValue(forKey: id) != nil else { throw APIError.http(404, "Chat not found") }
      },
      savedChats: { self.savedList },
      savedChat: { id in
        guard let user = self.user else { return nil }
        return self.saves.read("/chats/\(id.lower)", user: user)
          .flatMap { try? JSONDecoder.api.decode(Chat.self, from: $0) }
      },
      tags: {
        try await self.reached()
        return []
      },
      wiki: {
        try await self.reached()
        return self.wiki
      },
      savedTags: { nil },
      savedWiki: { self.savedWiki },
      saves: saves)
  }
}

@Suite struct AskModelTests {
  private let server = FakeServer()

  private func chat(_ questions: [String] = ["What did I save?"], version: Int? = nil) -> Chat {
    Chat(
      id: UUID(), turns: questions.map { ChatTurn(id: UUID(), question: $0, answer: "An essay", status: .done) },
      createdAt: .now, updatedAt: .now, version: version)
  }

  private func held(_ chats: Chat...) throws {
    server.saves.keepUnsaved(Dictionary(uniqueKeysWithValues: chats.map { ($0.id, $0) }), user: try #require(server.user))
  }

  private func heldNow() throws -> [UUID: Chat] {
    server.saves.unsavedChats(user: try #require(server.user))
  }

  private func settled(_ model: AskModel, puts: Int = 0) async {
    for _ in 0..<2000 where server.puts.count < puts || model.isStreaming {
      try? await Task.sleep(for: .milliseconds(1))
    }
    for _ in 0..<3 { try? await model.open(UUID()) }
    server.gets.removeAll { server.chats[$0] == nil }
  }

  private func until(_ there: () -> Bool) async {
    for _ in 0..<1000 where !there() { try? await Task.sleep(for: .milliseconds(1)) }
  }

  private func tap(_ model: AskModel, _ id: UUID) async {
    Task { try? await model.open(id) }
    await until { model.chatId == id }
  }

  @Test func heldChatsAreListedAndOpenWithNoServer() async throws {
    let a = chat(["Why?", "And then?"])
    try held(a)
    server.isDown = true
    let model = AskModel(backend: server.backend)

    await model.loadHistory()
    #expect(model.history?.map(\.id) == [a.id])
    try await model.open(a.id)
    #expect(model.turns.map(\.question) == ["Why?", "And then?"])
    #expect(server.gets.isEmpty)
    #expect(try heldNow().keys.contains(a.id))
  }

  @Test func heldChatsAreListedWithNoListSaved() async throws {
    let a = chat()
    try held(a)
    server.savedList = nil
    server.isDown = true
    let model = AskModel(backend: server.backend)

    await model.loadHistory()
    #expect(model.history?.map(\.id) == [a.id])
    #expect(model.historyError == nil)
  }

  @Test func aChatWhoseSaveFailsWhileHistoryLoadsIsListedWithNoListSaved() async throws {
    server.savedList = nil
    server.isDown = true
    server.savesWait = true
    let model = AskModel(backend: server.backend)
    model.submit("Asked with no network")
    await until { server.puts.count == 1 }

    let loading = Task { await model.loadHistory() }
    try? await Task.sleep(for: .milliseconds(20))
    #expect(model.history == nil)
    server.savesWait = false
    await loading.value
    #expect(model.history?.map(\.id) == [try #require(model.chatId)])
    #expect(model.historyError == nil)
  }

  @Test func aHeldChatIsSentOnceHoweverOftenItIsAsked() async throws {
    let a = chat()
    try held(a)
    let model = AskModel(backend: server.backend)

    for _ in 0..<3 { model.sendUnsaved() }
    await settled(model, puts: 1)
    #expect(server.puts.map(\.id) == [a.id])
    #expect(server.chats[a.id] != nil)
    #expect(try heldNow().isEmpty)
  }

  @Test func aHeldChatThatStillFailsIsTriedOncePerTurn() async throws {
    let a = chat()
    try held(a)
    server.isDown = true
    let model = AskModel(backend: server.backend)

    for _ in 0..<3 { model.sendUnsaved() }
    await settled(model, puts: 1)
    #expect(server.puts.count == 1)
    #expect(try heldNow().keys.contains(a.id))
    model.sendUnsaved()
    await settled(model, puts: 2)
    #expect(server.puts.count == 2)
  }

  @Test func aHeldChatIsSentWithItsLatestTurns() async throws {
    let a = chat(["First?"])
    try held(a)
    let model = AskModel(backend: server.backend)
    try await model.open(a.id)

    server.failures = [URLError(.timedOut)]
    model.submit("Second?")
    model.sendUnsaved()
    await settled(model, puts: 3)
    #expect(server.puts.prefix(2).map(\.turns.count) == [2, 2])
    #expect(server.chats[a.id]?.turns.map(\.question) == ["First?", "Second?"])
    #expect(server.chats[a.id]?.turns.last?.answer == "An answer")
    #expect(try heldNow().isEmpty)
  }

  private func failedTitle(asking scope: AskScope?) async -> String? {
    server.askFailure = APIError.http(404, "Item not found")
    let model = AskModel(backend: server.backend)
    model.scope = scope
    model.submit("What did it say?")
    await until { model.chat?.turns.last?.isStreaming == false }
    guard case .failed(let title, _)? = model.chat?.turns.last?.status else { return nil }
    return title
  }

  @Test func aQuestionAboutADeletedSaveSaysItIsGone() async {
    let title = await failedTitle(asking: .item(id: UUID(), title: "A deleted save"))
    #expect(title == "It’s no longer in your library")
  }

  @Test func aQuestionAboutTheWholeLibraryDoesNotBlameADeletedSave() async {
    let title = await failedTitle(asking: nil)
    #expect(title != nil)
    #expect(title != "It’s no longer in your library")
  }

  @Test func aSaveThatGoesThroughSendsTheHeldChats() async throws {
    let earlier = chat(["Asked with no network"])
    try held(earlier)
    let model = AskModel(backend: server.backend)

    model.submit("Asked once it was back")
    await settled(model, puts: 3)
    #expect(server.chats[earlier.id]?.turns.map(\.question) == ["Asked with no network"])
    #expect(try heldNow().isEmpty)
  }

  @Test func theHeldChatsStayOutOfAnotherAccount() async throws {
    let (x, y) = (chat(["X?"]), chat(["Y?"]))
    try held(x, y)
    let other = UUID()
    let model = AskModel(backend: server.backend)

    server.duringSave = { self.server.user = other }
    model.sendUnsaved()
    await settled(model, puts: 1)
    #expect(server.puts.count == 1)
    #expect(server.saves.unsavedChats(user: other).isEmpty)
  }

  @Test func aChatTheServerNeverTookIsDeletedWithoutIt() async throws {
    let (never, once) = (chat(["Never sent"]), chat(["Sent once"], version: 2))
    try held(never, once)
    server.isDown = true
    let model = AskModel(backend: server.backend)

    await model.delete(never.id)
    #expect(try Set(heldNow().keys) == [once.id])
    await model.delete(once.id)
    #expect(try Set(heldNow().keys) == [once.id])
    #expect(server.deletes == [never.id, once.id])
  }

  @Test func opensTheCopyAtTheVersionTheServerLists() async throws {
    let a = chat()
    server.has(a, version: 4)
    let model = AskModel(backend: server.backend)

    await model.loadHistory()
    try await model.open(a.id)
    #expect(model.chatId == a.id)
    #expect(model.chat?.version == 4)
    #expect(server.gets.isEmpty)
  }

  @Test func fetchesAChatAnotherDeviceSaved() async throws {
    var a = chat()
    server.has(a, version: 4)
    a.turns.append(ChatTurn(id: UUID(), question: "From the other phone?", answer: "Yes", status: .done))
    server.has(a, version: 5, copyOnPhone: false)
    let model = AskModel(backend: server.backend)

    await model.loadHistory()
    try await model.open(a.id)
    await settled(model)
    #expect(server.gets == [a.id])
    #expect(model.turns.count == 2)
  }

  @Test func fetchesUntilTheServerHasListedTheChats() async throws {
    let a = chat()
    server.has(a, version: 4)
    let model = AskModel(backend: server.backend)

    try await model.open(a.id)
    await settled(model)
    #expect(server.gets == [a.id])

    await model.loadHistory()
    model.newChat()
    server.listFailures = [URLError(.timedOut)]
    await model.loadHistory()
    try await model.open(a.id)
    await settled(model)
    #expect(server.gets == [a.id, a.id])
  }

  @Test func aSavedCopyOpensWhileTheServerIsSilent() async throws {
    let a = chat()
    server.has(a, version: 4)
    server.isSilent = true
    let model = AskModel(backend: server.backend)

    await tap(model, a.id)
    #expect(model.chatId == a.id)
    await until { server.gets == [a.id] }
    #expect(server.gets == [a.id])

    server.isSilent = false
    await settled(model)
  }

  @Test func aChatWhoseSaveIsOnItsWayReopensWithItsLastQuestion() async throws {
    let (a, b) = (chat(["First?"]), chat(["Other?"]))
    server.has(a, version: 1)
    server.has(b, version: 1)
    let model = AskModel(backend: server.backend)
    try await model.open(a.id)
    await settled(model)

    server.savesWait = true
    model.submit("Second?")
    await until { !model.isStreaming }
    await tap(model, b.id)
    #expect(model.chatId == b.id)
    await tap(model, a.id)
    #expect(model.chatId == a.id)
    #expect(model.turns.map(\.question) == ["First?", "Second?"])
    #expect(model.turns.last?.answer == "An answer")

    server.savesWait = false
    await settled(model, puts: 2)
    #expect(server.chats[a.id]?.turns.map(\.question) == ["First?", "Second?"])
  }

  @Test func aLateAnswerKeepsTheQuestionAskedSinceOverTheServersTurns() async throws {
    var a = chat(["Old?"])
    server.has(a, version: 4)
    a.turns.append(ChatTurn(id: UUID(), question: "From the other phone?", answer: "Yes", status: .done))
    server.has(a, version: 5, copyOnPhone: false)
    server.checksVersions = true
    server.isSilent = true
    server.savesWait = true
    let model = AskModel(backend: server.backend)

    await tap(model, a.id)
    model.submit("Mine?")
    await until { !model.isStreaming }
    server.isSilent = false
    await until { server.puts.count == 1 }
    #expect(server.gets == [a.id])
    #expect(model.turns.map(\.question) == ["Old?", "From the other phone?", "Mine?"])

    server.savesWait = false
    await settled(model, puts: 4)
    #expect(model.turns.map(\.question) == ["Old?", "From the other phone?", "Mine?"])
    #expect(server.chats[a.id]?.turns.map(\.question) == ["Old?", "From the other phone?", "Mine?"])
  }

  @Test func aQuestionAskedBeforeTheServerAnswersKeepsAnotherPhonesAnswer() async throws {
    let old = ChatTurn(id: UUID(), question: "Old?", status: .failed(title: "No answer", detail: ""))
    var a = Chat(id: UUID(), turns: [old], createdAt: .now, updatedAt: .now)
    server.has(a, version: 4)
    a.turns[0].answer = "Answered on the other phone"
    a.turns[0].status = .done
    server.has(a, version: 5, copyOnPhone: false)
    server.checksVersions = true
    server.isSilent = true
    let model = AskModel(backend: server.backend)

    await tap(model, a.id)
    model.submit("Mine?")
    await until { !model.isStreaming }
    server.isSilent = false
    await settled(model, puts: 4)
    #expect(model.turns.map(\.answer) == ["Answered on the other phone", "An answer"])
    #expect(server.chats[a.id]?.turns.map(\.answer) == ["Answered on the other phone", "An answer"])
  }

  @Test func aQuestionAskedInAChatThenLeftKeepsAnotherPhonesAnswer() async throws {
    let old = ChatTurn(id: UUID(), question: "Old?", status: .failed(title: "No answer", detail: ""))
    var a = Chat(id: UUID(), turns: [old], createdAt: .now, updatedAt: .now)
    server.has(a, version: 4)
    a.turns[0].answer = "Answered on the other phone"
    a.turns[0].status = .done
    server.has(a, version: 5, copyOnPhone: false)
    server.checksVersions = true
    server.isSilent = true
    let model = AskModel(backend: server.backend)

    await tap(model, a.id)
    model.submit("Mine?")
    await until { !model.isStreaming }
    model.newChat()
    server.isSilent = false
    await settled(model, puts: 4)
    #expect(server.chats[a.id]?.turns.map(\.answer) == ["Answered on the other phone", "An answer"])
  }

  @Test func anAnswerForAnEarlierOpeningIsDropped() async throws {
    var a = chat(["First?"])
    server.has(a, version: 4)
    a.turns.append(ChatTurn(id: UUID(), question: "Second?", answer: "Yes", status: .done))
    server.has(a, version: 5, copyOnPhone: false)
    server.isSilent = true
    let model = AskModel(backend: server.backend)
    await tap(model, a.id)
    await until { server.gets == [a.id] }

    a.turns.append(ChatTurn(id: UUID(), question: "Third?", answer: "Yes", status: .done))
    server.has(a, version: 6)
    model.newChat()
    await tap(model, a.id)
    #expect(model.turns.count == 3)

    server.isSilent = false
    await settled(model)
    #expect(model.turns.count == 3)
    #expect(server.gets == [a.id, a.id])
  }

  @Test func aChatDeletedOnAnotherDeviceClosesAndSaysSo() async throws {
    let a = chat()
    server.has(a, version: 4)
    server.chats[a.id] = nil
    server.savedList = [server.summary(a)]
    server.listFailures = [URLError(.timedOut)]
    let model = AskModel(backend: server.backend)
    await model.loadHistory()
    #expect(model.history?.map(\.id) == [a.id])

    try? await model.open(a.id)
    await settled(model)
    #expect(model.chatId == nil)
    #expect(model.notice == "This chat was deleted on another device.")
    #expect(model.history?.isEmpty == true)
    #expect(server.lists == 2)
    #expect(await server.backend.savedChat(a.id) == nil)
  }

  @Test func aChatDeletedOnAnotherDeviceStaysOnceItIsAskedSomething() async throws {
    let a = chat(["Old?"])
    server.has(a, version: 4)
    server.chats[a.id] = nil
    server.isSilent = true
    let model = AskModel(backend: server.backend)

    await tap(model, a.id)
    model.submit("Mine?")
    await until { !model.isStreaming }
    server.isSilent = false
    await settled(model, puts: 2)
    #expect(model.turns.map(\.question) == ["Old?", "Mine?"])
    #expect(model.notice == nil)
    #expect(server.chats[a.id]?.turns.map(\.question) == ["Old?", "Mine?"])
  }

  @Test func suggestionsComeFromThePhoneWhileTheServerIsSilent() async {
    server.savedWiki = [
      TopicPageSummary(
        id: UUID(), slug: "sourdough", title: "Sourdough", backlinks: nil, sourceItemIds: nil, version: 1,
        updatedAt: .now)
    ]
    server.isSilent = true
    let model = AskModel(backend: server.backend)

    let loading = Task { await model.loadSuggestions() }
    await until { model.suggestions.count > 1 }
    #expect(model.suggestions.first == "What do I know about Sourdough?")

    server.isDown = true
    server.isSilent = false
    await loading.value
    #expect(model.suggestions.first == "What do I know about Sourdough?")
  }
}
