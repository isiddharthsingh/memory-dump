import CryptoKit
import Foundation

struct SavedResponses {
  static let shared = SavedResponses(
    root: URL.applicationSupportDirectory.appending(path: "Offline", directoryHint: .isDirectory))

  let root: URL

  func read(_ key: String, user: UUID) -> Data? {
    try? Data(contentsOf: file(key, user))
  }

  func conditional(_ key: String, user: UUID) -> (data: Data, etag: String)? {
    guard let data = read(key, user: user),
      let sidecar = try? String(contentsOf: file(key, user, extension: "etag"), encoding: .utf8)
    else { return nil }
    let lines = sidecar.split(separator: "\n", omittingEmptySubsequences: false)
    guard lines.count == 2, !lines[0].isEmpty, lines[1] == Self.digest(data) else { return nil }
    return (data, String(lines[0]))
  }

  @discardableResult
  func write(_ data: Data, _ key: String, user: UUID, etag: String? = nil) -> Bool {
    let dir = directory(user)
    if !FileManager.default.fileExists(atPath: dir.path(percentEncoded: false)) {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      var root = root
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? root.setResourceValues(values)
    }
    let written = (try? data.write(to: file(key, user), options: .atomic)) != nil
    if let etag {
      try? Data("\(etag)\n\(Self.digest(data))".utf8).write(to: file(key, user, extension: "etag"), options: .atomic)
    } else {
      try? FileManager.default.removeItem(at: file(key, user, extension: "etag"))
    }
    return written
  }

  func remove(_ key: String, user: UUID) {
    try? FileManager.default.removeItem(at: file(key, user))
    try? FileManager.default.removeItem(at: file(key, user, extension: "etag"))
  }

  func clear() {
    try? FileManager.default.removeItem(at: root)
  }

  func directory(_ user: UUID) -> URL {
    root.appending(path: user.lower, directoryHint: .isDirectory)
  }

  func file(_ key: String, _ user: UUID, extension ext: String = "json") -> URL {
    directory(user).appending(path: Self.name(key, extension: ext))
  }

  nonisolated static func name(_ key: String, extension ext: String = "json") -> String {
    "\(digest(Data(key.utf8))).\(ext)"
  }

  private nonisolated static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
