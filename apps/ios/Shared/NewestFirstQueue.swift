/// After a quick scroll, the pictures asked for last are the ones on screen.
final class NewestFirstQueue<Key: Equatable> {
  private var free: Int
  private var waiting: [(key: Key, turn: CheckedContinuation<Void, Never>)] = []

  init(atOnce: Int) {
    free = atOnce
  }

  func run<T>(_ key: Key, _ work: () async throws -> T) async rethrows -> T {
    if free > 0 {
      free -= 1
    } else {
      await withCheckedContinuation { waiting.append((key, $0)) }
    }
    defer {
      if let next = waiting.popLast() { next.turn.resume() } else { free += 1 }
    }
    return try await work()
  }

  /// Scrolling back asks for a picture that is still waiting behind newer ones.
  func askAgain(_ key: Key) {
    waiting = waiting.filter { $0.key != key } + waiting.filter { $0.key == key }
  }
}
