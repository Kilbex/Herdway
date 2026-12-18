import Testing
import Foundation
@testable import Herdway

/// Exercises the MCP client against the servers configured on this machine.
///
/// This is a live check, so it is bounded twice over: only the stdio servers the app itself auto-benches, a
/// short per-request timeout, and a total budget. An unbounded version hung the whole suite for ten minutes
/// waiting on one server that would not start — a live test may fail, but it must not stall.
@Suite(.sandboxedWrites, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_LIVE_BENCH"] == "1"))
struct BenchTests {
    /// Per request. The app uses 30 s; a test only needs to know the client works.
    private static let requestTimeout: Double = 8
    /// For the whole test, across every server.
    private static let budget: TimeInterval = 90

    @Test func benchConfiguredServers() async throws {
        let inv = await InventoryScanner().scan()
        // HTTP servers are excluded for the same reason the app never auto-benches them: the request may need
        // OAuth or count against a quota, and it depends on the network being up.
        let servers = inv.mcpServers.filter { $0.enabled && $0.scope == .user && $0.transport == .stdio && $0.commandFound }
        print("BENCH servers:", servers.map(\.name))
        let deadline = Date().addingTimeInterval(Self.budget)
        var benched = 0
        for s in servers {
            guard Date() < deadline else {
                print("BENCH budget of \(Int(Self.budget)) s spent; \(servers.count - benched) server(s) not measured in this run")
                break
            }
            let r = await MCPBench.run(s, timeout: Self.requestTimeout)
            benched += 1
            print("BENCH", s.name, s.transport.rawValue, "ok=\(r.ok)", "init=\(Int(r.initializeMs))ms", "tools=\(r.toolCount)", "schema≈\(r.schemaTokensEstimate)tok", "res=\(r.resourceCount)", "prompts=\(r.promptCount)", "server=\(r.serverName ?? "?") \(r.serverVersion ?? "")", "err=\(r.error ?? "-")")
            for t in r.tools.prefix(5) { print("   TOOL", t.name, "≈\(t.schemaTokensEstimate) tok") }
            if !r.stderrTail.isEmpty { print("   STDERR", r.stderrTail.suffix(300)) }
            // A server that answers must answer coherently; one that does not is this machine's problem, not
            // the client's, and is reported rather than failed.
            if r.ok { #expect(r.serverName != nil || r.toolCount > 0) }
        }
        #expect(benched > 0 || servers.isEmpty)
    }
}
