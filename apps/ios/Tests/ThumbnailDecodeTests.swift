import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers

@testable import MemoryDump

@Suite struct ThumbnailDecodeTests {
  func jpeg(orientation: Int = 1) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800), format: format).image { context in
      UIColor.orange.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
    }
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image.cgImage!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
  }

  @Test func sizesTheLongSideSoTheShortSideCoversTheFrame() {
    let landscape = CGSize(width: 1200, height: 800)
    let tallCard = CGSize(width: 170, height: 200)
    let wideBand = CGSize(width: 150, height: 84)
    let squareThumb = CGSize(width: 40, height: 40)
    let fractionalWidth = CGSize(width: 100.2, height: 10)
    #expect(ImageCache.maxPixelSize(filling: tallCard, scale: 3, image: landscape) == 900)
    #expect(ImageCache.maxPixelSize(filling: wideBand, scale: 3, image: landscape) == 450)
    #expect(ImageCache.maxPixelSize(filling: squareThumb, scale: 3, image: landscape) == 180)
    #expect(ImageCache.maxPixelSize(filling: fractionalWidth, scale: 2, image: landscape) == 201)
  }

  @Test func neverAsksForMoreThanTheImageHas() {
    let portrait = CGSize(width: 800, height: 1200)
    #expect(ImageCache.maxPixelSize(filling: CGSize(width: 402, height: 312), scale: 3, image: portrait) == 1200)
  }

  @Test func decodesJustLargeEnoughToFill() async throws {
    let image = try #require(await ImageCache.decode(jpeg(), filling: CGSize(width: 170, height: 200), scale: 3))
    #expect(image.size == CGSize(width: 900, height: 600))
  }

  @Test func decodesARotatedPhotoUpright() async throws {
    let image = try #require(await ImageCache.decode(jpeg(orientation: 6), filling: CGSize(width: 170, height: 200), scale: 3))
    #expect(image.size == CGSize(width: 510, height: 765))
  }

  @Test func rejectsDataThatIsNotAnImage() async {
    #expect(await ImageCache.decode(Data("not an image".utf8), filling: CGSize(width: 10, height: 10), scale: 3) == nil)
  }
}
