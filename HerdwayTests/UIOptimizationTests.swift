import AppKit
import SwiftUI
import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct UIOptimizationTests {
    /// Full-sort oracle preserves the pre-optimization ranking, including source order for equal titles.
    private func reference(_ items: [PaletteItem], query: String, kind: PaletteItem.Kind) -> [String] {
        let words = PaletteCatalog.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        return items.filter { $0.kind == kind }.compactMap { item -> (PaletteItem, Int)? in
            PaletteCatalog.score(item, words: words).map { (item, PaletteCatalog.rank(item, score: $0)) }
        }.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            let left = a.0.recency ?? .distantPast, right = b.0.recency ?? .distantPast
            if left != right { return left > right }
            return a.0.title.localizedStandardCompare(b.0.title) == .orderedAscending
        }.prefix(kind.limit).map { $0.0.id }
    }

    @Test func boundedRankingPreservesEveryGroupAndMatchCount() {
        let kinds: [PaletteItem.Kind] = [.project, .session, .skill, .server]
        let items = (0..<2_000).map { i in
            PaletteItem(id: "row-\(i)", kind: kinds[i % kinds.count],
                        title: ["Café review", "Review session \(i % 17)", "A review", "Unrelated"][i % 4],
                        subtitle: "prompt review context", symbol: "folder", target: .session(id: "\(i)"),
                        recency: i % 5 == 0 ? nil : Date(timeIntervalSince1970: Double(i % 11)), demoted: i % 7 == 0)
        }
        let catalog = PaletteCatalog(items: items)
        for query in ["review", "cafe", "rvw", "review context", "no-result"] {
            let sections = catalog.search(query)
            for kind in kinds {
                let actual = sections.first { $0.kind == kind }
                #expect((actual?.items.map(\.id) ?? []) == reference(items, query: query, kind: kind))
                let words = PaletteCatalog.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
                let matched = items.filter { $0.kind == kind && PaletteCatalog.score($0, words: words) != nil }.count
                #expect((actual?.matched ?? 0) == matched)
                #expect((actual?.items.count ?? 0) <= kind.limit)
            }
        }
    }

    @Test func recentConversationsKeepDateAndIDOrdering() {
        let catalog = UIOptimizationResourceTests.catalog(count: 1_200)
        let expected = catalog.items.sorted {
            if $0.recency != $1.recency { return ($0.recency ?? .distantPast) > ($1.recency ?? .distantPast) }
            return $0.id < $1.id
        }.prefix(3).map(\.id)
        #expect(catalog.search("").first?.items.map(\.id) == expected)
        #expect(catalog.search("   ").first?.items.map(\.id) == expected)
    }

    @MainActor @Test func selectionReusesSearchButNewInputInvalidatesIt() {
        let memo = PaletteSearchMemo()
        var catalog = UIOptimizationResourceTests.catalog(count: 600)
        let result = memo.search("session", in: catalog)
        for _ in 0..<100 { #expect(memo.search("session", in: catalog) == result) }
        #expect(memo.computations == 1)
        _ = memo.search("no match", in: catalog)
        #expect(memo.computations == 2)
        catalog.items = []
        #expect(memo.search("session", in: catalog).allSatisfy { $0.kind == .destination })
        #expect(memo.computations == 3)
    }

    @Test func paletteScopesBrowseWithoutAQueryAndKeepAccurateLimits() throws {
        let projects = (0..<12).map { index in
            PaletteItem(id: "project/\(index)", kind: .project, title: "Workspace \(index)", subtitle: "/work/\(index)",
                        symbol: "folder", target: .project(path: "/work/\(index)"),
                        recency: Date(timeIntervalSince1970: Double(index)))
        }
        let sessions = (0..<12).map { index in
            PaletteItem(id: "session/\(index)", kind: .session, title: "Workspace conversation \(index)", subtitle: "Claude",
                        symbol: "text.bubble", target: .session(id: "\(index)"),
                        recency: Date(timeIntervalSince1970: Double(index)))
        }
        let catalog = PaletteCatalog(items: PaletteCatalog.destinations + PaletteCatalog.commands + projects + sessions)
        for query in ["", "  ", "workspace"] {
            let found = catalog.search(query, scope: .projects)
            #expect(found.count == 1)
            let group = try #require(found.first)
            #expect(group.kind == .project && group.matched == 12)
            #expect(group.items.map(\.id) == ["project/11", "project/10", "project/9", "project/8", "project/7"])
            let conversations = catalog.search(query, scope: .sessions)
            #expect(conversations.map(\.kind) == [.session])
            #expect(conversations.first?.items.count == PaletteItem.Kind.session.limit)
            #expect(conversations.first?.matched == 12)
        }
        #expect(catalog.search("workspace", scope: .capabilities).isEmpty)
        #expect(catalog.search("", scope: .capabilities).isEmpty, "Empty scopes must not fall back to unrelated destinations")
        #expect(catalog.search("", scope: .actions).map(\.kind) == [.destination, .command])
        #expect(catalog.search("", scope: .all).first?.items.count == 3, "Everything retains its recent-conversation entry point")
    }

    @MainActor @Test func changingPaletteScopeInvalidatesTheMemoWithoutLosingTheQuery() {
        let memo = PaletteSearchMemo()
        let catalog = PaletteCatalog(items: PaletteCatalog.destinations + PaletteCatalog.commands + [
            PaletteItem(id: "server/1", kind: .server, title: "Workspace", subtitle: "MCP", symbol: "server.rack", target: .server(id: "1")),
            PaletteItem(id: "skill/1", kind: .skill, title: "Workspace", subtitle: "Skill", symbol: "sparkle", target: .skill(id: "1")),
            PaletteItem(id: "agent/1", kind: .agent, title: "Workspace", subtitle: "Agent", symbol: "cpu", target: .agent(.claude)),
        ])
        let all = memo.search("workspace", in: catalog)
        #expect(!all.isEmpty)
        #expect(memo.search("workspace", in: catalog, scope: .projects).isEmpty)
        let capabilities = memo.search("workspace", in: catalog, scope: .capabilities)
        #expect(Set(capabilities.map(\.kind)) == [.skill, .server, .agent])
        #expect(memo.computations == 3)
        for _ in 0..<20 { #expect(memo.search("workspace", in: catalog, scope: .capabilities) == capabilities) }
        #expect(memo.computations == 3)
        #expect(memo.search("workspace", in: catalog) == all)
        #expect(memo.computations == 4)
    }

    @Test func sessionPreviewsDistinguishNamesakesAndOnlyOfferRecordedFinderLocations() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        var first = ActivityFixtures.record("east", at: now, project: "/work/east/orbit")
        first.title = "Review the launch"
        first.firstPrompt = "Check the\n  new launch sequence. " + String(repeating: "x", count: 220)
        first.transcriptPath = "/fixture/east.jsonl"
        var second = first
        second.sessionId = "west"
        second.projectPath = "/work/west/orbit"
        second.firstPrompt = second.title
        second.transcriptPath = "db:unidentified:west"
        let index = [first.id: first, second.id: second]
        let catalog = PaletteCatalog.build(inventory: Inventory(), sessions: [first, second])
        let matches = catalog.search("Review the launch", scope: .sessions).flatMap(\.items)
        let previews = matches.map { PalettePreviewContent(item: $0, sessionByID: { index[$0] }) }
        #expect(previews.count == 2)
        let east = try #require(previews.first { $0.path == first.projectPath })
        let west = try #require(previews.first { $0.path == second.projectPath })
        let excerpt = try #require(east.prompt)
        #expect(excerpt.hasPrefix("Check the new launch sequence.") && excerpt.hasSuffix("…"))
        #expect(excerpt.count <= 161)
        #expect(east.finderLocation?.path == first.transcriptPath)
        #expect(west.prompt == nil && west.finderLocation == nil)
    }

    private func key(path: String = "/fixture/session.jsonl") -> TimelineCacheKey {
        TimelineCacheKey(parserVersion: 1, builtBy: "current", path: path, size: 10, modified: 1,
                         recordID: "claude|fixture", agent: .claude, contextWindow: nil, model: nil,
                         calibration: "", metadata: "")
    }

    @Test func cacheReadsHeadersAcrossChunksAndAcceptsAnExactByteLimit() throws {
        let cacheKey = key(path: "/" + String(repeating: "x", count: 12_000))
        let timeline = SessionTimeline(recordID: cacheKey.recordID, agent: .claude)
        let encoded = try #require(TimelineCache.encode(timeline, key: cacheKey))
        var cache = TimelineCache(directory: TestSandbox.tempDirectory("timeline-header-chunks"))
        cache.maxBytes = Int64(encoded.count)
        #expect(cache.write(timeline, key: cacheKey))
        #expect(cache.read(cacheKey) == .hit(timeline))
    }

    @Test func malformedAndOversizedCacheEntriesAreBoundedAndRecoverable() throws {
        let cacheKey = key()
        let timeline = SessionTimeline(recordID: cacheKey.recordID, agent: .claude)
        let good = try #require(TimelineCache.encode(timeline, key: cacheKey))
        for bad in [Data(repeating: 0x78, count: TimelineCache.maxHeaderBytes + 1),
                    Data(repeating: 0x78, count: 2_000_001), Data(good.dropLast(5)), Data()] {
            let cache = TimelineCache(directory: TestSandbox.tempDirectory("timeline-bounded-read"), maxBytes: 2_000_000)
            let file = cache.folder.appending(path: TimelineCache.fileName(for: cacheKey))
            try bad.write(to: file)
            #expect(cache.read(cacheKey) == .unreadable)
            #expect(cache.read(cacheKey) == .absent)
            #expect(cache.write(timeline, key: cacheKey))
            #expect(cache.read(cacheKey) == .hit(timeline))
        }
    }

    @Test func staleHeaderIsRejectedWithoutDecodingInvalidBody() throws {
        let cacheKey = key()
        var stale = cacheKey
        stale.builtBy = "previous"
        let cache = TimelineCache(directory: TestSandbox.tempDirectory("timeline-stale-header"))
        var bytes = try JSONEncoder().encode(stale)
        bytes.append(0x0A)
        bytes.append(Data(repeating: 0x78, count: 100_000))
        try bytes.write(to: cache.folder.appending(path: TimelineCache.fileName(for: cacheKey)))
        #expect(cache.read(cacheKey) == .otherBuild)
    }

    @MainActor @Test func guideDismissalPersistsWithoutResettingExistingPreferences() throws {
        let defaults = InMemoryDefaults()
        defaults.set(Data(#"{"firstLaunchDone":true,"autoBenchStdio":false,"sessionHistoryDays":30}"#.utf8), forKey: Preferences.key)
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.showQuickStart)
        preferences.showQuickStart = false
        let restored = Preferences(defaults: defaults)
        #expect(!restored.showQuickStart && restored.firstLaunchDone)
        #expect(!restored.autoBenchStdio && restored.sessionHistoryDays == 30)
    }
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct QuickStartLayoutTests {
    @Test func allGuideActionsRemainVisibleAtNarrowAndWideSizes() async throws {
        for width in [320.0, 750.0, 1_200.0] {
            for scheme in [ColorScheme.light, .dark] {
                let model = InventoryFixture.model()
                let root = QuickStartCard().environmentObject(model).preferredColorScheme(scheme)
                let (window, host) = RightClick.host(root, size: NSSize(width: width, height: 520))
                host.appearance = NSAppearance(named: scheme == .dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
                defer { window.close() }
                for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
                for title in ["Find a conversation", "Review setup issues", "Explore your agents", "Hide guide", "Herdway Help"] {
                    let frame = try #require(AXFrames.frame(of: title, in: host), "Missing action: \(title)")
                    #expect(frame.minX >= -1 && frame.maxX <= width + 1, "\(title): \(frame) at width \(width)")
                    #expect(frame.minY >= -1 && frame.maxY <= host.bounds.height + 1)
                }
                if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
                    let folder = URL(fileURLWithPath: path)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "quick-start-\(Int(width))-\(scheme).png"))
                }
            }
        }
    }
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct WorkspaceCraftInteractionTests {
    @Test func openPaletteUsesSessionsAndCapabilitiesPublishedAfterOpening() async throws {
        let model = InventoryFixture.model()
        model.showQuickNavigation = true
        let root = ContentView().environmentObject(model).transaction { $0.animation = nil }
        let (window, host) = RightClick.host(root, size: NSSize(width: 1_360, height: 780))
        defer { window.close() }
        await settle(host)
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText("mainspring", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        await settle(host)
        try #require(AXTree.contains("Nothing matches “mainspring”", in: host))

        let record = ActivityFixtures.record("mainspring", at: Date())
        model.sessions.sessions = [record]
        await settle(host)
        #expect(AXTree.contains("Session mainspring", in: host))
        #expect(window.firstResponder === editor && editor.string == "mainspring")

        model.sessions = SessionIndex()
        model.inventory.skills = [InventoryFixture.skill("mainspring")]
        await settle(host)
        #expect(AXTree.contains("Preview mainspring", in: host))
        #expect(!AXTree.contains("Session mainspring", in: host))
        #expect(window.firstResponder === editor && editor.string == "mainspring")
    }

    @Test(arguments: [600.0, 1200.0])
    func previewingAnotherResultKeepsItsOpenAndFinderActionsTogether(_ width: Double) async throws {
        var records: [SessionRecord] = []
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        for index in 1...9 {
            var session = ActivityFixtures.record("orbit-\(index)", at: now, project: "/fixture/orbit")
            session.title = "Orbit review \(index)"
            session.firstPrompt = "Inspect the sample from flight \(index)."
            session.transcriptPath = index == 3 ? "db:unknown:3" : "/fixture/flight-\(index).jsonl"
            records.append(session)
        }
        let catalog = PaletteCatalog.build(inventory: Inventory(), sessions: records)
        let lookup = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        var opened: [PaletteItem.Target] = [], revealed: [DiskLocation] = []
        let root = QuickNavigationView(catalog: catalog, initialQuery: "orbit", navigate: { _ in },
                                       perform: { opened.append($0) }, sessionByID: { lookup[$0] },
                                       reveal: { revealed.append($0) })
            .transaction { $0.animation = nil }
        let (window, host) = RightClick.host(root, size: NSSize(width: width, height: 550))
        defer { window.close() }
        await settle(host)
        #expect(AXTree.words(in: host).contains { $0.hasPrefix("6 of 9 results") })
        let editor = try #require(window.firstResponder as? NSTextView)
        #expect(editor.isFieldEditor && editor.string == "orbit")
        try #require(AXTree.press("Preview Orbit review 2", in: host))
        await settle(host)
        #expect(opened.isEmpty && revealed.isEmpty)
        #expect(AXTree.words(in: host).contains { $0.contains("First prompt, Inspect the sample from flight 2.") })
        try #require(AXTree.press("Reveal in Finder", in: host))
        try #require(AXTree.press("Open Orbit review 2", in: host))
        #expect(revealed.map(\.path) == [records[1].transcriptPath])
        #expect(opened == [.session(id: records[1].id)])
        try capture(window, name: "result-preview-\(Int(width))")
        try #require(AXTree.press("Preview Orbit review 3", in: host))
        await settle(host)
        #expect(!AXTree.contains("Reveal in Finder", in: host))
        #expect(AXTree.contains("Open Orbit review 3", in: host))
    }

    @Test func paletteScopesKeepTheQueryAndOpenTheVisibleRecord() async throws {
        let catalog = PaletteCatalog(items: PaletteCatalog.destinations + PaletteCatalog.commands + [
            PaletteItem(id: "project/atlas", kind: .project, title: "Atlas workspace", subtitle: "/fixture/atlas", symbol: "folder",
                        target: .project(path: "/fixture/atlas")),
            PaletteItem(id: "session/atlas", kind: .session, title: "Atlas conversation", subtitle: "Claude", symbol: "text.bubble",
                        target: .session(id: "atlas")),
        ])
        var opened: PaletteItem.Target?
        let root = QuickNavigationView(catalog: catalog, initialQuery: "Atlas", navigate: { _ in }, perform: { opened = $0 })
            .transaction { $0.animation = nil }
        let (window, host) = RightClick.host(root, size: NSSize(width: 640, height: 540))
        defer { window.close() }
        await settle(host)
        #expect(AXTree.controls(in: host).contains { $0.role == "AXRadioButton" && $0.words.contains("Sessions") })
        // Native segmented controls can return false from the AX press after delivering their action.
        // Assert the resulting visible records and route, not that platform return value.
        _ = AXTree.press("Sessions", in: host)
        await settle(host)
        #expect(AXTree.contains("Atlas conversation", in: host))
        #expect(!AXTree.contains("Atlas workspace", in: host))
        try #require(AXTree.press("Atlas conversation", in: host))
        #expect(opened == .session(id: "atlas"))
        _ = AXTree.press("Projects", in: host)
        await settle(host)
        #expect(AXTree.contains("Atlas workspace", in: host))
        #expect(!AXTree.contains("Atlas conversation", in: host))
        try #require(AXTree.press("Atlas workspace", in: host))
        #expect(opened == .project(path: "/fixture/atlas"))
        _ = AXTree.press("Capabilities", in: host)
        await settle(host)
        #expect(AXTree.contains("Nothing matches “Atlas”", in: host))
        try capture(window, name: "palette-empty-scope")
        try #require(AXTree.press("Search Everything", in: host))
        await settle(host)
        #expect(AXTree.contains("Atlas workspace", in: host))
        #expect(AXTree.contains("Atlas conversation", in: host))
        try capture(window, name: "palette-scopes")
    }

    @Test func everyOrbitControlFitsAndOpensItsNamedAgent() async throws {
        for scheme in [ColorScheme.light, .dark] {
            for count in [0, 1, 6] {
                let model = InventoryFixture.model()
                let agents = Array(AgentKind.allCases.prefix(count))
                let root = AgentOrbit(agents: agents).environmentObject(model)
                    .background(HerdwayTheme.canvas).preferredColorScheme(scheme)
                let (window, host) = RightClick.host(root, size: NSSize(width: 216, height: 164))
                host.appearance = NSAppearance(named: scheme == .dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
                defer { window.close() }
                await settle(host)
                let labels = ["Herdway Suite"] + agents.map { "Explore \($0.displayName)" }
                for label in labels {
                    let frame = try #require(AXFrames.frame(of: label, in: host), "\(label)")
                    #expect(frame.minX >= -1 && frame.maxX <= 217 && frame.minY >= -1 && frame.maxY <= 165,
                            "\(label): \(frame)")
                    #expect(frame.width >= 28 && frame.height >= 28)
                }
                for agent in agents {
                    try #require(AXTree.press("Explore \(agent.displayName)", in: host))
                    #expect(model.agentRequest == agent)
                    #expect(model.sectionRequest == .agents)
                    #expect(model.agentsTabRequest == .installed)
                }
                try capture(window, name: "orbit-\(count)-\(scheme)-increased")
            }
        }
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func capture(_ window: NSWindow, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] else { return }
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #require(Snapshotter.capture(window)).write(to: folder.appending(path: name + ".png"))
    }
}
