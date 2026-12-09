import Foundation
import SwiftUI
import Testing

@testable import MemoryDump

@Suite struct LinkRewriterTests {
  let a = "11111111-1111-1111-1111-111111111111"
  let b = "22222222-2222-2222-2222-222222222222"

  @Test func ordersCitationsByFirstUseThenUncitedSources() {
    let md = "x [item:\(b)] y [item:\(a)] z [item:\(b)]"
    let extra = UUID()
    let order = LinkRewriter.citationOrder(md, sourceIds: [UUID(uuidString: a)!, extra])
    #expect(order == [b, a, extra.lower])
  }

  @Test func rewritesWikiPage() {
    let md = "# Large Language Models\nSee [[llm-scaling]] and [[unknown-topic]].\nA claim [item:\(a)]."
    let out = LinkRewriter.wiki(
      md, title: "Large Language Models", order: [a], titles: ["llm-scaling": "llm scaling"])
    #expect(!out.contains("# Large"))
    #expect(out.contains("[LLM Scaling](memorydump://wiki/llm-scaling)"))
    #expect(out.contains("[Unknown Topic](memorydump://wiki/unknown-topic)"))
    #expect(out.contains("A claim[\u{202F}1\u{202F}](memorydump://cite/item:\(a))."))
  }

  @Test func numbersAnswerSourcesInOrderOfUse() {
    let answer = "First [wiki:llm-scaling] then [item:\(a)] again [wiki:llm-scaling]."
    let citations = [
      Citation(kind: .item, id: UUID(uuidString: b)!, title: "B", url: nil, slug: nil),
      Citation(kind: .item, id: UUID(uuidString: a)!, title: "A", url: nil, slug: nil),
      Citation(kind: .topicPage, id: UUID(), title: "LLM scaling", url: nil, slug: "llm-scaling"),
    ]
    let (order, sources) = LinkRewriter.numberSources(answer: answer, citations: citations)
    #expect(sources.map(\.n) == [1, 2, 3])
    #expect(sources.map(\.citation.title) == ["LLM scaling", "A", "B"])
    let md = LinkRewriter.answer(answer, order: order)
    let t = "\u{202F}"
    #expect(md == "First [\(t)1\(t)](memorydump://cite/wiki:llm-scaling) then [\(t)2\(t)](memorydump://cite/item:\(a)) again [\(t)1\(t)](memorydump://cite/wiki:llm-scaling).")
  }

  @Test func routerOpensAppLinks() {
    let router = Router()
    _ = router.open(URL(string: "memorydump://wiki/llm-scaling")!)
    _ = router.open(URL(string: "memorydump://cite/item:\(a)")!)
    _ = router.open(URL(string: "https://example.com")!)
    #expect(router.homePath == [.wiki("llm-scaling"), .item(UUID(uuidString: a)!)])
  }

  @Test func routerShowsANotificationsScreen() {
    let router = Router()
    router.tab = .library
    router.libraryPath = [.wiki("llm-scaling")]
    router.homePath = [.week]
    router.show(.item(UUID(uuidString: a)!))
    #expect(router.tab == .home)
    #expect(router.homePath == [.item(UUID(uuidString: a)!)])
    #expect(router.libraryPath == [.wiki("llm-scaling")])
    #expect(router.shows == 1)
    router.show(.item(UUID(uuidString: a)!))
    #expect(router.shows == 2)
  }

  @Test func routerOpensOnlyRealSlugs() {
    let router = Router()
    _ = router.open(URL(string: "memorydump://wiki/../auth/me")!)
    _ = router.open(URL(string: "memorydump://cite/wiki:LLM%20Scaling")!)
    _ = router.open(URL(string: "memorydump://cite/wiki:llm-scaling")!)
    #expect(router.homePath == [.wiki("llm-scaling")])
    #expect(Router.isSlug("llm-scaling-2026"))
    #expect(!Router.isSlug(""))
    #expect(!Router.isSlug("-leading"))
    #expect(!Router.isSlug("Upper"))
    #expect(!Router.isSlug("a/b"))
  }

  @Test func routerSendsOnlyWebAndMailLinksToTheSystem() {
    for link in ["https://example.com", "http://example.com/a", "mailto:hi@example.com", "HTTPS://EXAMPLE.COM"] {
      #expect(Router.goesToSystem(URL(string: link)!), "\(link)")
    }
    for link in ["tel:5551234", "sms:5551234", "file:///etc/passwd", "javascript:alert(1)", "shortcuts://run", "memorydump://x"] {
      #expect(!Router.goesToSystem(URL(string: link)!), "\(link)")
    }
  }

