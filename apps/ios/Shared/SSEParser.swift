import Foundation

enum AskEvent: Equatable {
  case token(String)
  case step(String)
  case done([Citation])
  case error(String)
}

struct SSEParser {
  private var event = "message"

  /// `URLSession.AsyncBytes.lines` drops blank lines, so the frame ends at its
  /// `data:` line, not at a blank line.
  mutating func feed(_ line: String) throws -> AskEvent? {
    if line.hasPrefix("event:") {
      event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
      return nil
    }
    guard line.hasPrefix("data:") else { return nil }
    defer { event = "message" }
    let json = Data(line.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8)
    switch event {
    case "token":
      return .token(try JSONDecoder.api.decode(TokenData.self, from: json).text)
    case "step":
      return (try? JSONDecoder.api.decode(TokenData.self, from: json).text).map(AskEvent.step)
    case "done":
      let citations = (try? JSONDecoder.api.decode(DoneData.self, from: json).citations) ?? []
      return .done(citations)
    case "error":
      let message = (try? JSONDecoder.api.decode(ErrorData.self, from: json).message)
      return .error(message ?? "Something went wrong. Try again.")
    default:
      return nil
    }
  }

  private struct TokenData: Decodable { let text: String }
  private struct DoneData: Decodable { let citations: [Citation] }
  private struct ErrorData: Decodable { let message: String }
}
