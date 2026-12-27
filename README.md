<p align="center">
  <img src="Podvelin/Resources/Assets.xcassets/AppIcon.appiconset/Podvelin.png" width="112" alt="Podvelin’s app icon">
</p>

<h1 align="center">Podvelin</h1>

<p align="center">
  A native podcast player for iPhone, iPad, and CarPlay.<br>
  No account, no ads, no analytics.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/iOS-27.0%2B-0B614F" alt="iOS 27.0 or later">
  <img src="https://img.shields.io/badge/Swift-6-F05138" alt="Swift 6">
  <img src="https://img.shields.io/badge/Xcode-27.2%2B-147EFB" alt="Xcode 27.2 or later">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT license"></a>
</p>

<p align="center">
  <img src="docs/images/home.png" width="240" alt="Home, with new episodes and episodes to continue">
  <img src="docs/images/show.png" width="240" alt="A show’s page, with its latest episode">
  <img src="docs/images/player.png" width="240" alt="The player">
</p>

## Features

- **Find shows.** Search Apple’s podcast directory, or follow any public feed by its address.
- **Pick up where you left off.** Every show and playlist keeps its own place.
- **Listen your way.** Play at 0.5× to 3×, turn quiet shows up and loud ones down, and set a sleep timer. Speed and volume gain can differ by show.
- **Keep listening when the signal drops.** Playback resumes by itself once the connection returns, and what you’ve already streamed doesn’t load again.
- **Download automatically.** Choose what each show downloads and how long it’s kept. Automatic downloads stay off cellular data and Low Data Mode.
- **Read along.** Open the publisher’s transcript, or have your iPhone make one. Tap a line to play from there.
- **Stay organized.** Queue episodes, build playlists, save favorites, and get notified of new ones.

## Build and run

You need Xcode 27.2 or later. Podvelin has no third-party dependencies.

```sh
git clone https://github.com/shiltian/podvelin-ios.git
cd podvelin-ios
open Podvelin.xcodeproj
```

Select the **Podvelin** scheme and a simulator with iOS 27 or later, then run.

### On your own device

In [`Config/Podvelin.xcconfig`](Config/Podvelin.xcconfig), set your own bundle identifier and team:

```
PRODUCT_BUNDLE_IDENTIFIER = com.example.Podvelin
CODE_SIGN_STYLE = Automatic
DEVELOPMENT_TEAM[sdk=iphoneos*] = YOUR_TEAM_ID
```

Then delete the `CODE_SIGN_IDENTITY`, `PROVISIONING_PROFILE_SPECIFIER`, and `CODE_SIGN_ENTITLEMENTS` lines.

The entitlements are only for CarPlay. To use it, [ask Apple for the CarPlay Audio entitlement](https://developer.apple.com/documentation/carplay/preparing-your-ios-app-for-carplay-development), then keep the `CODE_SIGN_ENTITLEMENTS` line and sign with a profile that includes it.

To install an optimized build from your checkout, select **Podvelin Release** in Xcode, choose your iPhone, and run. Xcode uses your development signing and launches the app without a debugger. Both schemes use Debug for **Test** and **Analyze**.

## Test

```sh
xcodebuild test -project Podvelin.xcodeproj -scheme Podvelin \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
```

Any simulator with iOS 27 or later works.

## How it’s built

Podvelin is written in Swift 6 with SwiftUI, SwiftData, and AVFoundation.

| Folder | What’s in it |
| --- | --- |
| [`Store`](Podvelin/Store) | The SwiftData schema, and saving feeds to it |
| [`Discovery`](Podvelin/Discovery) | Directory search, and loading and parsing feeds |
| [`Library`](Podvelin/Library) | Followed shows, saved episodes, playlists, and per-show settings |
| [`Playback`](Podvelin/Playback) | The player, the queue, and the Lock Screen controls |
| [`Streaming`](Podvelin/Streaming) | The cache that keeps what you stream and loads the next episode early |
| [`Downloads`](Podvelin/Downloads) | Background downloads, automatic downloads, and notifications |
| [`Transcript`](Podvelin/Transcript) | Publishers’ transcripts and ones made on the device |
| [`Artwork`](Podvelin/Artwork) | Loading and caching artwork |
| [`UI`](Podvelin/UI), [`CarPlay`](Podvelin/CarPlay) | What you see on iPhone, iPad, and in the car |

[How Podvelin behaves](docs/behavior.md) has the rules for playing, resuming, and listing
episodes, and where each comes from. `BehaviorTests` checks the main ones.

## Privacy

Your library and listening history are stored on your device, and transcripts Podvelin makes are made there too. Podvelin connects only to:

- **Apple**, to search its podcast directory and to download speech models
- **The podcasts’ own servers**, for feeds, artwork, transcripts, and episodes. As with any podcast app, they and the services they use can see those requests.

## Contributing

Bug reports and pull requests are welcome. Before you open a pull request, run the tests and format your changes:

```sh
swift format --in-place --recursive Podvelin PodvelinTests
```

## License

Podvelin is available under the [MIT license](LICENSE).

---

<sub>Podvelin isn’t affiliated with Apple. The screenshots show NASA’s podcasts. NASA doesn’t endorse Podvelin.</sub>
