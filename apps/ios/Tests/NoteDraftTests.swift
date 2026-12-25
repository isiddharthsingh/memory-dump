import Foundation
import Testing

@testable import MemoryDump

@Suite struct NoteDraftTests {
  private let away = URLError(.cannotFindHost)

  /// Opens the editor and lets `meanwhile` happen after the phone's copy is read and before the server's answer.
  private func open(
    _ draft: NoteDraft = NoteDraft(), saved: Result<String?, any Error>, server: Result<String?, any Error>,
    meanwhile: (NoteDraft) -> Void = { _ in }
  ) async -> NoteDraft {
    await draft.load { api in
      if api === APIClient.saved { return try saved.get() }
      meanwhile(draft)
      return try server.get()
    }
    return draft
  }

  @Test func theSavedNoteShowsBeforeTheServerAnswers() async {
    var before: (text: String, canSave: Bool)?
    let draft = await open(saved: .success("mine"), server: .failure(away)) { before = ($0.text, $0.canSave) }
    #expect(before?.text == "mine")
    #expect(before?.canSave == false)
    #expect(draft.text == "mine")
    #expect(draft.canSave)
    #expect(draft.problem == nil)
  }

  @Test(arguments: ["from the iPad", nil])
  func theServersNoteReplacesOneNobodyTouched(note: String?) async {
    let draft = await open(saved: .success("mine"), server: .success(note))
    #expect(draft.text == note ?? "")
    #expect(draft.canSave)
    #expect(draft.problem == nil)
  }

  @Test(arguments: ["mine", "from the iPad", nil], ["mine, and more", ""])
  func whatWasTypedStays(server: String?, typed: String) async {
    let draft = await open(saved: .success("mine"), server: .success(server)) { $0.text = typed }
    #expect(draft.text == typed)
    #expect(draft.canSave)
    #expect(draft.problem?.contains("from the iPad") == (server == "from the iPad" ? true : nil))
  }

  @Test func whatWasTypedStaysWhenTheServerFails() async {
    let draft = await open(saved: .success("mine"), server: .failure(APIError.http(500, ""))) { $0.text += "!" }
    #expect(draft.text == "mine!")
    #expect(draft.canSave)
  }

  @Test func aNoteThatCouldNotBeLoadedCannotBeOverwritten() async {
    let draft = await open(saved: .failure(APIError.notSaved), server: .failure(away))
    #expect(draft.shown == nil)
    #expect(!draft.canSave)
    #expect(draft.problem != nil)
  }

  @Test func aSaveWithoutANoteCanGetOne() async {
    var before: String?? = .none
    let draft = await open(saved: .failure(APIError.notSaved), server: .success(nil)) { before = $0.shown }
    #expect(before == .some(nil))
    #expect(draft.shown == "")
    #expect(draft.canSave)
  }

  @Test func aSavedCopyWithoutANoteCanGetOneBeforeTheServerAnswers() async {
    var before: String?
    let draft = await open(saved: .success(nil), server: .failure(away)) {
      before = $0.shown
      $0.text = "typed"
    }
    #expect(before == "")
    #expect(draft.text == "typed")
    #expect(draft.canSave)
    #expect(draft.problem == nil)
  }

  @Test func theWarningGoesOnceBothNotesAreTheSame() async {
    let draft = await open(saved: .success("mine"), server: .success("from the iPad")) { $0.text = "typed" }
    #expect(draft.problem != nil)
    draft.text = "from the iPad"
    #expect(draft.problem == nil)
  }

  @Test func typingWhatTheServerHasIsNoConflict() async {
    let draft = await open(saved: .success("mine"), server: .success("from the iPad")) { $0.text = "from the iPad" }
    #expect(draft.problem == nil)
  }

  @Test func loadingAgainAfterAFailureShowsTheNoteWithoutTheProblem() async {
    let draft = await open(saved: .failure(APIError.notSaved), server: .failure(away))
    _ = await open(draft, saved: .failure(APIError.notSaved), server: .success("mine")) {
      #expect($0.problem == nil)
    }
    #expect(draft.text == "mine")
    #expect(draft.problem == nil)
  }

  @Test func loadingAgainKeepsWhatWasTyped() async {
    let draft = await open(saved: .success("mine"), server: .success("mine")) { $0.text = "typed" }
    _ = await open(draft, saved: .success("mine"), server: .success("mine"))
    #expect(draft.text == "typed")
  }
}