  @Test func askCarriesItsScopeAndAPlainAskDropsIt() {
    let router = Router()
    router.ask("What do I know about LLM Scaling?", scope: .topic(slug: "llm-scaling", title: "LLM Scaling"))
    #expect(router.tab == .ask)
    #expect(router.askScope == .topic(slug: "llm-scaling", title: "LLM Scaling"))
    router.ask("What did I save this week?")
    #expect(router.askScope == nil)
  }
}

@Suite struct ThumbnailTests {
  private let item = UUID()

  @Test func onlyTheServersOwnPathIsFetchedWithTheAccount() throws {
    #expect(Thumbnail("/items/\(item.lower)/thumbnail") == .kept(item: item))
    let elsewhere = "https://evil.example/items/\(item.lower)/thumbnail"
    #expect(Thumbnail(elsewhere) == .web(try #require(URL(string: elsewhere))))
    for raw in ["//evil.example/items/\(item.lower)/thumbnail", "/items/\(item.lower)/thumbnail?x", "javascript:x"] {
      #expect(Thumbnail(raw) != .kept(item: item), "\(raw)")
      #expect(Thumbnail(raw) == nil, "\(raw)")
    }
  }
}

@Suite struct FormatTests {
  @Test func countsInRoundSteps() {
    #expect(Format.atLeast(25) == "25+")
    #expect(Format.atLeast(49) == "25+")
    #expect(Format.atLeast(50) == "50+")
    #expect(Format.atLeast(99) == "50+")
    #expect(Format.atLeast(100) == "100+")
    #expect(Format.atLeast(173) == "150+")
    #expect(Format.atLeast(1000) == "1000+")
    #expect(Format.atLeast(12) == "12+")
  }

  @Test func libraryCountUsesTheServersCount() {
    #expect(LibraryModel.savedCount(loaded: 12, hasMore: false, total: nil) == "12")
    #expect(LibraryModel.savedCount(loaded: 25, hasMore: true, total: nil) == "25+")
    #expect(LibraryModel.savedCount(loaded: 25, hasMore: true, total: 25) == "25")
    #expect(LibraryModel.savedCount(loaded: 25, hasMore: true, total: 201) == "200+")
    #expect(LibraryModel.savedCount(loaded: 75, hasMore: true, total: 60) == "50+")
  }

  @Test func domainAndPath() {
    #expect(Format.domain("https://www.karpathy.github.io/2019/04/25/recipe/") == "karpathy.github.io")
    #expect(Format.domain("file://3f2a9c1e-0000-4000-8000-000000000000/report.pdf") == "report.pdf")
    #expect(Format.domain("file://notes.png") == "notes.png")
    #expect(Format.path("https://a.com/") == "")
    #expect(Format.path("https://a.com/x/y?q=1") == "/x/y")
  }

  @Test func titlesAndTags() {
    #expect(Format.topicTitle("llm-scaling-laws") == "LLM Scaling Laws")
    #expect(Format.topicTitle("Llm Scaling") == "LLM Scaling")
    #expect(Format.humanizeTag("neural-network-training") == "Neural network training")
    #expect(Format.humanizeTag("ai-agents") == "AI agents")
  }

  @Test func initials() {
    #expect(Format.initials("Siddharth Singh") == "SS")
    #expect(Format.initials("jane.doe@example.com") == "JD")
    #expect(Format.initials("x@example.com") == "X")
  }

  @Test func friendlyErrors() {
    #expect(Format.friendlyIngestError("ConnectError: [Errno -2] Name or service not known") == "Couldn’t reach this site")
    #expect(Format.friendlyIngestError("HTTPStatusError: 403 Forbidden") == "The site blocked access")
    #expect(Format.friendlyIngestError("NotPublic: 169.254.169.254") == "This link points to a private network")
    #expect(Format.friendlyIngestError("TooLarge: 7340032 bytes") == "This page is too large to save")
    #expect(Format.friendlyIngestError("TimeoutError: example.com") == "The site took too long to answer")
    #expect(Format.friendlyIngestError("anything", url: "file://a.pdf") == "Couldn’t process this file")
    let limit = "You've used this month's free $3.00. Add your own API key in Settings, or wait until December 1."
    #expect(Format.friendlyIngestError("SpendLimitReached: \(limit)", url: "file://a.pdf") == "This month’s limit is reached")
    let rejected = "OpenAI didn't accept your API key. Check it in Settings."
    #expect(Format.friendlyIngestError("ProviderError: \(rejected)") == "Your own API key couldn’t do this")
    let consent = "Turn on AI processing in Memory Dump to save this."
    #expect(Format.friendlyIngestError("ConsentRequired: \(consent)") == "AI processing is off")
  }

