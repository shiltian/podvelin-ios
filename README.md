# Podvelin

Podvelin is a native iPhone and iPad podcast player with Home, Library, and Search. It uses public podcast directory and RSS feeds, and keeps follows, saved episodes, playlists, per-context playback progress, downloads, and cached transcripts on the device.

## Run in Xcode

Open [Podvelin.xcodeproj](Podvelin.xcodeproj) in Xcode 27.2 or later, select the **Podvelin** scheme, and run on an iPhone or simulator with iOS 27.0 or later. Select a development team for the Podvelin target when running on your iPhone.

```sh
xcodebuild -project Podvelin.xcodeproj -scheme Podvelin \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/podvelin-build \
  CODE_SIGNING_ALLOWED=NO build
```

## Test

```sh
xcodebuild test -project Podvelin.xcodeproj -scheme Podvelin \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro Max'
```

The PodvelinTests target uses Swift Testing. It covers playback contexts and queues, the SwiftData store, feed parsing and identity, automatic download rules, settings, and HTML text handling.

## Code structure

| Folder | Responsibility |
| --- | --- |
| `Store` | The SwiftData schema (`Show`, `Episode`, `Playlist`, `PlaylistItem`, `PlaybackContextRecord`, `Download`, `FeedAlias`), the container, and feed ingestion, which parses and compares feeds and adds new episodes off the main thread, and applies changes to stored records in the main context. Every screen, the player, CarPlay, and downloads read the same records. |
| `Discovery` | Apple directory search, the HTTPS feed client and parser, and HTML-to-text conversion. |
| `Library` | Follows, saves, playlists, played state, and per-show settings resolved against the app's settings. |
| `Playback` | `PlaybackQueue` owns each context's saved place and continuation. `PlaybackController` loads and plays the current episode through `PodcastAudioEngine` and the gain tap. |
| `Streaming` | The cache that keeps what episodes stream, so each streams once until it's played, and loads the start of the next one before the playing one ends. |
| `Downloads` | Background transfers and automatic download rules. |
| `UI`, `CarPlay`, `Transcript`, `Artwork` | Screens, the CarPlay interface, transcripts, and the artwork cache. |

App-wide settings live in **Settings → Apps → Podvelin** and apply when you return to the app. Per-show settings are in each show's menu.

## Test CarPlay

Builds sign with `Config/PodvelinCarPlay.entitlements`, which requests Apple's CarPlay Audio entitlement. iOS lists Podvelin in CarPlay only when the signed app has it, so the `Podvelin iOS` provisioning profile must include CarPlay Audio for `me.tianshilei.Podvelin`. [Apple's provisioning guide](https://developer.apple.com/documentation/carplay/preparing-your-ios-app-for-carplay-development)

Install the signed build on an iPhone connected to your Mac by USB. Select the iPhone in Xcode's Device Hub, then choose **Device → CarPlay Simulator**. Verify that Podvelin appears, a downloaded episode plays with the iPhone locked, skip and Up Next work, and the iPhone shows the same current episode and progress. [Apple's CarPlay Simulator guide](https://developer.apple.com/documentation/carplay/testing-your-app-in-carplay-simulator)

## Playback and transcripts

Podvelin uses AVPlayer with the iOS 27 audio tap for supported HLS media and a track tap for progressive audio. The gain control reports when the route or media cannot apply gain. AirPlay playback remains available with episode gain disabled.

Search supports public directory queries and opening a publisher’s HTTPS feed. Publisher transcripts can be cached for offline reading. On supported iPhones, you can also generate a transcript of an episode with Apple Speech, streamed or downloaded. Turn on Automatic Transcripts in Settings or for a show to transcribe episodes as they play.

The [research and playback lab](.agents/README.md) contain the device measurements, app requirements, and remaining release gates. The lab is a separate target.

## Format Swift

```sh
swift format format --in-place --recursive Podvelin .agents/spikes/playback
```
