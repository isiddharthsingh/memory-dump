import Foundation

nonisolated struct Refusal: Equatable {
  enum Reason { case spendLimit, consentOff, ownKey }

  let reason: Reason
  let detail: String

  init?(status: Int, detail: String) {
    let reasons: [Int: Reason] = [402: .spendLimit, 403: .consentOff, 424: .ownKey]
    guard let reason = reasons[status], !detail.isEmpty else { return nil }
    self.reason = reason
    self.detail = detail
  }

  init?(itemError: String?) {
    let prefixes: [(String, Reason)] = [
      ("SpendLimitReached: ", .spendLimit), ("ConsentRequired: ", .consentOff), ("ProviderError: ", .ownKey),
    ]
    guard let itemError, let (prefix, reason) = prefixes.first(where: { itemError.hasPrefix($0.0) }) else {
      return nil
    }
    self.reason = reason
    detail = String(itemError.dropFirst(prefix.count))
  }
}

enum APIError: LocalizedError, Equatable {
  case signedOut
  case http(Int, String, retryAfter: TimeInterval? = nil)
  case refused(Refusal)
  case wrongCredentials
  case accountCreated
  case auth(String)
  case notSaved
  case noAnswer
  case updateRequired(String)

  init(status: Int, body: Data, response: HTTPURLResponse?) {
    let detail = ErrorBody.detail(in: body)
    if status == 426 {
      self = .updateRequired(detail)
    } else if let refusal = Refusal(status: status, detail: detail) {
      self = .refused(refusal)
    } else {
      self = .http(
        status, detail,
        retryAfter: Self.seconds(retryAfter: response?.value(forHTTPHeaderField: "Retry-After")))
    }
  }

  var errorDescription: String? {
    switch self {
    case .signedOut: "Not signed in."
    case .http(429, "", _): "Too many tries. Try again later."
    case .http(500..., "", _): "Memory Dump isn’t available right now. Try again in a moment."
    case .http(_, "", _): "Something went wrong. Try again."
    case .http(_, let detail, _): detail
    case .refused(let refusal): refusal.detail
    case .wrongCredentials: "That email and password don’t match."
    case .accountCreated: "Your account is ready, but Memory Dump couldn’t open it. Sign in to continue."
    case .auth(let message): message
    case .notSaved: "Not saved on this phone yet."
    case .noAnswer: "Memory Dump didn’t answer. Check your connection and try again."
    case .updateRequired(let detail):
      detail.isEmpty ? "This version of Memory Dump is no longer supported. Update the app." : detail
    }
  }

  static func seconds(retryAfter header: String?) -> TimeInterval? {
    guard let header, let seconds = TimeInterval(header.trimmingCharacters(in: .whitespaces)),
      seconds.isFinite, seconds >= 0
    else { return nil }
    return seconds
  }
}

extension Error {
  var isUnreachable: Bool {
    if let error = self as? URLError { return error.code != .cancelled }
    if case .http(let status, _, _)? = self as? APIError { return [502, 503, 504].contains(status) }
    return self as? APIError == .noAnswer
  }

  var retryAfter: TimeInterval? {
    if case .http(_, _, let seconds)? = self as? APIError { return seconds }
    return nil
  }

  /// Only the server's own words: a proxy, or a server without the route, answers 404 too.
  var isAlreadyDeleted: Bool {
    if case .http(404, let detail, _)? = self as? APIError {
      return ["Item not found", "List not found"].contains(detail)
    }
    return false
  }

  var isUnknownCursor: Bool {
    if case .http(404, "Unknown cursor", _)? = self as? APIError { return true }
    return false
  }
}

/// SuperTokens' own /auth routes answer {"message": "..."}.
nonisolated enum ErrorBody {
  static func detail(in data: Data) -> String {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return ""
    }
    if let s = obj["detail"] as? String { return s }
    if let list = obj["detail"] as? [[String: Any]], let msg = list.first?["msg"] as? String {
      return msg
    }
    return obj["message"] as? String ?? ""
  }
}
