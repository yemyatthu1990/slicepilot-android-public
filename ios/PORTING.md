# Porting SlicePilot to iOS

Option **A — native SwiftUI, shared C++ core** (the choice on 2026-11-23): keep the Android app
as it is, write the iOS app in SwiftUI, and share the one asset that is expensive to recreate —
the native slicer. Everything below is the work breakdown for that, from the Android tree as it
stands at v1.9.10 (43).

## Why this shape

| Android asset | Size | What iOS does with it |
| --- | --- | --- |
| `core/libslic3r` + `core/slic3r` + `core/deps_src` | 13M + 18M + 23M C++ | reused as-is, compiled for `arm64-apple-ios` |
| `android/native-build/build.sh` | NDK cross-build of Boost, CGAL, OpenCascade, OpenVDB, TBB, OpenSSL, qhull, nlopt, blosc, freetype, libpng, jpeg, expat | needs an iOS variant (Phase 1) |
| `core/jni/slice_jni.cpp` + `preview_parse.cpp` | ~80 KB | split into a platform-neutral core + two thin bindings (Phase 2) |
| `ui/*` + `MainActivity.kt` | ~19.3k Kotlin (Compose) | rewritten in SwiftUI (Phase 3–4) |
| `cloud/`, `model/`, `repo/`, services | ~11.3k Kotlin | rewritten in Swift (Phase 3–4) |
| `preview/` (OpenGL ES 3.0 renderer, 10 files) | ~2.0k Kotlin | Metal/SceneKit, or move the renderer into C++ and share it (Phase 6) |
| Android-only SDKs | Agora RTM+RTC, Firebase, CameraX+MLKit, HiveMQ MQTT, Netty, OkHttp | Agora iOS SDK, Firebase iOS SDK, AVFoundation+Vision, CocoaMQTT, URLSession (Phase 5) |

## Phases

**Phase 0 — toolchain and skeleton. Done.**
xtool 1.24.0 on Linux (Swift 6.4.3 + iOS 27.1 SDK, team `8BC4Z7G48G`) builds a SwiftUI app that
links a C++17 target, verified end-to-end including `std::string` → `String` bridging. `ios/`
holds the three-target skeleton (`SliceCore` C++, `SliceKit` Swift, `SlicePilot` SwiftUI app) and
`xtool dev build` produces `ios/xtool/SlicePilot.app`. `SliceCore` is a stub until Phase 2.

**Phase 1 — the C++ core for iOS. The real risk.**
Add `ios/native-build/` mirroring `android/native-build/build.sh` with the Xcode/Darwin toolchain
file, producing static libs for `arm64-apple-ios`. OpenCascade (40+ `TK*.a`) and Boost are the
deps most likely to need patching; OpenVDB and TBB need a threaded-runtime build. Gate the phase
on a CI job that builds the core and slices the cube fixture (the ~770 B cube from AGENTS.md)
before any further Swift is written — the whole port is reversible at this point, and becomes
expensive after it.

**Phase 2 — split the core, replace the stub.**
Move the logic in `core/jni/slice_jni.cpp` behind a platform-neutral API (the shape
already declared in `ios/Sources/SliceCore/include/slicepilot_core.hpp`), leaving JNI as a thin
binding. Callbacks cross the Swift boundary as C function pointers plus a context pointer. Then
`SliceEngine` returns real values and `NativeLib.kt` keeps its behaviour with a smaller surface.
Verify on Android with a **release** build (R8/JNI rule in AGENTS.md), not only `installDebug`.

**Phase 3 — design system.**
Port `ui/theme/Design.kt` + `ui/components/*` to SwiftUI (one component per shape, the rule v1.9.7
established), so the screens have something to be built from before the first screen is ported.

**Phase 4 — screens, in the order Android shipped them.**
Home → Printer (+ pairing sheet, controls sheet) → Files (+ G-code shelf) → Browse (4 providers,
the largest single file at 2,344 lines and the one that historically drifts) → Print setup →
Slice → Print screens. Each screen ships only when it matches the Android behaviour, and the
`YE3D` copy rule applies: user-facing text says *Centauri Carbon 2*.

**Phase 5 — platform integrations.**
Agora RTM/RTC for the camera (the Android SDKs have iOS equivalents but need SPM/CocoaPods wiring),
Firebase iOS SDK for analytics+Crashlytics, Google/Facebook federated login rebuilt as
`ASWebAuthenticationSession` + universal link (replacing the browser-tab + custom-scheme flow in
`CloudSocialLogin`), QR pairing on AVFoundation+Vision, MQTT via CocoaMQTT. The open design
question is background execution: Android keeps a long slice or print alive with foreground
services, iOS does not — a long slice either runs in the foreground or moves server-side.

**Phase 6 — 3D preview on Metal.**
Replace the GLES preview renderer. Preferred: port the vertex/index/part-tuple generation already
shared through `preview_parse.h` and write a Metal renderer; the alternative is keeping the
renderer in C++ and giving Android a GLES frontend later.

**Phase 7 — ship.**
Bundle id `world.yemyat.slicepilot` (already in `ios/xtool.yml`), App Store Connect app record, a
distribution certificate (the team has only a development cert today), TestFlight internal, then
App Store. Decide whether the public mirror stays `slicepilot-android-public` or gains a sibling
repo, and extend the release checklist in AGENTS.md to cover the iOS artefacts.

## Decisions still open

1. Bundle id: reuse `world.yemyat.slicepilot` (what `xtool.yml` says) or a separate iOS id.
2. Device for Phase 0–2 verification: `xtool devices` currently shows no iPhone attached.
3. Whether `ios/` lives in this repo (current) or the port gets its own repo, and how `knowledge/`
   covers two platforms (the verification ladder has Android-only levels).
4. ~~Where `src/libslic3r` moves when both platforms build it~~ **Answered 2026-11-23:** the repo is
   now `android/` + `ios/` + `core/`; everything C++ lives under `core/` (see `core/README.md`).
