# How Podvelin behaves

These are the rules for playing, resuming, and listing episodes. Podvelin follows Apple Podcasts
on iOS 27, and adds a few rules of its own. When code and this page disagree, one of them is a
bug. To change a rule, change it here, in the code named, and in its test.

Each rule says where it comes from:

- **Apple**: an Apple page says so. The number links to the [source](#sources).
- **Apple's app**: seen in Apple Podcasts itself, not on a page.
- **Press**: only an article describes it.
- **Inferred**: it follows from an Apple rule, but no Apple page says it.
- **Podvelin**: our own choice.

## Words

| Word | Meaning | In code |
| --- | --- | --- |
| Started | Its position is past 0:00 | `progress > 0` |
| Played | It finished, or you marked it played | `Episode.isPlayed` |
| Done | A show or playlist has nothing left to play of it | `Episode.isDone(in:)` |
| Place | The episode a show or playlist is at, and the position in it | `PlaybackQueue.resumePoint(for:)` |
| Plays from its latest | An episodic show whose playback order is newest first | `Show.playsFromLatest(in:)` |
| Plays in sequence | Any other show | |

## Played

| Rule | From |
| --- | --- |
| Finishing an episode makes it played and clears its position. | Podvelin |
| A show is done with every played episode. A playlist is done only with ones you marked played, so it keeps its place in an episode you finished elsewhere. | Podvelin |
| Listening to a played episode again makes it unplayed. | Podvelin |
| Marking an episode, played or unplayed, starts it over everywhere. | Apple's app |
| Marking a whole show unplayed doesn't change episodes you're partway through. | Podvelin |
| Marking the loaded episode played moves the player on, as if it had finished. | Podvelin |
| Marking an episode played takes it out of the queue. You can queue it again to hear it again. | Apple's app; queueing it again is ours |
| Marking an episode unplayed keeps it in the queue. | Apple [1] |

## A show's Play button

The first row that applies decides both the button's title and the episode it plays.

| When | Title | Plays | From |
| --- | --- | --- | --- |
| Its place is started | Resume | The place | Press [4] |
| It plays in sequence and has a place | Resume | The place | Podvelin |
| You don't follow it, and its trailer is unplayed | Trailer | The trailer | Apple [3] for the trailer |
| It plays from its latest, and that's unplayed | Latest Episode | The latest | Apple [2] [3] |
| It's serial, and plays oldest first | Play | The first unplayed episode from the start of the latest season | Apple [3] for the season |
| Anything else | Play | The first unplayed episode in its order | Podvelin |

- When every episode is played, it starts where it would if none were.
- While a show plays or is loading, its button controls the player.
- CarPlay starts the same episode, but its title is always Resume or Play.

## A playlist's Play button

It resumes its place, or plays the first episode it isn't done with. (Podvelin)

## What plays next

| Rule | From |
| --- | --- |
| Queued episodes play first, then the show or playlist goes on. | Apple [5] |
| A show goes on in its playback order. | Apple [6] |
| A show goes on through the list you started it from: every episode with All Episodes, played or not, and only unplayed or downloaded ones with those filters. | Apple's app |
| The Saved filter works the same way. | Podvelin |
| Changing the filter while a show plays doesn't change what plays next. | Apple's app |
| Resuming a show keeps the list it started from. Starting it at another episode uses its filter then. | Podvelin |
| A playlist is a list too: it goes on through everything in it, in its playback order, played or not. | Podvelin |
| A show or playlist passes over episodes that already played from the queue. | Podvelin |
| Playing something else keeps the queue. | Apple's app |
| Play Next puts an episode first in the queue. Add to Queue puts it last. | Apple [1] [2] |
| A show's Play Next queues its latest unplayed episode when it plays from its latest. | Apple [1] says "latest episode"; unplayed is ours |
| A show that plays in sequence queues what its Play starts, or the episode after that when it's already playing. | Podvelin |

## Lists

| List | What's in it | From |
| --- | --- | --- |
| New Episodes | Each followed show's latest episode, unplayed and not started, from the last 30 days | Apple [1]; "not started" and 30 days are ours |
| Continue Playing | Episodes you've started and not finished, and the one in the player, except ones you removed | Apple [1]; the one in the player is ours |
| History | Episodes you listened to or marked played from their own menu, most recent first | Podvelin |

- Once started, an episode is in Continue Playing and not in New Episodes.
- Home's Recently Played is the start of History, without the episodes on Home's Continue
  Playing shelf. (Podvelin)
- Remove from Continue Playing only takes an episode off the list, until you play it again. It
  keeps its position, so Play resumes it, and it doesn't go back to New Episodes. If it's paused
  in the player, it stays there. (Apple's app; no Apple page says it)
- Marking an episode unplayed, or a whole show played, doesn't change History. (Podvelin)
- Removing an episode from History keeps its position. Playing it again brings it back. (Podvelin)

## Downloads

- With Remove Played Downloads on, an automatic download is removed 24 hours after its episode
  was played. It stays while the episode is saved, queued, in the player, or partway through in a
  show or playlist. (Apple has the setting; the 24 hours and the exceptions are ours.)

## Apple Watch

- The watch opens on Home, and its Back button leads to Library and Search, as on Apple Podcasts [7][8]. Home
  lists what you're in the middle of, then the iPhone's New Episodes. Library has Up Next
  (Podvelin), Saved, Downloaded, Latest Episodes, and Shows.
- Search and show pages work without the iPhone: the watch searches the directory and reads feeds
  itself, and lists up to 100 of a show's episodes. Search finds shows, not episodes.
- What you save, follow, or play on the watch reaches the iPhone when the two connect. For an
  episode it doesn't know, the iPhone first loads the show, without following it.
- An episode plays from its download, or else streams.
- The iPhone sends up to 5 episodes of Continue Playing, 10 of the queue, and 20 of each other
  list, without video and HLS. The first 8 of Continue Playing and the queue download by
  themselves. (Podvelin; Apple's app has settings for how many [7])
- Downloads that start by themselves don't use cellular. Ones you ask for can. (Podvelin; Apple's
  app has a setting [7])
- An automatic download is removed once its episode leaves those lists, and one you asked for once
  you finish it. One you remove doesn't download by itself again while it's listed.
- After an episode, the watch goes on to the queue's next one that's downloaded.
- Where you got to goes to the iPhone when playback starts, stops, or moves to another episode, or
  once the two reconnect. The latest listening wins, on either one. An episode that plays on the
  iPhone at that moment stays where it is there.
- The watch has no volume boost or transcripts.

## Known differences from Apple Podcasts

- Apple starts a serial show marked complete at its first season [3]. Podvelin doesn't read that
  mark, and starts at the latest season.
- Podvelin has no chapters.

## Sources

Read in December 2026.

1. [Choose which episodes play next in Podcasts on Mac](https://support.apple.com/guide/podcasts/choose-which-episodes-play-next-pod64adbf9aa/mac),
   and [Choose show and episode settings](https://support.apple.com/guide/podcasts/choose-show-and-episode-settings-pod48cadb787/mac).
   These describe the Mac app.
2. [Play shows in Apple Podcasts on iPhone and iPad](https://support.apple.com/en-us/118668)
3. [Best practices for episode numbering](https://podcasters.apple.com/864-best-practices-for-episode-numbering)
4. [Gadget Hacks on iOS 14.5](https://ios.gadgethacks.com/how-to/ios-14-5-updated-apple-podcasts-with-16-features-changes-youll-definitely-use-your-iphone-0384574/)
5. [Play podcasts on iPhone](https://support.apple.com/guide/iphone/iph3a22707a5/ios)
6. [Organize your podcast library on iPhone](https://support.apple.com/guide/iphone/organize-your-podcast-library-iph4003ecb12/ios)
7. [Play podcasts on Apple Watch](https://support.apple.com/guide/watch/podcasts-apd3f8c073e3/watchos)
8. [Apple Podcasts on the App Store](https://apps.apple.com/us/app/apple-podcasts/id525463029?platform=watch), whose Apple Watch screenshots show watchOS 27
