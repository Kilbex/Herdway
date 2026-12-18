import Foundation

/// This projection is shared with the screen-sharing view. No path, name, message, account id or currency field is encoded.
struct LocalStatus: Codable, Sendable {
    struct Window: Codable, Sendable {
        var agent: AgentKind
        var window: String
        var percent_left: Double?
        var resets_at: Date?
        var pace: String?
        var stale: Bool
        var sampled_at: Date?

        enum CodingKeys: String, CodingKey { case agent, window, percent_left, resets_at, pace, stale, sampled_at }
        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(agent, forKey: .agent)
            try values.encode(window, forKey: .window)
            try values.encode(percent_left, forKey: .percent_left)
            try values.encode(resets_at, forKey: .resets_at)
            try values.encode(pace, forKey: .pace)
            try values.encode(stale, forKey: .stale)
            try values.encode(sampled_at, forKey: .sampled_at)
        }
    }
    struct Counts: Codable, Equatable, Sendable {
        var waiting: Int, working: Int, ready: Int

        init(_ sessions: [LiveSession]) {
            waiting = sessions.waitingForYou.count
            working = sessions.filter { $0.state.isWorking }.count
            ready = sessions.filter { $0.turn?.phase == .ready }.count
        }
    }
    var freshness: Date?
    var stale = true
    var quota_windows: [Window] = []
    var live: Counts?
    var doctor_next_up_count: Int?
    var work_notes_enabled: Bool?

    init() {}
    init(quota: QuotaSnapshot, runtime: RuntimeSnapshot, doctor: Int?, notes: Bool?, now: Date) {
        freshness = now
        stale = false
        doctor_next_up_count = doctor
        work_notes_enabled = notes
        if runtime.sampledAt != nil {
            live = Counts(runtime.liveSessions)
        }
        quota_windows = quota.readings(at: now).map { reading in
            let seconds = reading.window.windowSeconds
            let label = seconds.flatMap { $0.isFinite && $0 >= 1 && $0 < 366 * 86400 ? "\(Int($0))s" : nil } ?? "unspecified"
            let pace: String? = switch QuotaRunway(reading).state {
            case .faster: "faster"; case .slower: "slower"; case .even: "even"; default: nil
            }
            return Window(agent: reading.window.agent, window: label, percent_left: reading.remaining, resets_at: reading.window.resetsAt,
                          pace: pace, stale: !reading.isFresh || reading.hasReset, sampled_at: reading.window.fetchedAt)
        }
    }

    enum CodingKeys: String, CodingKey { case freshness, stale, quota_windows, live, doctor_next_up_count, work_notes_enabled }
    func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(freshness, forKey: .freshness)
        try box.encode(stale, forKey: .stale)
        try box.encode(quota_windows, forKey: .quota_windows)
        try box.encode(live, forKey: .live)
        try box.encode(doctor_next_up_count, forKey: .doctor_next_up_count)
        try box.encode(work_notes_enabled, forKey: .work_notes_enabled)
    }
    static var url: URL {
        let root = FS.applicationSupportOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Herdway")
        return root.appending(path: "Cache/status-v1.json")
    }
    static func encoded(_ value: Self) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    static func read(_ url: URL, now: Date = Date()) -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Self() }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65537), data.count <= 65536, var value = try? decoder.decode(Self.self, from: data) else { return Self() }
        value.stale = value.freshness.map { !(0...60).contains(now.timeIntervalSince($0)) } ?? true
        for i in value.quota_windows.indices {
            let row = value.quota_windows[i]
            if row.window.range(of: #"^[0-9]{1,8}s$"#, options: .regularExpression) == nil { value.quota_windows[i].window = "unspecified" }
            if let pace = row.pace, !["faster", "even", "slower"].contains(pace) { value.quota_windows[i].pace = nil }
            let expired = row.resets_at.map { $0 <= now } ?? false
            value.quota_windows[i].stale = expired || (row.sampled_at.map { !(-60...QuotaReading.freshnessInterval).contains(now.timeIntervalSince($0)) } ?? true)
            if expired { value.quota_windows[i].percent_left = nil }
            if value.quota_windows[i].stale { value.quota_windows[i].pace = nil }
        }
        return value
    }
    static func writeOutput(_ data: Data, to handle: FileHandle = .standardOutput) {
        signal(SIGPIPE, SIG_IGN)
        try? handle.write(contentsOf: data)
    }
    static func printCached() {
        let data = (try? encoded(read(url))) ?? Data(#"{"stale":true,"quota_windows":[]}"#.utf8)
        writeOutput(data + Data([10]))
    }
}

actor StatusCache {
    static let shared = StatusCache()
    private var last = Date.distantPast
    func write(_ status: LocalStatus) {
        guard let date = status.freshness, date > last, let data = try? LocalStatus.encoded(status) else { return }
        let file = LocalStatus.url
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            last = date
        } catch { return }
    }
}
