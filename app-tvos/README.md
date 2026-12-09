# Homecast for Apple TV

One job: keep a home's Homecast tiles connected in Apple Home.

A home's tiles reach the Apple Home app through a HomeKit bridge. When that bridge is hosted somewhere
other than the house, it cannot announce itself on the home's network, and a home hub that loses it may
not find it again by itself. Something in the house has to say where it is. An Apple TV is always in the
house, so this app does it.

## What it does

- Finds Homecast's bridge among the accessories of the home it is in, and reads its serial number.
- Asks Homecast what should be announced for that serial (`GET /rest/apple-home/announcement/{serial}`).
  The answer is only what the bridge would broadcast anyway. **There is no sign-in.**
- Announces it when the home cannot reach the bridge, while the app is open.
- Registers to be woken (`POST /rest/apple-home/announcer`), and announces when a background push arrives.

The announcer itself is the main app's file (`app-ios-macos/Sources/Server/AppleHomeAnnouncer.swift`),
compiled into both.

## What is not known yet

- **Whether a background push reliably wakes it.** Apple delivers them when it chooses, not to an app the
  person has quit, and gives a woken app about thirty seconds. Never tried on a real Apple TV.
- Whether the home hub hears an announcement made by an app running on the hub itself.
- It has no app icon or top-shelf image yet, which the App Store requires.

## Building

```bash
xcodebuild -project HomecastTV.xcodeproj -target HomecastTV -sdk appletvos \
  -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

To point it at another server: `defaults write cloud.homecast.tv apiBase https://staging.api.homecast.cloud`.
