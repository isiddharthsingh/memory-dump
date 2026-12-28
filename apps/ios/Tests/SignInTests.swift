import SwiftUI
import Testing

@testable import MemoryDump

@Suite struct SignInTests {
  @Test func goLeadsToTheFirstFieldStillEmpty() {
    func missing(_ creating: Bool, _ name: String, _ email: String, _ password: String) -> SignInView.Input? {
      SignInView.missing(creating: creating, name: name, email: email, password: password)
    }
    #expect(missing(false, "", "", "") == .email)
    #expect(missing(false, "", "a@b.co", "") == .password)
    #expect(missing(false, "", "a@b.co", "secret") == nil)
    #expect(missing(true, "  ", "a@b.co", "secret") == .name)
    #expect(missing(true, "Jane", "a@b.co", "secret") == nil)
  }

  @Test func shortScreensGetTheSmallLogo() {
    #expect(SignInView.isShort(667))
    #expect(SignInView.isShort(678))
    #expect(SignInView.isShort(739))
    #expect(!SignInView.isShort(740))
    #expect(!SignInView.isShort(874))
  }

  @Test(arguments: [
    (Brackets(), CGSize(width: 354, height: 246)), (Brackets(), CGSize(width: 150, height: 95)),
    (Brackets(stroke: 3.5, gap: 9, arm: 7), CGSize(width: 66, height: 36)),
  ])
  func theBracketsFillTheirBoxAndMirrorEachOther(_ brackets: Brackets, in size: CGSize) {
    let path = brackets.path(in: CGRect(origin: .zero, size: size))
    let drawn = path.boundingRect
    #expect(abs(drawn.minX) < 0.5 && abs(drawn.maxX - size.width) < 0.5)
    #expect(abs(drawn.minY) < 0.5 && abs(drawn.maxY - size.height) < 0.5)
    let half = brackets.stroke / 2
    let points = [
      CGPoint(x: half, y: size.height / 2), CGPoint(x: brackets.gap + half, y: size.height / 2),
      CGPoint(x: brackets.gap + brackets.arm, y: half), CGPoint(x: brackets.gap + brackets.arm, y: size.height - half),
    ]
    for point in points {
      #expect(path.contains(point))
      #expect(path.contains(CGPoint(x: size.width - point.x, y: point.y)))
    }
    #expect(!path.contains(CGPoint(x: size.width / 2, y: size.height / 2)))
  }

  @Test func hidingAPasswordKeepsWhatWasTyped() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let field = UITextField(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
    window.addSubview(field)
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    #expect(field.becomeFirstResponder())
    field.insertText("correct-horse")
    FormInput.show(false, in: field)
    #expect(field.isSecureTextEntry)
    field.insertText("1")
    #expect(field.text == "correct-horse1")
    FormInput.show(true, in: field)
    #expect(!field.isSecureTextEntry && field.text == "correct-horse1")
    let afterCorrect = try #require(field.position(from: field.beginningOfDocument, offset: 7))
    field.selectedTextRange = field.textRange(from: afterCorrect, to: afterCorrect)
    FormInput.show(false, in: field)
    field.insertText("ed")
    #expect(field.text == "corrected-horse1")
  }

  @Test func aTypedPasswordStopsBeingNewOnceItsFieldIsLeft() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let field = UITextField(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
    window.addSubview(field)
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    #expect(FormInput.passwordType(isNew: true, isTyped: false, in: field) == .newPassword)
    #expect(FormInput.passwordType(isNew: true, isTyped: true, in: field) == .password)
    #expect(FormInput.passwordType(isNew: false, isTyped: false, in: field) == .password)
    field.textContentType = .newPassword
    #expect(field.becomeFirstResponder())
    #expect(FormInput.passwordType(isNew: true, isTyped: true, in: field) == .newPassword)
  }

