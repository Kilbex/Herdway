import Foundation

/// Explicit declarations enumerate only direct children. Each inheritance edge keeps its own filters.
enum AntigravityDeclarations {
    struct Result {
        var directories: [URL] = []
        var issues: [CapabilityPolicy] = []
    }

    static func read(_ file: URL, project: String?) -> Result {
        var result = Result()
        guard FS.exists(file) else { return result }
        var found = Set<String>(), remaining = 128
        let root = project.map { URL(fileURLWithPath: $0) } ?? file.deletingLastPathComponent()
        let repo = URL(fileURLWithPath: ContextForecaster.gitAncestors(of: root.path).first ?? root.path)
        typealias Filter = (String) -> Bool
        func issue(_ source: URL, _ detail: String) {
            var policy = CapabilityPolicy(agent: .antigravity, projectPath: project, sourceFile: source.path)
            policy.issue = detail
            policy.affectsMCP = false
            policy.affectsSkills = file.lastPathComponent == "skills.json"
            policy.affectsPlugins = !policy.affectsSkills
            result.issues.append(policy)
        }
        func filters(_ edge: [String: Any]) throws -> Filter {
            func patterns(_ key: String) throws -> [NSRegularExpression] {
                guard let value = edge[key] else { return [] }
                guard let list = value as? [String], list.count <= 128 else { throw CocoaError(.fileReadCorruptFile) }
                return try list.map { try NSRegularExpression(pattern: "^(?:" + $0 + ")$") }
            }
            let allow = try patterns("include_only"), deny = try patterns("exclude")
            return { name in
                let range = NSRange(name.startIndex..., in: name)
                func matches(_ patterns: [NSRegularExpression]) -> Bool {
                    patterns.contains { $0.firstMatch(in: name, range: range) != nil }
                }
                return (allow.isEmpty || matches(allow)) && !matches(deny)
            }
        }
        func visit(_ source: URL, chain: Set<String>, conditions: [Filter]) {
            let key = source.resolvingSymlinksInPath().standardizedFileURL.path
            guard !chain.contains(key) else { issue(source, "Inheritance cycle in Antigravity declarations."); return }
            guard chain.count < 12, remaining > 0 else { issue(source, "Antigravity declaration traversal limit reached."); return }
            remaining -= 1
            guard let doc = JSONC.object(at: source) else { issue(source, "Declared configuration is missing or unreadable."); return }
            var next = chain
            next.insert(key)
            for field in ["inherits", "entries"] {
                guard let value = doc[field] else { continue }
                guard let edges = value as? [[String: Any]], edges.count <= 256 else { issue(source, "Expected an array of path declarations."); continue }
                for edge in edges {
                    guard let path = edge.string("path")?.nonEmpty, let match = try? filters(edge) else { issue(source, "Invalid declaration path or name filter."); continue }
                    let expanded = FS.expandTilde(path)
                    let parent = source.deletingLastPathComponent()
                    let base = AntigravityLayout.workspaceRoots.contains(parent.lastPathComponent) ? parent.deletingLastPathComponent() : parent
                    var target = URL(fileURLWithPath: expanded, relativeTo: base.appendingPathComponent("", isDirectory: true)).standardizedFileURL
                    if !expanded.hasPrefix("/"), !FS.exists(target) { target = repo.appending(path: expanded).standardizedFileURL }
                    let conditions = conditions + [match]
                    if field == "inherits" { visit(target, chain: next, conditions: conditions); continue }
                    guard FS.isDirectory(target) else { issue(target, "Declared customization directory is missing or unreadable."); continue }
                    for child in FS.children(of: target) where conditions.allSatisfy({ $0(child.lastPathComponent) }) && FS.isDirectory(child) {
                        if found.insert(child.standardizedFileURL.path).inserted { result.directories.append(child) }
                    }
                }
            }
        }
        visit(file, chain: [], conditions: [])
        return result
    }

    static func pluginManifest(_ directory: URL) -> URL? {
        ["plugin.json", ".antigravity-plugin/plugin.json", ".gemini-plugin/plugin.json"]
            .map { directory.appending(path: $0) }.first(where: FS.exists)
    }

    static func sidecars(_ directory: URL) -> [String] {
        FS.children(of: directory).filter { JSONC.object(at: $0.appending(path: "sidecar.json")) != nil }.map(\.lastPathComponent).sorted()
    }
}
