import SwiftUI
import Testing

@testable import MemoryDump

@Suite struct SignInTests {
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
