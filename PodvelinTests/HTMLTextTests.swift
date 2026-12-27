import Foundation
import Testing

@testable import Podvelin

struct HTMLTextTests {
  @Test func plainTextKeepsParagraphsAndDecodesEntities() {
    let html = """
      <p>First &amp; <b>bold</b>&nbsp;line</p><script>alert(1)</script><p>Second&#8217;s</p>
      """
    #expect(HTMLText.plain(html, limit: 100) == "First & bold line\n\nSecond’s")
  }

  /// Named characters other languages and symbols use read as the characters.
  @Test func decodesLatinAndSymbolEntities() {
    let html = "Caf&eacute; &laquo;Gr&uuml;&szlig;e&raquo; &euro;5&trade; &yuml;&nbsp;&iexcl;"
    #expect(HTMLText.plain(html, limit: 100) == "Café «Grüße» €5™ ÿ ¡")
  }

  @Test func markdownKeepsWebLinksAndEscapesText() {
    let html = """
      <p>See <a href="https://example.com/a(b)">the *notes*</a> and \
      <a href="javascript:alert(1)">this</a>.</p><p>[Sponsor]</p>
      """
    let markdown = HTMLText.markdown(html)
    #expect(
      markdown == "See [the \\*notes\\*](https://example.com/a%28b%29) and this.\n\n\\[Sponsor\\]")
    let rendered = try? AttributedString(
      markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    #expect(rendered.map { String($0.characters) } == "See the *notes* and this.\n\n[Sponsor]")
    #expect(rendered?.runs.contains { $0.link?.host == "example.com" } == true)
  }

  /// Addresses written as text link to what they say, whatever Markdown makes of their characters.
  @Test func markdownLinksBareAddresses() throws {
    let html = """
      <p>Go to https://a.com/foo_bar_baz?utm_source=x, www.b.com/c_d or \
      <a href="https://e.com">https://e.com/f_g</a>. Mail us_all@h.com *now*</p>
      """
    let rendered = try AttributedString(
      markdown: HTMLText.markdown(html),
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    #expect(
      String(rendered.characters)
        == "Go to https://a.com/foo_bar_baz?utm_source=x, www.b.com/c_d or "
        + "https://e.com/f_g. Mail us_all@h.com *now*")
    let links = rendered.runs.compactMap { $0.link?.absoluteString }.filter {
      $0.hasPrefix("http")
    }
    #expect(
      links == ["https://a.com/foo_bar_baz?utm_source=x", "https://www.b.com/c_d", "https://e.com"])
    #expect(HTMLText.mayHaveLinks("Plain text, https://a.com"))
    #expect(!HTMLText.mayHaveLinks("<p>Plain text</p>"))
  }

  /// Long notes keep every link, however long their addresses are.
  @Test func markdownKeepsLongNotesWhole() throws {
    let address = "https://example.com/story?" + String(repeating: "utm=x&amp;", count: 20)
    let html = (1...100).map { "<li><a href=\"\(address)\($0)\">Story \($0)</a></li>" }.joined()
    let rendered = try AttributedString(
      markdown: HTMLText.markdown(html),
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    #expect(rendered.runs.count { $0.link != nil } == 100)
    #expect(String(rendered.characters).hasSuffix("Story 100"))
  }

  /// Ranges written with tildes don't strike out what's between them.
  @Test func markdownKeepsTildes() throws {
    let rendered = try AttributedString(
      markdown: HTMLText.markdown("00:10~02:30 Intro<br>02:30~10:00 Interview"),
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    #expect(String(rendered.characters) == "00:10~02:30 Intro\n\n02:30~10:00 Interview")
    #expect(!rendered.runs.contains { $0.inlinePresentationIntent != nil })
  }

  @Test func inlineRemovesCaptionTags() {
    #expect(HTMLText.inline("<v Ada>Hello <00:00:01.000>there</v>") == "Hello there")
  }
}
