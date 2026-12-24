# Contributing to Herdway

Herdway is a native macOS app written in Swift 6 (SwiftUI + AppKit) targeting macOS 14.5 or later. We test source builds with Xcode 27.1. Check out the three companion Swift packages (`MemoPier`, `MCPTare` and `QuotaPier`) beside `Herdway`.

```text
parent-dir/
├── Herdway/
├── MemoPier/
├── MCPTare/
└── QuotaPier/
```

## Build and test

```sh
python3 ../MemoPier/tools/prepare-build.py
xcodebuild -project Herdway.xcodeproj -scheme Herdway -configuration Release build
xcodebuild -project Herdway.xcodeproj -scheme Herdway -destination 'platform=macOS' \
  -parallel-testing-enabled NO test \
  -skip-testing:HerdwayTests/SmokeTests -skip-testing:HerdwayTests/BenchTests
```

If you modify `project.yml` or add Swift source files, regenerate the Xcode project with `xcodegen generate`.

To run the Python tooling regression suites:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -B tools/test_memory_release.py
PYTHONDONTWRITEBYTECODE=1 python3 -B tools/distribution_check.py
PYTHONDONTWRITEBYTECODE=1 python3 -B tools/test_package_github_release.py
PYTHONDONTWRITEBYTECODE=1 python3 -B tools/test_sync_l10n.py
PYTHONDONTWRITEBYTECODE=1 python3 -B tools/test_install.py
PYTHONDONTWRITEBYTECODE=1 python3 -B tools/test_promote_release.py
PYTHONDONTWRITEBYTECODE=1 python3 -B tools/test_clean_test_defaults.py
PYTHONDONTWRITEBYTECODE=1 python3 -B tools/test_file_edit_coverage_probe.py
```

## Guidelines

- Keep the macOS 14.5 deployment target and Swift 6 strict concurrency clean (zero compiler warnings).
- Use `TestDefaults.make("family")` inside `.sandboxedWrites` Swift Testing suites (or `TestDefaults.make("family", in: self)` in XCTest) so tests never leave preference files behind.
- Keep `HerdwayShared` utility files in sync with `MemoPier` (`sh ../MemoPier/tools/check-herdway-drift.sh ../Herdway`).
- Never include live transcripts, real credentials, personal paths, or private project names in tests, fixtures, or pull requests.
- Keep every configuration write previewed, backed up, atomic, and restricted to supported agent switches.
- Report security issues privately via [SECURITY.md](SECURITY.md).
