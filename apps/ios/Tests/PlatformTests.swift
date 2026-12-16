import Foundation
import Testing

@testable import MemoryDump

@Suite struct PlatformTests {
  @Test func aSavesSourceNamesItsPlatform() {
    #expect(Platform(source: "instagram") == .instagram)
    #expect(Platform(source: "twitter") == .x)
    #expect(Platform(source: "reddit") == .reddit)
    #expect(Platform(source: "youtube") == .youtube)
    for source in ["web", "pdf", "image"] { #expect(Platform(source: source) == nil) }
  }

  @Test(arguments: [
    ("https://www.instagram.com/reel/1", Platform.instagram),
    ("https://x.com/a/status/1", .x),
    ("https://mobile.twitter.com/a/status/1", .x),
    ("https://old.reddit.com/r/a/1", .reddit),
    ("https://redd.it/1", .reddit),
    ("https://www.youtube.com/watch?v=1", .youtube),
    ("https://youtu.be/1", .youtube),
    ("https://gist.github.com/a/1", .github),
    ("https://M.Facebook.com/a", .facebook),
    ("https://fb.com/reel/1", .facebook),
    ("https://FB.ME/e/abc", .facebook),
    ("https://www.facebook.com./share/v/1", .facebook),
    ("https://maps.app.goo.gl/abc", .googleMaps),
    ("https://www.google.com/maps/place/x", .googleMaps),
    ("https://www.google.co.in/maps?q=x", .googleMaps),
    ("https://www.google.com.au/maps/place/x", .googleMaps),
    ("https://maps.google.com/?q=x", .googleMaps),
    ("https://maps.google.de/?q=x", .googleMaps),
    ("https://goo.gl/maps/abc", .googleMaps),
    ("https://www.linkedin.com/posts/1", .linkedIn),
    ("https://vm.tiktok.com/1", .tikTok),
    ("https://open.spotify.com/track/1", .spotify),
    ("https://spotify.link/abc", .spotify),
    ("https://x.com:443/a/status/1", .x),
    ("https://someone.substack.com/p/1", .substack),
  ])
  func aLinksHostNamesItsPlatform(url: String, platform: Platform) {
    #expect(Platform(source: "web", url: url) == platform)
  }

  @Test(arguments: [
    "https://notyoutube.com/x", "https://x.com.evil.example/a", "https://netflix.com/title/1",
    "https://www.google.com/search?q=maps", "https://example.com/github.com", "file://1/x.com", "",
    "https://google.evil.example/maps", "https://maps.google.evil.example/", "https://goo.gl/abc",
    "https://x.com@evil.example/a", "https://www.google.com/mapsearch", "https://goo.gl/mapsabc",
  ])
  func otherAddressesHaveNoPlatform(url: String) {
    #expect(Platform(source: "web", url: url) == nil)
  }

  @Test func anUploadedFileHasNoPlatform() {
    #expect(Platform(source: "pdf", url: "file://3f2a9c1e-0000-4000-8000-000000000000/reddit.com") == nil)
  }

  @Test func theOpenButtonNamesThePlatform() {
    #expect(Platform.instagram.openLabel == "Open on Instagram")
    #expect(Platform.youtube.openLabel == "Watch on YouTube")
    #expect(Platform.googleMaps.openLabel == "Open Google Maps")
  }
}
