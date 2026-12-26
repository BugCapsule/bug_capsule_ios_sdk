# Working on the iOS SDK

For maintainers of this repository. App developers want the
[README](../README.md) instead.

## Build and test

```bash
swift build
swift test                                    # macOS host: core, conformance, network, outbox, replay, monitoring
swift test -c release -Xswiftc -enable-testing --filter ReplayProtocolTests/testGate   # a release build cannot arm replay
xcodebuild test -scheme BugCapsule-Package -destination 'platform=iOS Simulator,name=iPhone 18 Pro'  # same suite + UIKit tests on iOS
cd Examples/Demo && xcodebuild build-for-testing -project BugCapsuleDemo.xcodeproj -scheme BugCapsuleDemo \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
```

The demo project is generated from `Examples/Demo/project.yml` with XcodeGen
(`xcodegen generate`); the generated project is checked in.

## Public API compatibility

`swift package diagnose-api-breaking-changes <base-ref> --products BugCapsule`
compares the macOS build, so declarations inside `#if canImport(UIKit)`
(`BugCapsuleExperience.mask(_:)`, the SwiftUI modifiers, `BugCapsuleWindow`)
are not checked. For the iOS symbols, build both trees for the simulator and
diff their API dumps with `swift-api-digester`:

```bash
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
# In a clean export of the base ref (`git archive <base-ref> | tar -x -C <dir>`) and in this tree:
xcodebuild build -scheme BugCapsule-Package -destination 'generic/platform=iOS Simulator' -derivedDataPath <dd>
P=<dd>/Build/Products/Debug-iphonesimulator
M=<dd>/Build/Intermediates.noindex/GeneratedModuleMaps-iphonesimulator/BugCapsuleCrash.modulemap
xcrun swift-api-digester -dump-sdk -module BugCapsule -I $P -F $P -Xcc -fmodule-map-file=$M \
  -sdk $SDK -target arm64-apple-ios15.0-simulator -o api-<base|head>.json
xcrun swift-api-digester -diagnose-sdk -input-paths api-base.json -input-paths api-head.json -o api-diff.txt
```

Every section of `api-diff.txt` must be empty (removed, renamed or type-changed
declarations break apps).

## Experience Analytics privacy vectors

`Sources/BugCapsule/Experience/ExperiencePrivacy.swift` ports the backend's
canonical normalizer (`bug_capsule_backend/src/experience/privacy.ts`).
`test-fixtures/experience/privacy-vectors.json` is a byte-for-byte copy of the
backend's `test/fixtures/experience/privacy-vectors.json`.
`ExperiencePrivacyVectorsTests` runs every vector, and its sync test fails when
the copy differs from a sibling backend checkout. When the backend changes the
rules or the vectors, copy the file again and update the port until the tests
pass.

## Shared fixtures

`spec-fixtures/` is a copy of the Flutter SDK's `spec/fixtures`. Re-sync with
`tool/sync_spec.sh` in
[bug_capsule_flutter_sdk](https://github.com/BugCapsule/bug_capsule_flutter_sdk),
with both repositories checked out side by side. `FixtureTests` fails when the
copy differs from a sibling checkout. `capsule-v2/` (interaction
dependencies) is part of the copy.

## Release procedure

SwiftPM is distributed by git tag; there is nothing to upload.

1. Update `sdkVersion` in `Sources/BugCapsule/Runtime/Session.swift` and the
   version in the README; sync `spec-fixtures`.
2. Run the test commands above and an end-to-end replay of the demo
   (`bugcapsule run` / `verify`).
3. Tag `vX.Y.Z` (semantic versioning) and push the tag. Publish release notes
   listing capability changes.
4. Binary distribution is not needed (source package, no dependencies). An
   XCFramework could be produced with `xcodebuild archive` +
   `-create-xcframework` if a closed-source build is ever required.

Validation evidence for past releases: [release-readiness.md](release-readiness.md).
