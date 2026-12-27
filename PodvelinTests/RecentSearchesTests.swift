import Testing

@testable import Podvelin

struct RecentSearchesTests {
  /// Searching for a term again moves it first, however it's capitalized, and the oldest terms
  /// leave. The terms survive being stored.
  @Test func latestTermsComeFirst() {
    var recent = RecentSearches()
    for number in 1...11 { recent.add("term \(number)") }
    #expect(recent.terms.count == 10 && recent.terms.last == "term 2")
    recent.add("Term 5")
    #expect(recent.terms.count == 10 && recent.terms.first == "Term 5")
    #expect(!recent.terms.contains("term 5"))
    #expect(RecentSearches(rawValue: recent.rawValue) == recent)
  }
}
