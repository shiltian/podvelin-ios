import Foundation

/// Turns the HTML publishers put in feeds and transcripts into readable text. Nothing is
/// rendered or fetched: markup is removed, entities are decoded, and links in show notes
/// are kept as Markdown links.
enum HTMLText {
  /// Plain text with paragraphs separated by blank lines, for previews.
  static func plain(_ html: String, limit: Int) -> String {
    String(paragraphs(textBlocks(html)).prefix(limit))
  }

  /// Whether text has links or web addresses that Markdown would keep.
  static func mayHaveLinks(_ html: String) -> Bool {
    html.localizedCaseInsensitiveContains("<a ") || mayHaveAddresses(html)
  }

  /// Markdown that keeps the publisher's web links and links bare web addresses, for episode
  /// notes. It's kept whole, as cutting it could leave part of a link.
  static func markdown(_ html: String) -> String {
    let source = html.contains("<") ? removingInvisibleContent(html) : html
    var markdown = ""
    var index = source.startIndex
    for match in anchors.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
      guard let range = Range(match.range, in: source),
        let hrefRange = Range(match.range(at: 1), in: source),
        let bodyRange = Range(match.range(at: 2), in: source)
      else { continue }
      markdown += linked(textBlocks(String(source[index..<range.lowerBound])))
      let title = inline(String(source[bodyRange]))
      if let url = webURL(decodingEntities(in: String(source[hrefRange]))), !title.isEmpty {
        markdown += "[\(escaped(title))](\(url))"
      } else {
        markdown += escaped(title)
      }
      index = range.upperBound
    }
    markdown += linked(textBlocks(String(source[index...])))
    return paragraphs(markdown)
  }

  /// A single line of text from an HTML or caption fragment. Any markup between angle
  /// brackets is removed, including caption voice and timestamp tags.
  static func inline(_ fragment: String) -> String {
    let text = fragment.contains("<") ? replacing(anyTag, in: fragment, with: "") : fragment
    return decodingEntities(in: text).split(whereSeparator: \.isWhitespace).joined(
      separator: " ")
  }

  /// Removes comments and elements whose content isn't meant to be read.
  static func removingInvisibleContent(_ html: String) -> String {
    replacing(invisibleContent, in: html, with: "")
  }

  static func decodingEntities(in text: String) -> String {
    guard text.contains("&") else { return text }
    var result = ""
    var index = text.startIndex
    for match in entities.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
      guard let range = Range(match.range, in: text),
        let token = Range(match.range(at: 1), in: text),
        let value = entity(text[token])
      else { continue }
      result += text[index..<range.lowerBound]
      result += value
      index = range.upperBound
    }
    result += text[index...]
    return result
  }

  /// Text with block-level breaks as newlines and every tag removed.
  private static func textBlocks(_ html: String) -> String {
    var text = html
    if text.contains("<") {
      text = removingInvisibleContent(text)
      text = replacing(blockBreaks, in: text, with: "\n")
      text = replacing(tags, in: text, with: "")
    }
    return decodingEntities(in: text)
  }

  /// Collapses runs of spaces and separates non-empty lines with a blank line.
  private static func paragraphs(_ text: String) -> String {
    text.split(whereSeparator: \.isNewline).compactMap { line in
      let clean = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      return clean.isEmpty ? nil : clean
    }.joined(separator: "\n\n")
  }

  private static func mayHaveAddresses(_ text: String) -> Bool {
    text.localizedCaseInsensitiveContains("://") || text.localizedCaseInsensitiveContains("www.")
  }

  /// Escaped text with its web addresses as links. Markdown links a bare address by itself,
  /// but takes the escapes in it for part of the address. Only lines that have one are searched,
  /// as that takes much longer than the rest.
  private static func linked(_ text: String) -> String {
    text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .map { linkedLine(String($0)) }.joined(separator: "\n")
  }

  private static func linkedLine(_ text: String) -> String {
    guard mayHaveAddresses(text) else { return escaped(text) }
    var markdown = ""
    var index = text.startIndex
    for match in addresses.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
      guard let range = Range(match.range, in: text),
        let url = match.url.flatMap({ webURL($0.absoluteString) })
      else { continue }
      markdown += escaped(String(text[index..<range.lowerBound]))
      markdown += "[\(escaped(String(text[range])))](\(url))"
      index = range.upperBound
    }
    return markdown + escaped(String(text[index...]))
  }

  private static func escaped(_ text: String) -> String {
    var result = ""
    for character in text {
      if markdownSyntax.contains(character) { result.append("\\") }
      result.append(character)
    }
    return result
  }

  private static func webURL(_ value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
      scheme == "https" || scheme == "http", url.host != nil
    else { return nil }
    // Parentheses and spaces would end the Markdown link early.
    return url.absoluteString
      .replacingOccurrences(of: "(", with: "%28")
      .replacingOccurrences(of: ")", with: "%29")
      .replacingOccurrences(of: " ", with: "%20")
  }

  private static func replacing(
    _ expression: NSRegularExpression, in text: String, with value: String
  ) -> String {
    expression.stringByReplacingMatches(
      in: text, range: NSRange(text.startIndex..., in: text), withTemplate: value)
  }

  private static func entity(_ token: Substring) -> String? {
    if let value = namedEntities[String(token)] { return value }
    guard token.hasPrefix("#") else { return nil }
    let digits = token.dropFirst()
    let hex = digits.hasPrefix("x") || digits.hasPrefix("X")
    guard let value = UInt32(hex ? digits.dropFirst() : digits, radix: hex ? 16 : 10),
      let scalar = Unicode.Scalar(value), !CharacterSet.controlCharacters.contains(scalar)
    else { return nil }
    return String(scalar)
  }

  private static let invisibleContent = try! NSRegularExpression(
    pattern:
      #"(?is)<!--.*?-->|<(head|script|style|template|noscript|nav|footer)\b[^>]*>.*?</\1\s*>"#)
  private static let blockBreaks = try! NSRegularExpression(
    pattern: #"(?i)<(?:br\b|/(?:p|li|ul|ol|div|h[1-6]|blockquote)\b)[^>]*>"#)
  private static let tags = try! NSRegularExpression(pattern: #"</?[A-Za-z!][^<>]*>"#)
  private static let anyTag = try! NSRegularExpression(pattern: #"<[^<>]*>"#)
  private static let anchors = try! NSRegularExpression(
    pattern: #"(?is)<a\b[^>]*?\bhref\s*=\s*["']([^"']*)["'][^>]*>(.*?)</a\s*>"#)
  private static let addresses = try! NSDataDetector(
    types: NSTextCheckingResult.CheckingType.link.rawValue)
  private static let entities = try! NSRegularExpression(
    pattern: #"&(#(?:[xX][0-9A-Fa-f]{1,8}|[0-9]{1,10})|[a-zA-Z][a-zA-Z0-9]{1,31});"#)
  private static let markdownSyntax: Set<Character> = [
    "\\", "`", "*", "_", "[", "]", "<", ">", "#", "~",
  ]
  /// HTML's named characters that feeds use: the Latin-1 ones, as in "Caf&eacute;", and
  /// common punctuation and symbols. A no-break space reads as a space.
  private static let namedEntities: [String: String] = {
    // Latin-1's names, in order from U+00A0.
    let latin1 = """
      nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr \
      deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 \
      iquest Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave \
      Iacute Icirc Iuml ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute \
      Ucirc Uuml Yacute THORN szlig agrave aacute acirc atilde auml aring aelig ccedil egrave \
      eacute ecirc euml igrave iacute icirc iuml eth ntilde ograve oacute ocirc otilde ouml \
      divide oslash ugrave uacute ucirc uuml yacute thorn yuml
      """
    var names = [String: String]()
    for (offset, name) in latin1.split(separator: " ").enumerated() {
      names[String(name)] = String(Character(Unicode.Scalar(UInt8(0xA0 + offset))))
    }
    names.merge(
      [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ldquo": "“", "rdquo": "”", "lsquo": "‘", "rsquo": "’", "sbquo": "‚", "bdquo": "„",
        "lsaquo": "‹", "rsaquo": "›", "ndash": "–", "mdash": "—", "hellip": "…", "bull": "•",
        "dagger": "†", "Dagger": "‡", "permil": "‰", "prime": "′", "Prime": "″", "euro": "€",
        "trade": "™", "OElig": "Œ", "oelig": "œ", "Scaron": "Š", "scaron": "š", "Yuml": "Ÿ",
        "ensp": " ", "emsp": " ", "thinsp": " ", "lrm": "\u{200E}", "rlm": "\u{200F}",
      ], uniquingKeysWith: { _, named in named })
    return names
  }()
}