  @Test func signingInStartsAtHome() {
    let router = Router()
    router.tab = .library
    router.push(.item(UUID()))
    router.ask("What did I save?")
    router.reset()
    #expect(router.tab == .home && router.askDraft == nil)
    #expect(router.homePath.isEmpty && router.libraryPath.isEmpty && router.askPath.isEmpty)
  }
}

@Suite(.serialized) struct SignInServerTests {
  @Test func aLostProfileIsAskedForOnceMore() async throws {
    let signedIn = try await signIn(.tokens, .lost, .profile)
    #expect(signedIn.accessToken == "access" && signedIn.refreshToken == "refresh")
    #expect(try await signUp(.tokens, .lost, .profile).user.email == "a@b.co")
  }

  @Test func anAccountWhoseProfileCantLoadIsStillAnAccount() async {
    await #expect(throws: APIError.accountCreated) { try await signUp(.tokens, .lost, .lost) }
    await #expect(throws: APIError.accountCreated) { try await signUp(.tokens, .broken) }
    await #expect(throws: APIError.accountCreated) { try await signUp(.noTokens) }
    await #expect(throws: APIError.updateRequired("Update")) { try await signUp(.tokens, .tooOld) }
  }

  @Test func aSignUpThatNeverHappenedSaysWhy() async {
    await #expect(throws: URLError.self) { try await signUp(.lost) }
    await #expect(throws: APIError.http(500, "")) { try await signUp(.broken) }
  }

  @Test func aFailedSignInSaysWhy() async {
    await #expect(throws: URLError.self) { try await signIn(.tokens, .lost, .lost) }
    await #expect(throws: APIError.http(500, "")) { try await signIn(.tokens, .broken) }
    await #expect(throws: APIError.wrongCredentials) { try await signIn(.wrongPassword) }
  }

  private func signIn(_ answers: AuthServer.Answer...) async throws -> Session {
    AuthServer.start(answers)
    defer { expect("/auth/signin", answers.count) }
    return try await AuthAPI.signIn(email: "a@b.co", password: "correct-horse", over: AuthServer.connection)
  }

  private func signUp(_ answers: AuthServer.Answer...) async throws -> Session {
    AuthServer.start(answers)
    defer { expect("/auth/signup", answers.count) }
    return try await AuthAPI.signUp(
      email: "a@b.co", password: "correct-horse", name: "Jane", phone: nil, over: AuthServer.connection)
  }

  private func expect(_ path: String, _ count: Int) {
    #expect(AuthServer.asked == ["POST \(path)"] + Array(repeating: "GET /v1/auth/me", count: count - 1))
  }
}

private nonisolated final class AuthServer: URLProtocol {
  enum Answer {
    case tokens, noTokens, profile, wrongPassword, tooOld, broken, lost

    var body: (status: Int, json: String)? {
      switch self {
      case .tokens, .noTokens: (200, #"{"status": "OK"}"#)
      case .profile:
        (
          200,
          #"{"id": "6f1c1b0e-6b8e-4c33-9f55-5a1b2c3d4e5f", "email": "a@b.co", "display_name": null, "created_at": "2026-10-28T19:54:13.728123Z"}"#
        )
      case .wrongPassword: (200, #"{"status": "WRONG_CREDENTIALS_ERROR"}"#)
      case .tooOld: (426, #"{"detail": "Update"}"#)
      case .broken: (500, "")
      case .lost: nil
      }
    }
  }

  private nonisolated(unsafe) static var answers: [Answer] = []
  private(set) nonisolated(unsafe) static var asked: [String] = []

  static func start(_ answers: [Answer]) {
    self.answers = answers
    asked = []
  }

  static let connection: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AuthServer.self]
    return URLSession(configuration: config)
  }()

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    Self.asked.append("\(request.httpMethod ?? "") \(request.url!.path())")
    let answer = Self.answers.isEmpty ? .lost : Self.answers.removeFirst()
    guard let (status, json) = answer.body else {
      client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
      return
    }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: status, httpVersion: nil,
      headerFields: answer == .noTokens ? nil : ["st-access-token": "access", "st-refresh-token": "refresh"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(json.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
