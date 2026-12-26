# COURA for iPhone

The iOS version of COURA, in progress.

- `core/`: a copy of coura-core, the Rust core shared with the Android app (crypto, Signal
  sessions, Nostr protocol, channels). Kept in step with the Android repository.
- `ios/`: the SwiftUI app. The Xcode project is generated from `ios/project.yml` with XcodeGen.
- `scripts/build-core.sh`: builds the core for iOS and generates its Swift binding.
- `.github/workflows/ios.yml`: builds the app on a Mac runner, runs it in the simulator and keeps
  a screenshot.

License: AGPL-3.0-or-later.
