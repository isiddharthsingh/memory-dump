import Foundation

enum AppGroup {
  static let identifier = "group.com.siddharthsingh.memorydump"

  static let keychainAccessGroup: String? = {
    guard let group = Bundle.main.object(forInfoDictionaryKey: "KeychainAccessGroup") as? String,
      !group.isEmpty
    else { return nil }
    return group
  }()

  static let container: URL =
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    ?? URL.applicationSupportDirectory

  static func directory(_ name: String) -> URL {
    let url = container.appending(path: name, directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// A flock() lock belongs to the open file, so it also serializes callers inside one
  /// process, and closing the file releases it.
  static func withFileLock<T>(_ name: String, _ body: () async throws -> T) async throws -> T {
    let path = container.appending(path: name).path(percentEncoded: false)
    let fd = open(path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { return try await body() }
    defer { close(fd) }
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
      try await Task.sleep(for: .milliseconds(50))
    }
    return try await body()
  }

  /// Blocks the thread, so only for work that never awaits. It gives up waiting
  /// after a moment, in case the other process was suspended holding the lock.
  static func withBriefLock<T>(_ name: String, _ body: () -> T) -> T {
    let fd = open(container.appending(path: name).path(percentEncoded: false), O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { return body() }
    defer { close(fd) }
    var tries = 0
    while flock(fd, LOCK_EX | LOCK_NB) != 0, tries < 200 {
      usleep(1000)
      tries += 1
    }
    return body()
  }
}
