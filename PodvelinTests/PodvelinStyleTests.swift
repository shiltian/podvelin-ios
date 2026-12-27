import Foundation
import Testing

@testable import Podvelin

struct PodvelinStyleTests {
  @Test func releaseShelfFitsWholeCardsInWideWindows() {
    for (available, count) in [(CGFloat(992), 3), (CGFloat(1_336), 4)] {
      let width = HomeEpisodeScope.newEpisodes.cardWidth(available: available, accessible: false)
      let total = CGFloat(count) * width + CGFloat(count - 1) * HomeEpisodeScope.spacing
      #expect(abs(total - available) < 0.01)
    }
  }

  @Test func shelvesAdaptToNarrowWindowsAndLargerText() {
    for scope in [HomeEpisodeScope.newEpisodes, .continuePlaying, .recentlyPlayed] {
      #expect(scope.cardWidth(available: 335, accessible: false) < 335)
      #expect(scope.cardWidth(available: 335, accessible: true) == 335)
      #expect(scope.cardWidth(available: 992, accessible: true) == 420)
    }
  }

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