  @Test func aFailedSaveKeepsWhatTheAccountRefusalSaid() {
    let limit = "You've used this month's free $3.00. Add your own API key in Settings, or wait until December 1."
    let spent = Refusal(itemError: "SpendLimitReached: \(limit)")
    #expect(spent?.reason == .spendLimit)
    #expect(spent?.detail == limit)
    let consent = "Turn on AI processing in Memory Dump to save this."
    let off = Refusal(itemError: "ConsentRequired: \(consent)")
    #expect(off?.reason == .consentOff)
    #expect(off?.detail == consent)
    let rejected = "OpenAI didn't accept your API key. Check it in Settings."
    let ownKey = Refusal(itemError: "ProviderError: \(rejected)")
    #expect(ownKey?.reason == .ownKey)
    #expect(ownKey?.detail == rejected)
    #expect(Refusal(itemError: "TimeoutError: example.com") == nil)
    #expect(Refusal(itemError: "HTTPStatusError: 403 Forbidden") == nil)
    #expect(Refusal(itemError: nil) == nil)
  }

  @Test func askSaysWhatStoppedTheAnswer() throws {
    func answered(_ status: Int, _ detail: String) throws -> APIError {
      APIError(status: status, body: try JSONEncoder().encode(["detail": detail]), response: nil)
    }
    let consent = "Turn on AI processing in Memory Dump to save this."
    let off = Format.friendlyAskError(try answered(403, consent))
    #expect(off.title == "AI processing is off")
    #expect(off.detail == consent)
    #expect(Format.friendlyAskError(try answered(429, "rate limit")).title == "Hourly limit reached")
    #expect(Format.friendlyAskError(URLError(.notConnectedToInternet)).title == "Can’t connect to Memory Dump")
    let busy = Format.friendlyAskError(try answered(503, "That's taking longer than it should right now."))
    #expect(busy.detail == "That's taking longer than it should right now.")
    #expect(Format.friendlyAskError(try answered(426, "Update from TestFlight.")).detail == "Update from TestFlight.")
    let ownKey = Format.friendlyAskError(try answered(424, "OpenAI didn't accept your API key. Check it in Settings."))
    #expect(ownKey.title == "Your own API key couldn’t do this")
    #expect(ownKey.detail == "OpenAI didn't accept your API key. Check it in Settings.")
    #expect(Format.friendlyAskError(APIError.signedOut).title == "You’ve been signed out")
    let gone = try answered(404, "Item not found")
    #expect(Format.friendlyAskError(gone, scoped: true).title == "It’s no longer in your library")
    #expect(Format.friendlyAskError(try answered(404, "Topic page not found"), scoped: true).title == "It’s no longer in your library")
    #expect(Format.friendlyAskError(gone).title == "Couldn’t get an answer")
    #expect(Format.friendlyAskError(try answered(403, "")).title == "Couldn’t get an answer")
  }

  @Test func readerContentPicksTheRichestSection() {
    let raw = "Title: T\n\nSummary: short\n\nBody:\n\(String(repeating: "word ", count: 20))\n\nUser note:\nmine"
    let r = ReaderContent(rawText: raw)
    #expect(r.body?.hasPrefix("word word") == true)
    #expect(r.note == "mine")
    #expect(!r.isStub)
    #expect(ReaderContent(rawText: "URL: https://a.com").isStub)
  }

  @Test func readerContentReadsPostsAndVideos() {
    let post = ReaderContent(rawText: "Author: Maya Okafor\n\nTweet:\nShipped my first solo iOS app last month.")
    #expect(post.body == "Shipped my first solo iOS app last month.")
    #expect(post.bodySection == .tweet)
    #expect(post.post == "Shipped my first solo iOS app last month.")
    #expect(post.author == "Maya Okafor")
    let linked = ReaderContent(
      rawText: "Author: Simon Willison\n\nTweet:\nSpotted this\n\nLink: https://youtu.be/x\n\nChannel: De Staat\n\nTranscript:\nmusic")
    #expect(linked.post == "Spotted this")
    #expect(linked.bodySection == .transcript)
    #expect(linked.author == "Simon Willison")
    let video = ReaderContent(rawText: "Title: T\n\nChannel: Home Barista Lab\n\nTranscript:\nhello")
    #expect(video.bodySection == .transcript)
    #expect(video.author == "Home Barista Lab")
  }

