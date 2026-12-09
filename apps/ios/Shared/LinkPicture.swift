import ImageIO
import LinkPresentation
import UniformTypeIdentifiers

/// Reddit turns the server away, so the share sends the post's preview picture
/// as the phone sees it.
enum LinkPicture {
  nonisolated static let longSide = 1080
  static let wait: TimeInterval = 4

  nonisolated static func wanted(for url: URL) -> Bool {
    guard let host = url.host()?.lowercased() else { return false }
    return host == "reddit.com" || host.hasSuffix(".reddit.com") || host == "redd.it"
  }

  static func fetch(for url: URL) async -> Data? {
    guard wanted(for: url) else { return nil }
    let (answers, answer) = AsyncStream.makeStream(of: Data?.self, bufferingPolicy: .bufferingNewest(1))
    Task { answer.yield(await imageData(for: url)) }
    Task {
      try? await Task.sleep(for: .seconds(wait))
      answer.yield(nil)
    }
    for await data in answers {
      guard let data else { return nil }
      return await jpeg(from: data)
    }
    return nil
  }

  private static func imageData(for url: URL) async -> Data? {
    let provider = LPMetadataProvider()
    provider.timeout = wait
    guard let image = try? await provider.startFetchingMetadata(for: url).imageProvider else { return nil }
    return await withCheckedContinuation { continuation in
      _ = image.loadDataRepresentation(for: .image) { @Sendable data, _ in continuation.resume(returning: data) }
    }
  }

  @concurrent nonisolated static func jpeg(from data: Data) async -> Data? {
    let options = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: longSide,
    ] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    else { return nil }
    for quality in [0.8, 0.6, 0.4] {
      let out = NSMutableData()
      guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
      else { return nil }
      CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
      if CGImageDestinationFinalize(destination), out.length <= ShareQueue.maxPictureBytes { return out as Data }
    }
    return nil
  }
}
