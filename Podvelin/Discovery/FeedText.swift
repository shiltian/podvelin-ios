import Foundation

enum FeedText {
  private static let invisibleContent = try! NSRegularExpression(
    pattern: #"(?is)<(script|style)\b[^>]*>.*?</\1\s*>|<!--.*?-->"#)
  private static let paragraphBreaks = try! NSRegularExpression(
    pattern: #"(?i)<(?:br\b|/(?:p|li|ul|ol|div|h[1-6]|blockquote)\b)[^>]*>"#)
  private static let tags = try! NSRegularExpression(pattern: #"</?[A-Za-z][^>]*>"#)
  private static let entities = try! NSRegularExpression(
    pattern: #"&(#(?:[xX][0-9A-Fa-f]+|[0-9]+)|[a-zA-Z]+);"#)

  static func plain(_ source: String, limit: Int) -> String {
    var text = source
    if text.contains("<") {
      text = replacing(invisibleContent, in: text, with: "")
      text = replacing(paragraphBreaks, in: text, with: "\n")
      text = replacing(tags, in: text, with: "")
    }
    if text.contains("&") { text = decodingEntities(in: text) }
    return String(
      text.split(whereSeparator: \.isNewline).compactMap { line in
        let clean = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return clean.isEmpty ? nil : clean
      }.joined(separator: "\n\n").prefix(limit))
  }

  private static func replacing(
    _ expression: NSRegularExpression, in text: String, with value: String
  ) -> String {
    expression.stringByReplacingMatches(
      in: text, range: NSRange(text.startIndex..., in: text), withTemplate: value)
  }

  private static func decodingEntities(in text: String) -> String {
    let matches = entities.matches(in: text, range: NSRange(text.startIndex..., in: text))
    var result = ""
    var index = text.startIndex
    for match in matches {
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

  private static func entity(_ token: Substring) -> String? {
    switch token {
    case "amp": "&"
    case "apos": "'"
    case "rsquo": "’"
    case "lsquo": "‘"
    case "quot": "\""
    case "ldquo": "“"
    case "rdquo": "”"
    case "lt": "<"
    case "gt": ">"
    case "nbsp": " "
    case "ndash": "–"
    case "mdash": "—"
    case "hellip": "…"
    case "copy": "©"
    default: numericEntity(token)
    }
  }

  private static func numericEntity(_ token: Substring) -> String? {
    guard token.hasPrefix("#") else { return nil }
    let digits = token.dropFirst()
    let hex = digits.hasPrefix("x") || digits.hasPrefix("X")
    guard let value = UInt32(hex ? digits.dropFirst() : digits, radix: hex ? 16 : 10),
      let scalar = Unicode.Scalar(value), !CharacterSet.controlCharacters.contains(scalar)
    else { return nil }
    return String(scalar)
  }
}