  @Test func previewCutsAtAParagraph() {
    let para = String(repeating: "a", count: 500)
    let body = "\(para)\n\n\(para)\n\n\(para)\n\n\(para)"
    let preview = ItemReaderModel.preview(of: body)
    #expect(preview == "\(para)\n\n\(para)")
    #expect(ItemReaderModel.preview(of: "short") == nil)
  }

  @Test func eachLineIsAParagraphButCodeStaysWhole() {
    let body = "First.\nSecond.\n```swift\nlet a = 1\nlet b = 2\n```\nAfter."
    let blocks = MarkdownBlocks.parse(ItemReaderModel.paragraphs(body))
    #expect(blocks.map(\.kind) == [.paragraph, .paragraph, .code, .paragraph])
    #expect(String(blocks[2].text.characters) == "let a = 1\nlet b = 2\n")
  }
}

@Suite struct MarkdownBlocksTests {
  @Test func groupsRunsIntoBlocks() {
    let blocks = MarkdownBlocks.parse("# Title\n\nSome **bold** text.\n\n- one\n- two\n\n1. first\n\n> quoted")
    #expect(blocks.map(\.kind) == [
      .heading(1), .paragraph, .listItem(marker: "•", depth: 0), .listItem(marker: "•", depth: 0),
      .listItem(marker: "1.", depth: 0), .quote,
    ])
    #expect(String(blocks[1].text.characters) == "Some bold text.")
  }

  @Test func keepsAppLinks() {
    let blocks = MarkdownBlocks.parse("See [LLM](memorydump://wiki/llm).")
    let link = blocks.first?.text.runs.compactMap(\.link).first
    #expect(link?.absoluteString == "memorydump://wiki/llm")
  }
}

@Suite struct RediscoverTests {
  @Test func seededIsStableAndInRange() {
    let v = Rediscover.seeded("abc#0")
    #expect(v == Rediscover.seeded("abc#0"))
    #expect((0..<1).contains(v))
  }
}

@Suite struct MoodboardTests {
  struct Card: Identifiable {
    let id: Int
    let height: CGFloat
  }

  @Test func masonryPutsEachCardInTheShorterColumn() {
    let cards = [Card(id: 0, height: 200), Card(id: 1, height: 100), Card(id: 2, height: 100), Card(id: 3, height: 50)]
    let columns = Masonry<Card, EmptyView>.split(cards, estimate: \.height)
    #expect(columns.map { $0.map(\.id) } == [[0, 3], [1, 2]])
  }

  @Test func masonrySpreadsAcrossThreeColumns() {
    let cards = (0..<4).map { Card(id: $0, height: 100) }
    let columns = Masonry<Card, EmptyView>.split(cards, columns: 3, estimate: \.height)
    #expect(columns.map { $0.map(\.id) } == [[0, 3], [1], [2]])
  }

  @Test func flowLayoutWrapsAChipWiderThanTheRow() {
    let row = CGSize(width: 200, height: CGFloat.infinity)
    let long = UIHostingController(rootView: FlowLayout { Chip(label: "What do I know about LLM Knowledge Base Systems?") {} })
    let short = UIHostingController(rootView: FlowLayout { Chip(label: "Short") {} })
    #expect(long.sizeThatFits(in: row).height > short.sizeThatFits(in: row).height)
  }

  @Test func sourceComesFromTheHost() {
    #expect(Format.source(ofURL: "https://www.youtube.com/watch?v=1") == "youtube")
    #expect(Format.source(ofURL: "https://youtu.be/1") == "youtube")
    #expect(Format.source(ofURL: "https://x.com/a/status/1") == "twitter")
    #expect(Format.source(ofURL: "https://notyoutube.com/x") == "web")
    #expect(Format.source(ofURL: nil) == "web")
  }

