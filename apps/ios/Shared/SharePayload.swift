import Foundation
import UniformTypeIdentifiers

enum ShareError: LocalizedError {
  case nothingToSave
  case tooLarge

  var errorDescription: String? {
    switch self {
    case .nothingToSave: "Couldn’t find a link or file in this share."
    case .tooLarge: "Files up to \(ShareQueue.maxFileBytes / (1024 * 1024)) MB can be saved."
    }
  }
}

enum SharePayload {
  case link(url: URL, note: String?, title: String?)
  case files([NSItemProvider], note: String?)

  private static let fileTypes = [UTType.pdf, .image]

  static func extract(from items: [NSExtensionItem]) async throws -> SharePayload {
    let providers = items.flatMap { $0.attachments ?? [] }
    let pageTitle = items.lazy.compactMap { $0.attributedContentText?.string }
      .first { !$0.isEmpty }
    let text = await firstText(in: providers)

    let files = providers.filter { fileType(of: $0) != nil }
    if !files.isEmpty { return .files(files, note: ShareText.fileNote(from: text)) }

    if let url = await firstWebURL(in: providers) ?? text.flatMap(ShareText.firstHTTPURL) {
      return .link(url: url, note: ShareText.linkNote(from: text, url: url), title: pageTitle)
    }
    throw ShareError.nothingToSave
  }

  /// Each file is queued as soon as it's copied, so closing the sheet meanwhile keeps the ones already copied.
  static func enqueue(_ files: [NSItemProvider], note: String?) async throws
    -> (entries: [QueuedShare], lost: [Error])
  {
    var entries: [QueuedShare] = []
    var lost: [Error] = []
    for file in files {
      do {
        entries.append(try await enqueue(file, note: note))
      } catch {
        lost.append(error)
      }
      guard !Task.isCancelled else {
        for entry in entries { ShareQueue.remove(entry) }
        throw CancellationError()
      }
    }
    if entries.isEmpty, let error = lost.first { throw error }
    return (entries, lost)
  }

  private static func enqueue(_ file: NSItemProvider, note: String?) async throws -> QueuedShare {
    guard let type = fileType(of: file) else { throw ShareError.nothingToSave }
    let copy = try await copyFile(from: file, type: type)
    defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
    let mime =
      UTType(filenameExtension: copy.pathExtension)?.preferredMIMEType
      ?? type.preferredMIMEType ?? "application/octet-stream"
    return try ShareQueue.enqueueFile(at: copy, name: copy.lastPathComponent, mimeType: mime, note: note)
  }

  private static func fileType(of provider: NSItemProvider) -> UTType? {
    fileTypes.first { provider.hasItemConformingToTypeIdentifier($0.identifier) }
  }

  /// The system deletes the provider's file when the handler returns, so copy it
  /// into the App Group first.
  private static func copyFile(from provider: NSItemProvider, type: UTType) async throws -> URL {
    let folder = ShareQueue.inbox.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let copying = Progress(totalUnitCount: 1)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let loading = provider.loadFileRepresentation(for: type, openInPlace: false) { @Sendable url, _, error in
          guard let url else {
            continuation.resume(throwing: error ?? ShareError.nothingToSave)
            return
          }
          if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > ShareQueue.maxFileBytes {
            try? FileManager.default.removeItem(at: folder)
            continuation.resume(throwing: ShareError.tooLarge)
            return
          }
          let dest = folder.appending(path: url.lastPathComponent)
          do {
            try FileManager.default.copyItem(at: url, to: dest)
            continuation.resume(returning: dest)
          } catch {
            continuation.resume(throwing: error)
          }
        }
        copying.addChild(loading, withPendingUnitCount: 1)
      }
    } onCancel: {
      copying.cancel()
    }
  }

  private static func firstWebURL(in providers: [NSItemProvider]) async -> URL? {
    for provider in providers where provider.canLoadObject(ofClass: URL.self) {
      let url: URL? = await withCheckedContinuation { continuation in
        _ = provider.loadObject(ofClass: URL.self) { @Sendable url, _ in continuation.resume(returning: url) }
      }
      if let url, ["http", "https"].contains(url.scheme?.lowercased()) { return url }
    }
    return nil
  }

  private static func firstText(in providers: [NSItemProvider]) async -> String? {
    for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
      let text: String? = await withCheckedContinuation { continuation in
        _ = provider.loadObject(ofClass: String.self) { @Sendable text, _ in continuation.resume(returning: text) }
      }
      if let text, !text.isEmpty { return text }
    }
    return nil
  }
}
