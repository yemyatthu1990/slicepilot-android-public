# SlicePilot iOS

Native SwiftUI iOS & iPadOS app for SlicePilot, sharing the exact same C++ `libslic3r` engine (`src/libslic3r` + `deps_src`) as Android.

```text
ios/
  Package.swift                     SwiftPM targets (SliceCore, SliceKit, SlicePilot) + Agora 4.6.4/RTM 2.3.0 + Firebase
  project.yml                       XcodeGen spec for Xcode / App Store / TestFlight archiving
  ExportOptions.plist               App Store Connect automated upload options (team 8BC4Z7G48G)
  Info.plist                        App Store metadata, permissions, OAuth URL scheme, STL/3MF/OBJ/G-code document types
  PrivacyInfo.xcprivacy             Apple Required Reason API privacy manifest
  Assets.xcassets/                  1024x1024 opaque AppIcon
  xtool.yml                         Linux xtool build config (bundleID: world.yemyat.slicepilot)
  core/                             iOS C++ engine CMakeLists, arm64-apple-ios toolchain, and build-deps.sh (macOS & Linux)
  scripts/                          gen_build_secrets.py and bump_version.py
  Sources/SliceCore/                C++ boundary anchor linked against ios/core/build/libslice_core_ios.a
  Sources/SliceKit/                 Swift app logic (slicer bridge, cloud/LAN, model browser, Firebase telemetry, profiles)
  Sources/SlicePilot/               SwiftUI app (@main shell, Metal 3D viewports, all iPhone & iPad views)
```

## Build Secrets & Firebase Config

Generate the gitignored local secret configs from `secrets/` (optional — clean open-source checkouts compile and run with safe defaults when `secrets/` is absent):

```bash
python3 ios/scripts/gen_build_secrets.py
```

This writes:
- `ios/Sources/SliceKit/Resources/config/build-secrets.json` (from `secrets/build.properties`)
- `ios/GoogleService-Info.plist` and `ios/Sources/SliceKit/Resources/config/GoogleService-Info.plist` (from `secrets/GoogleService-Info.plist`, Firebase app `1:34598205043:ios:1bd7c60800177878c19c06`)

## Build on macOS (Xcode / App Store / TestFlight)

```bash
# 1. Build native C++ dependencies for arm64-apple-ios (cached in ios/core/prefix/ios-arm64)
ios/core/build-deps.sh all

# 2. Build libslice_core_ios.a
cmake -S ios/core -B ios/core/build -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE=ios/core/toolchain-arm64-apple-ios.cmake \
  -DSLICE_IOS_BUILD_DEPS=ON
cmake --build ios/core/build -j "$(sysctl -n hw.ncpu)"

# 3. Generate Xcode project and archive
cd ios && xcodegen generate
open SlicePilot.xcodeproj
```

Automated TestFlight builds run on GitHub Actions (`xcode-27`, version in `XCODE_VERSION`) via `.github/workflows/ios.yml` on `workflow_dispatch` or `ios-v*` tags. See `store_listing/ios_metadata.md` for App Store Connect metadata, App Review notes, and required GitHub Actions secrets (`ASC_API_KEY_ID`, `ASC_API_ISSUER_ID`, `ASC_API_KEY_P8_BASE64`).

## Build on Linux (`xtool`)

```bash
cd ios
xtool dev build                              # debug .app   -> ios/xtool/SlicePilot.app
xtool dev build --configuration release      # release .app -> ios/xtool/SlicePilot.app
```

For running on the Linux iOS simulator (`x86Sim`), see `docs/SIMULATOR.md`.

## Version Bumping

Keep `ios/Info.plist` and `ios/project.yml` in sync:

```bash
python3 ios/scripts/bump_version.py --version 1.0.0 --build 2
```