  @Test func cardStyleFollowsTheSource() {
    #expect(ItemCardView.style(source: "image", url: "file://1/a.png", hasImage: true) == .file)
    #expect(ItemCardView.style(source: "webpage", url: "file://1/a.pdf", hasImage: false) == .file)
    #expect(ItemCardView.style(source: "youtube", url: "https://youtu.be/1", hasImage: true) == .video)
    #expect(ItemCardView.style(source: "reddit", url: "https://reddit.com/r/a/1", hasImage: true) == .article(image: true))
    #expect(ItemCardView.style(source: "reddit", url: "https://reddit.com/r/a/1", hasImage: false) == .post)
    #expect(ItemCardView.style(source: "twitter", url: "https://x.com/a/status/1", hasImage: true) == .post)
    #expect(ItemCardView.style(source: "instagram", url: "https://instagram.com/reel/1", hasImage: false) == .reel)
    #expect(ItemCardView.style(source: "webpage", url: "https://a.com/x", hasImage: true) == .article(image: true))
    #expect(ItemCardView.style(source: "webpage", url: "https://a.com/x", hasImage: false) == .article(image: false))
  }

  @Test func topicColorIsStablePerSlug() {
    #expect(Swatch.topic("sourdough") == Swatch.topic("sourdough"))
  }

  @Test func topicColorsSpreadAcrossThePalette() {
    let slugs = ["sourdough", "espresso", "fermentation", "vector-search", "indie-app-marketing", "knife-skills"]
    #expect(Set(slugs.map(Swatch.topic)).count >= 4)
  }
}

@Suite struct DarkModeTests {
  private func hex(_ color: Color, _ style: UIUserInterfaceStyle) -> UInt32 {
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: style)).getRed(&r, green: &g, blue: &b, alpha: &a)
    return UInt32((r * 255).rounded()) << 16 | UInt32((g * 255).rounded()) << 8 | UInt32((b * 255).rounded())
  }

  private func contrast(_ a: Color, _ b: Color, _ style: UIUserInterfaceStyle) -> Double {
    func luminance(_ c: Color) -> Double {
      let v = hex(c, style)
      let f = { (x: UInt32) -> Double in
        let c = Double(x) / 255
        return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
      }
      return 0.2126 * f(v >> 16 & 0xFF) + 0.7152 * f(v >> 8 & 0xFF) + 0.0722 * f(v & 0xFF)
    }
    let (x, y) = (luminance(a), luminance(b))
    return (max(x, y) + 0.05) / (min(x, y) + 0.05)
  }

  @Test func paletteResolvesPerMode() {
    #expect(hex(Palette.ground, .light) == 0xF0EEE9)
    #expect(hex(Palette.ground, .dark) == 0x121211)
    #expect(hex(Palette.ink, .light) == 0x17171B)
    #expect(hex(Palette.ink, .dark) == 0xF2F0EB)
    #expect(hex(Swatch.butter.fill, .dark) == 0xE3C65E)
    #expect(hex(Palette.onPastel, .dark) == hex(Palette.onPastel, .light))
  }

  @Test func textReadsInDark() {
    for text in [Palette.ink, Palette.ink2, Palette.ink3, Palette.inkReading, Palette.accent, Palette.failed, Palette.ready] {
      #expect(contrast(text, Palette.card, .dark) >= 4.5)
      #expect(contrast(text, Palette.ground, .dark) >= 4.5)
    }
    for fill in [Palette.ink, Palette.accent, Palette.failed] {
      #expect(contrast(Palette.onInk, fill, .dark) >= 4.5)
      #expect(contrast(Palette.onInk, fill, .light) >= 4.5)
    }
    #expect(contrast(Palette.processing, Palette.processingSoft, .dark) >= 4.5)
    #expect(contrast(Palette.failed, Palette.failedSoft, .dark) >= 4.5)
  }

  @Test func pastelsKeepDarkTextInBothModes() {
    for swatch in [Swatch.butter, .salmon, .mint, .sky, .lilac, .pink] {
      for style in [UIUserInterfaceStyle.light, .dark] {
        #expect(contrast(Palette.onPastel, swatch.fill, style) >= 4.5)
        #expect(contrast(swatch.ink, swatch.fill, style) >= 4.5)
      }
    }
  }

  @Test func appearanceMapsToTheWindowStyle() {
    #expect(Appearance.system.style == .unspecified)
    #expect(Appearance.light.style == .light)
    #expect(Appearance.dark.style == .dark)
    #expect(Appearance(rawValue: "dark") == .dark)
  }
}
