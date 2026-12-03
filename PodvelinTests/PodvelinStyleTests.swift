import Foundation
import Testing

@testable import Podvelin

struct PodvelinStyleTests {
  /// A recent release reads as how long ago it was from the time given, not the clock's.
  @Test func releaseDateCountsFromTheGivenTime() {
    let then = Date(timeIntervalSince1970: 1_700_000_000)
    let threeDays: TimeInterval = 3 * 86_400 + 60
    #expect(
      PodvelinStyle.releaseDate(then, now: then.addingTimeInterval(threeDays))
        == PodvelinStyle.releaseDate(.now.addingTimeInterval(-threeDays)))
    #expect(PodvelinStyle.releaseDate(then, now: then.addingTimeInterval(threeDays)).contains("3"))
  }
}
