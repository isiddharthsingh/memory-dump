/// After a quick scroll, the pictures asked for last are the ones on screen.
final class NewestFirstQueue {
  private var free: Int
  private var waiting: [CheckedContinuation<Void, Never>] = []

  init(atOnce: Int) {
    free = atOnce
  }

  func run<T>(_ work: () async throws -> T) async rethrows -> T {
    if free > 0 {
      free -= 1
    } else {
      await withCheckedContinuation { waiting.append($0) }
    }
    defer {
      if let next = waiting.popLast() { next.resume() } else { free += 1 }
    }
    return try await work()
  }
}
