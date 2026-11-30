# Podvelin

Podvelin is a native iPhone podcast player with Home, Library, and Search. It uses public podcast directory and RSS feeds, and keeps follows, saved episodes, playlists, per-context playback progress, downloads, and cached transcripts on the device.

## Run in Xcode

Open [Podvelin.xcodeproj](Podvelin.xcodeproj) in Xcode 27.2 or later, select the **Podvelin** scheme, and run on an iPhone or simulator with iOS 27.0 or later. Select a development team for the Podvelin target when running on your iPhone.

```sh
xcodebuild -project Podvelin.xcodeproj -scheme Podvelin \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/podvelin-build \
  CODE_SIGNING_ALLOWED=NO build
```

## Test CarPlay

Request Apple's CarPlay Audio entitlement for the team that signs `me.tianshilei.Podvelin`. After approval, enable CarPlay Audio for the App ID, refresh the development provisioning profile, and set `PODVELIN_DEVICE_ENTITLEMENTS` to `Config/PodvelinCarPlay.entitlements` in the device build settings. [Apple's provisioning guide](https://developer.apple.com/documentation/carplay/preparing-your-ios-app-for-carplay-development)

Install the signed build on an iPhone connected to your Mac by USB. Select the iPhone in Xcode's Device Hub, then choose **Device → CarPlay Simulator**. Verify that Podvelin appears, a downloaded episode plays with the iPhone locked, skip and Up Next work, and the iPhone shows the same current episode and progress. [Apple's CarPlay Simulator guide](https://developer.apple.com/documentation/carplay/testing-your-app-in-carplay-simulator)

## Playback and transcripts

Podvelin uses AVPlayer with the iOS 27 audio tap for supported HLS media and a track tap for progressive audio. The gain control reports when the route or media cannot apply gain. AirPlay playback remains available with episode gain disabled.

Search supports public directory queries and opening a publisher’s HTTPS feed. Publisher transcripts can be cached for offline reading. On supported iPhones, you can also generate a transcript from a downloaded episode using Apple Speech.

The [research and playback lab](.agents/README.md) contain the device measurements, app requirements, and remaining release gates. The lab is a separate target.

## Format Swift

```sh
swift format format --in-place --recursive Podvelin .agents/spikes/playback
```
