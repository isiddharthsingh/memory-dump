import ImageIO
import Testing
import UIKit

@testable import MemoryDump

@Suite struct LinkPictureTests {
  func png(width: CGFloat, height: CGFloat) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
      UIColor.orange.setFill()
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
  }

  func size(of jpeg: Data) throws -> (type: String?, width: Int?, height: Int?) {
    let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    return (
      CGImageSourceGetType(source) as String?,
      properties?[kCGImagePropertyPixelWidth] as? Int,
      properties?[kCGImagePropertyPixelHeight] as? Int
    )
  }

  @Test func onlyRedditLinksFetchAPicture() {
    for link in [
      "https://www.reddit.com/r/pics/comments/1abc/sunset/", "https://old.reddit.com/r/pics",
      "https://reddit.com/r/pics/s/AbC123", "https://redd.it/1abc", "https://WWW.Reddit.com/r/pics",
    ] {
      #expect(LinkPicture.wanted(for: URL(string: link)!), "\(link)")
    }
    for link in ["https://notreddit.com/r/pics", "https://reddit.com.example.org/r/pics", "https://x.com/a/status/1"] {
      #expect(!LinkPicture.wanted(for: URL(string: link)!), "\(link)")
    }
  }

  @Test func shrinksALargePictureToALongSideOf1080() async throws {
    let jpeg = try #require(await LinkPicture.jpeg(from: png(width: 2400, height: 1600)))
    let (type, width, height) = try size(of: jpeg)
    #expect(type == "public.jpeg")
    #expect(width == 1080 && height == 720)
    #expect(jpeg.count <= ShareQueue.maxPictureBytes)
  }

  @Test func leavesASmallPictureItsSize() async throws {
    let jpeg = try #require(await LinkPicture.jpeg(from: png(width: 600, height: 400)))
    let (_, width, height) = try size(of: jpeg)
    #expect(width == 600 && height == 400)
  }

  @Test func givesNoPictureForDataThatIsNotOne() async {
    #expect(await LinkPicture.jpeg(from: Data("<html></html>".utf8)) == nil)
  }
}
