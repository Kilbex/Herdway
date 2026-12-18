# Herdway project guidance

Herdway is a Swift 6 / SwiftUI + AppKit macOS app targeting macOS 14.5. Keep that deployment target and the existing native architecture.

Herdway builds alongside its sibling Swift packages (`../MemoPier`, `../MCPTare`, `../QuotaPier`). Keep any local helper files out of the application bundle. Regenerate `Herdway.xcodeproj` with `xcodegen generate` after changing `project.yml` or adding Swift files.

Run fixture tests excluding `SmokeTests` and `BenchTests` unless real-home reads or live MCP execution are specifically part of the validation. Use temporary build/test copies outside protected folders if macOS interferes with the test host.

For changes to Projects or shared split-pane sizing, run `tools/projects_layout_test.sh`. This native layout regression checks row alignment after navigation and data publication at both window widths; it is also included in the regular fixture suite.

When installing Herdway locally, use `tools/install.sh --restart`. It asks a running copy to quit cleanly, restores and reopens the previous copy on installation failure, and opens the installed copy after success.

Use `TestDefaults.make("family")` inside `.sandboxedWrites` Swift Testing suites (or `TestDefaults.make("family", in: self)` in XCTest). Its teardown removes both the persistent domain and any remaining preferences plist. Never create a disk-backed test suite directly.
