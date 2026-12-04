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
    let markdown = HTMLText.markdown(html, limit: 500)
    #expect(
      markdown == "See [the \\*notes\\*](https://example.com/a%28b%29) and this.\n\n\\[Sponsor\\]")
    let rendered = try? AttributedString(
      markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    #expect(rendered.map { String($0.characters) } == "See the *notes* and this.\n\n[Sponsor]")
    #expect(rendered?.runs.contains { $0.link?.host == "example.com" } == true)
  }

  @Test func inlineRemovesCaptionTags() {
    #expect(HTMLText.inline("<v Ada>Hello <00:00:01.000>there</v>") == "Hello there")
  }
}
