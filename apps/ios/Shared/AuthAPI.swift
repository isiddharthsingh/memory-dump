import Foundation

enum AuthAPI {
  static func signIn(email: String, password: String, over connection: URLSession = APIClient.session)
    async throws -> Session
  {
    let accepted = try await send("/auth/signin", [("email", email), ("password", password)], over: connection)
    return try await open(accepted, over: connection)
  }

  static func signUp(
    email: String, password: String, name: String, phone: String?, over connection: URLSession = APIClient.session
  ) async throws -> Session {
    var fields = [("email", email), ("password", password), ("name", name)]
    if let phone { fields.append(("phone", phone)) }
    let accepted = try await send("/auth/signup", fields, over: connection)
    do {
      return try await open(accepted, over: connection)
    } catch {
      // The account exists by now, so signing up again would only say it's taken.
      if case .updateRequired? = error as? APIError { throw error }
      throw APIError.accountCreated
    }
  }

  static func refresh(session: Session) async throws -> Session {
    var req = try APIClient.shared.request(
      "/auth/session/refresh", method: "POST", token: session.refreshToken)
    req.setValue("header", forHTTPHeaderField: "st-auth-mode")
    let (data, resp) = try await APIClient.session.data(for: req)
    let http = resp as? HTTPURLResponse
    guard let http, http.statusCode == 200, let tokens = Tokens(http) else {
      throw APIError(status: http?.statusCode ?? 0, body: data, response: http)
    }
    return Session(accessToken: tokens.access, refreshToken: tokens.refresh, user: session.user)
  }

  private struct Tokens {
    let access: String
    let refresh: String

    init?(_ response: HTTPURLResponse) {
      guard let access = response.value(forHTTPHeaderField: "st-access-token"), !access.isEmpty,
        let refresh = response.value(forHTTPHeaderField: "st-refresh-token"), !refresh.isEmpty
      else { return nil }
      self.access = access
      self.refresh = refresh
    }
  }

  private struct Form: Encodable {
    struct Field: Encodable {
      let id: String
      let value: String
    }
    let formFields: [Field]
  }

  private static func send(_ path: String, _ fields: [(String, String)], over connection: URLSession)
    async throws -> HTTPURLResponse
  {
    let form = Form(formFields: fields.map { .init(id: $0, value: $1) })
    var req = try APIClient.shared.request(path, method: "POST", body: form, token: nil)
    req.setValue("header", forHTTPHeaderField: "st-auth-mode")
    let (data, resp) = try await connection.data(for: req)
    let http = resp as? HTTPURLResponse
    guard let http, http.statusCode == 200 else {
      throw APIError(status: http?.statusCode ?? 0, body: data, response: http)
    }
    if let problem = try JSONDecoder().decode(AuthResult.self, from: data).problem {
      throw problem
    }
    return http
  }

  private static func open(_ accepted: HTTPURLResponse, over connection: URLSession) async throws -> Session {
    guard let tokens = Tokens(accepted) else { throw APIError.auth("Couldn’t sign you in. Try again.") }
    let user: User
    do {
      user = try await profile(tokens, over: connection)
    } catch where error.isUnreachable {
      user = try await profile(tokens, over: connection)
    }
    return Session(accessToken: tokens.access, refreshToken: tokens.refresh, user: user)
  }

  private static func profile(_ tokens: Tokens, over connection: URLSession) async throws -> User {
    let me = try APIClient.shared.request("/auth/me", token: tokens.access)
    let (profile, resp) = try await connection.data(for: me)
    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      throw APIError(status: status, body: profile, response: resp as? HTTPURLResponse)
    }
    return try JSONDecoder.api.decode(User.self, from: profile)
  }
}
