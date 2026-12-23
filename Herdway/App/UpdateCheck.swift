import Foundation
import Combine

// MARK: - Is there a newer build? (Q17)
//
// Herdway reaches testers as a disk image a person sends them, not through a store, so nothing told a tester that a
// newer build existed. The image is named by build and About says which one you have (T40); the other half of "you
// have 41, the current one is 47" was nowhere. This is that half. It is also the only network request Herdway makes
// of its own accord, so it is shaped as much by what it must not do as by what it does:
//
// - Manual checks run from Help, Settings or the update window. UpdateSchedule also uses this reader after explicit weekly opt-in.
//   Without opt-in there is no launch or background check. Opening the window is not asking — a window macOS
//   brings back, or one opened from the Window menu, shows what it knows and waits for the button.
// - The address is fixed when the copy is built (`HERDWAY_UPDATE_FEED_URL` → Info.plist `HerdwayUpdateFeedURL`) and
//   is empty by default. A copy without one makes no request and says so: which build it is, and that new builds
//   come from whoever sent it.
// - HTTPS only, refused before any request otherwise: a feed read over plain HTTP could be rewritten by anyone on
//   the way to point at another disk image. Checksums here supplement Developer ID/notarization, not replace them.
// - One GET that carries nothing of the person's: an ephemeral session with no cookies, no cache and no stored
//   credentials, a User-Agent without a version, no redirect followed — so "one request to <host>" stays literally
//   true — a 10-second limit, and a 64 KB cap on the answer.
// - It never downloads or installs anything. Download opens the image's address in the browser, and replacing the
//   app stays the person's own step, as the first install was.
//
// The stable feed is a small JSON file created after acceptance by `tools/promote_release.py`, for
// whoever publishes the image to upload with it:
//
//     { "build": 61, "version": "1.0.0", "revision": "abc1234", "published": "2026-09-24T12:00:00Z",
//       "dmg": "https://…/Herdway-1.0.0-build61.dmg", "sha256": "…", "minimumSystemVersion": "15.0", "notes": "…" }
//
// Only `build` is required. Builds are compared by number — the commit count `tools/revision.sh` stamps — and the
// version is shown, never compared. Unknown keys are ignored, so a later feed can add one without breaking the
// check in a copy that is already out.

/// Which build this copy is, read from its own Info.plist.
struct BuildStamp: Sendable, Hashable {
    /// `CFBundleShortVersionString`, "1.0.0".
    var version: String
    /// `CFBundleVersion` as written: the commit count for a scripted build, "1" for one from Xcode.
    var buildText: String
    /// `HerdwaySourceRevision`, "abc1234" or "abc1234-dirty"; nil when the build recorded none.
    var revision: String?

    init(version: String, build: String, revision: String? = nil) {
        self.version = version
        self.buildText = build
        self.revision = revision.flatMap { $0.isEmpty ? nil : $0 }
    }

    init(info: [String: Any]) {
        self.init(version: info["CFBundleShortVersionString"] as? String ?? "?",
                  build: info["CFBundleVersion"] as? String ?? "?",
                  revision: info["HerdwaySourceRevision"] as? String)
    }

    /// Read once: a running copy's Info.plist cannot change under it.
    static let current = BuildStamp(info: Bundle.main.infoDictionary ?? [:])

    /// The build number when it is one. A copy whose `CFBundleVersion` is not a positive whole number cannot be
    /// placed before or after anything, and is not guessed into a place.
    var build: Int? { Int(buildText).flatMap { $0 > 0 ? $0 : nil } }

    /// "1.0.0 (build 61)".
    var short: String { "\(version) (build \(buildText))" }

    /// "Herdway 1.0.0 (build 61, source abc1234)".
    var label: String { "Herdway \(version) (build \(buildText)" + (revision.map { ", source \($0)" } ?? "") + ")" }
}

/// The address this copy asks, decided when it was built.
enum UpdateFeedAddress: Sendable, Hashable {
    /// Built without one, which is the default. A check makes no request.
    case notConfigured
    /// Built with one Herdway will not use. A check makes no request and says why.
    case refused(UpdateCheckFailure)
    case feed(URL)

    static let infoKey = "HerdwayUpdateFeedURL"
    static let current = parse(Bundle.main.object(forInfoDictionaryKey: infoKey) as? String)

    /// The build setting's value, judged before anything is asked of it.
    ///
    /// A user name or password in the address is refused along with plain HTTP: it would be sent to the server as
    /// a credential, and the promise is that the request carries nothing that identifies anyone.
    static func parse(_ raw: String?) -> UpdateFeedAddress {
        let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return .notConfigured }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return .refused(.invalidAddress) }
        let host = url.host().flatMap { $0.isEmpty ? nil : $0 }
        if scheme == "http" { return .refused(.notHTTPS(host: host)) }
        guard let safe = usableHTTPSURL(text) else { return .refused(.invalidAddress) }
        return .feed(safe)
    }

    /// Foundation can silently percent-encode whitespace and accept fragments or out-of-range ports. Those
    /// addresses cannot be a coherent publisher destination: a fragment never reaches the server, and a query
    /// containing an accidental line break must not become a different address. Use this check for both links.
    static func usableHTTPSURL(_ text: String) -> URL? {
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard !text.unicodeScalars.contains(where: { forbidden.contains($0) }),
              !text.contains("\\"), !text.contains("#"),
              let url = URL(string: text), url.scheme?.lowercased() == "https",
              let host = url.host(), !host.isEmpty,
              url.user() == nil, url.password() == nil,
              url.port.map({ (1...65_535).contains($0) }) ?? true else { return nil }
        return url
    }

    /// The server's name, which is all of the address Herdway prints anywhere a text can leave the Mac.
    var host: String? { if case .feed(let url) = self { UpdateCheck.host(of: url) } else { nil } }

    /// What the window shows before anyone has asked.
    var initialState: UpdateCheckState {
        switch self {
        case .notConfigured: .notConfigured
        case .refused(let why): .failed(why)
        case .feed(let url): .notChecked(host: UpdateCheck.host(of: url))
        }
    }
}

/// What the feed says: the newest build its publisher has put out.
struct UpdateFeed: Sendable, Hashable, Decodable {
    /// Required, and the only field compared.
    var build: Int
    /// Shown beside the build, never compared: "1.0.0" can stay the same for many builds.
    var version: String?
    var revision: String?
    var published: Date?
    /// The disk image's address. Only an HTTPS address survives decoding; anything else — a placeholder the
    /// publisher never filled in, a plain-HTTP link — is no link at all, and the sentence says to ask for the image.
    var dmg: URL?
    /// The image's SHA-256, so a tester can compare the downloaded bytes with the publisher's feed. This is an
    /// integrity check, not a replacement for Developer ID/notarization. Only 64 ASCII hex digits survive.
    var sha256: String?
    var minimumSystemVersion: String?
    var notes: String?

    init(build: Int, version: String? = nil, revision: String? = nil, published: Date? = nil, dmg: URL? = nil,
         sha256: String? = nil, minimumSystemVersion: String? = nil, notes: String? = nil) {
        self.build = build
        self.version = version
        self.revision = revision
        self.published = published
        self.dmg = dmg
        self.sha256 = sha256
        self.minimumSystemVersion = minimumSystemVersion
        self.notes = notes
    }

    private enum Key: String, CodingKey { case build, version, revision, published, dmg, sha256, minimumSystemVersion, notes, channel }

    /// Everything but `build` is optional and forgiving: a field of the wrong type, a date that does not parse or a
    /// link that is not HTTPS is dropped rather than failing the feed, because the one fact that matters — a newer
    /// build exists — still gets through. `build` may be a number or a string of digits, since the file is also
    /// edited by hand; `true`, `61.5`, `0` and a missing key are refused.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        // Older published feeds have no channel. An explicit channel must be stable;
        // an accidentally uploaded preview/candidate must never become an update offer.
        if c.contains(.channel), (try? c.decode(String.self, forKey: .channel)) != "stable" {
            throw UpdateFeedProblem.unqualifiedChannel
        }
        guard c.contains(.build), !((try? c.decodeNil(forKey: .build)) ?? false) else { throw UpdateFeedProblem.noBuild }
        if let n = try? c.decode(Int.self, forKey: .build) {
            build = n
        } else if let s = try? c.decode(String.self, forKey: .build), let n = Int(s.trimmingCharacters(in: .whitespaces)) {
            build = n
        } else {
            throw UpdateFeedProblem.badBuild
        }
        guard build > 0 else { throw UpdateFeedProblem.badBuild }

        func text(_ key: Key) -> String? { (try? c.decodeIfPresent(String.self, forKey: key)) ?? nil }
        version = Self.oneLine(text(.version), limit: 32)
        revision = Self.oneLine(text(.revision), limit: 48)
        published = text(.published).flatMap(Self.date)
        dmg = text(.dmg).flatMap(Self.httpsURL)
        sha256 = text(.sha256).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .flatMap { $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } ? $0 : nil }
        minimumSystemVersion = Self.oneLine(text(.minimumSystemVersion), limit: 16)
            .flatMap { UpdateCheck.systemVersion($0) == nil ? nil : $0 }
        notes = text(.notes).flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return trimmed.count > Self.notesLimit ? String(trimmed.prefix(Self.notesLimit)) + "…" : trimmed
        }
    }

    /// Enough for release notes; the whole answer is capped at 64 KB anyway.
    static let notesLimit = 4_000

    /// The feed from the bytes of an answer, or what is wrong with them in words a sentence can use.
    static func decode(_ data: Data) -> Result<UpdateFeed, UpdateFeedProblem> {
        do {
            return .success(try JSONDecoder().decode(UpdateFeed.self, from: data))
        } catch let problem as UpdateFeedProblem {
            return .failure(problem)
        } catch DecodingError.typeMismatch {
            return .failure(.notAnObject)
        } catch {
            return .failure(.notJSON)
        }
    }

    /// "Herdway 1.0.1 (build 63)", or "build 63" when the feed gives no version.
    var label: String { version.map { "Herdway \($0) (build \(build))" } ?? "build \(build)" }

    /// A single line, without control characters, at most `limit` characters: these are printed inside sentences.
    private static func oneLine(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let first = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let clean = String(first.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : String(clean.prefix(limit))
    }

    private static func date(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        return (try? Date(s, strategy: .iso8601))
            ?? (try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    private static func httpsURL(_ raw: String) -> URL? {
        UpdateFeedAddress.usableHTTPSURL(raw.trimmingCharacters(in: .whitespaces))
    }
}

/// What is wrong with an answer that is not a feed.
enum UpdateFeedProblem: Error, Sendable, Hashable {
    case notJSON, notAnObject, noBuild, badBuild, unqualifiedChannel
}

/// Why a network request did not produce an answer, in the few kinds a person can do something about.
enum UpdateCheckNetworkProblem: Sendable, Hashable {
    case timedOut, offline, noSuchHost, refused, untrusted, lost
    case other(Int)

    init(_ error: URLError) {
        switch error.code {
        case .timedOut: self = .timedOut
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: self = .offline
        case .cannotFindHost, .dnsLookupFailed: self = .noSuchHost
        case .cannotConnectToHost: self = .refused
        case .networkConnectionLost: self = .lost
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
             .clientCertificateRequired, .appTransportSecurityRequiresSecureConnection:
            self = .untrusted
        default: self = .other(error.code.rawValue)
        }
    }
}

/// Why a check has no answer.
enum UpdateCheckFailure: Sendable, Hashable {
    /// The address this copy was built with is not one Herdway can use: no host, another scheme, a user name in it.
    case invalidAddress
    /// The address is plain HTTP.
    case notHTTPS(host: String?)
    case unreachable(host: String, UpdateCheckNetworkProblem)
    case status(host: String, code: Int)
    case redirected(host: String, to: String?)
    case tooLarge(host: String)
    case unreadable(host: String, UpdateFeedProblem)
    /// The feed was read, but this copy's own build number is not a number, so there is nothing to compare.
    case noLocalBuild(host: String, feedBuild: Int)

    /// The first two are refused before any request is made; every other failure is the answer to one.
    var madeRequest: Bool {
        switch self {
        case .invalidAddress, .notHTTPS: false
        default: true
        }
    }

    var host: String? {
        switch self {
        case .invalidAddress: nil
        case .notHTTPS(let host): host
        case .unreachable(let host, _), .status(let host, _), .redirected(let host, _), .tooLarge(let host),
             .unreadable(let host, _), .noLocalBuild(let host, _): host
        }
    }
}

/// Where a check stands.
enum UpdateCheckState: Sendable, Hashable {
    /// Built without an address; nothing will be asked. Also the answer to asking.
    case notConfigured
    /// Built with an address, and nobody has asked yet.
    case notChecked(host: String)
    case checking(host: String)
    case upToDate(UpdateFeed, host: String)
    case updateAvailable(UpdateFeed, host: String)
    case newerThanFeed(UpdateFeed, host: String)
    case failed(UpdateCheckFailure)

    var isChecking: Bool { if case .checking = self { true } else { false } }

    var feed: UpdateFeed? {
        switch self {
        case .upToDate(let feed, _), .updateAvailable(let feed, _), .newerThanFeed(let feed, _): feed
        default: nil
        }
    }
}

// MARK: - The request

enum UpdateCheck {
    /// Long enough for a slow hotel network, short enough that a person waiting on the window is not left guessing.
    static let timeout: TimeInterval = 10
    /// A feed is a few hundred bytes. Anything past this is not one — a login page, a directory listing, the disk
    /// image itself at the wrong address — and is not read to the end to find that out.
    static let maximumFeedBytes = 64 * 1024
    /// The same for every copy: the default would name this build and the Darwin version on every check.
    static let userAgent = "Herdway"

    /// One GET, answered with the body's bytes and the response. Injected so tests make no request of their own.
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// The only request Herdway makes for an update, and all of it: a GET with no body, no cookie, and headers that
    /// are identical in every copy.
    static func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        // CFNetwork would otherwise send the person's preferred languages.
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        return request
    }

    /// Ephemeral, and then emptied of everything an ephemeral session still keeps in memory for its lifetime, so
    /// that nothing from this request can travel with the next one or with anything else Herdway does.
    static func sessionConfiguration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = timeout
        c.timeoutIntervalForResource = timeout
        c.waitsForConnectivity = false
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.urlCredentialStorage = nil
        c.httpMaximumConnectionsPerHost = 1
        return c
    }

    /// The real request: a session made for this one check and torn down with it, redirects refused, the answer
    /// read only while it is small enough to be a feed.
    ///
    /// A failure status returns at once with an empty body, since its body is not the feed. `configuration` is a
    /// parameter so a test can put a URL protocol of its own in front and exercise this code with no network.
    static func liveFetch(configuration: @escaping @Sendable () -> URLSessionConfiguration = { UpdateCheck.sessionConfiguration() }) -> Fetch {
        { request in
            let session = URLSession(configuration: configuration(), delegate: RefuseRedirects(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return (Data(), response)
            }
            if response.expectedContentLength > Int64(maximumFeedBytes) { throw UpdateFetchError.tooLarge }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > maximumFeedBytes { throw UpdateFetchError.tooLarge }
            }
            return (data, response)
        }
    }

    /// One check, from the address to a state. Pure but for `fetch`.
    static func run(url: URL, current: BuildStamp, fetch: Fetch) async -> UpdateCheckState {
        let host = host(of: url)
        let answer: (data: Data, response: URLResponse)
        do {
            answer = try await fetch(request(for: url))
        } catch is CancellationError {
            return .notChecked(host: host)
        } catch UpdateFetchError.tooLarge {
            return .failed(.tooLarge(host: host))
        } catch let error as URLError {
            // The window was closed mid-check. Not a failure: nobody is waiting for the answer any more.
            if error.code == .cancelled { return .notChecked(host: host) }
            return .failed(.unreachable(host: host, UpdateCheckNetworkProblem(error)))
        } catch {
            return .failed(.unreachable(host: host, .other((error as NSError).code)))
        }
        return evaluate(data: answer.data, response: answer.response, host: host, current: current)
    }

    /// An answer, judged: its status first, then its size, then whether it is a feed, then the comparison.
    static func evaluate(data: Data, response: URLResponse, host: String, current: BuildStamp) -> UpdateCheckState {
        guard let http = response as? HTTPURLResponse else { return .failed(.unreadable(host: host, .notJSON)) }
        switch http.statusCode {
        case 200..<300:
            break
        case 300..<400:
            // Named only when it is somewhere else: a redirect on the same server is "another address", not a host.
            let target = http.value(forHTTPHeaderField: "Location")
                .flatMap { URL(string: $0, relativeTo: http.url)?.host() }
                .flatMap { $0.isEmpty || $0.caseInsensitiveCompare(host) == .orderedSame ? nil : $0 }
            return .failed(.redirected(host: host, to: target))
        default:
            return .failed(.status(host: host, code: http.statusCode))
        }
        guard data.count <= maximumFeedBytes else { return .failed(.tooLarge(host: host)) }
        switch UpdateFeed.decode(data) {
        case .failure(let problem): return .failed(.unreadable(host: host, problem))
        case .success(let feed): return compare(feed, host: host, current: current)
        }
    }

    /// By build number and nothing else: the version is a label a publisher may leave alone for many builds.
    static func compare(_ feed: UpdateFeed, host: String, current: BuildStamp) -> UpdateCheckState {
        guard let mine = current.build else { return .failed(.noLocalBuild(host: host, feedBuild: feed.build)) }
        if feed.build > mine { return .updateAvailable(feed, host: host) }
        if feed.build < mine { return .newerThanFeed(feed, host: host) }
        return .upToDate(feed, host: host)
    }

    static func host(of url: URL) -> String { url.host() ?? url.absoluteString }

    /// "15", "15.4", "15.4.1" → a version; anything else → nil.
    static func systemVersion(_ text: String) -> OperatingSystemVersion? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...3).contains(parts.count), parts.allSatisfy({ ($0 ?? -1) >= 0 }) else { return nil }
        let n = parts.compactMap { $0 }
        return OperatingSystemVersion(majorVersion: n[0], minorVersion: n.count > 1 ? n[1] : 0, patchVersion: n.count > 2 ? n[2] : 0)
    }

    /// Whether the feed's build says it opens on `system`. A feed that names no minimum is taken at its word.
    static func runs(_ feed: UpdateFeed, on system: OperatingSystemVersion) -> Bool {
        guard let text = feed.minimumSystemVersion, let needed = systemVersion(text) else { return true }
        return (system.majorVersion, system.minorVersion, system.patchVersion)
            >= (needed.majorVersion, needed.minorVersion, needed.patchVersion)
    }
}

enum UpdateFetchError: Error, Sendable { case tooLarge }

/// Refuses every redirect: the check asks the address it was built with and nowhere else, so a server that moves
/// the feed gets an answer that says so instead of a request that silently lands on another host — or on plain
/// HTTP, which is where a downgrade would come from.
final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

// MARK: - The check, as the window and the menus see it

/// One bounded check, used by manual actions and the separate opted-in scheduler.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    let address: UpdateFeedAddress
    let current: BuildStamp
    @Published private(set) var state: UpdateCheckState
    private let fetch: UpdateCheck.Fetch
    private var task: Task<Void, Never>?

    init(address: UpdateFeedAddress = .current, current: BuildStamp = .current, fetch: @escaping UpdateCheck.Fetch = UpdateCheck.liveFetch()) {
        self.address = address
        self.current = current
        self.fetch = fetch
        self.state = address.initialState
    }

    /// Asks, once. A copy without a usable address answers at once and asks nothing; a second press while a check
    /// is running joins it rather than making a second request. Returns the running check, for a test to await.
    @discardableResult
    func check() -> Task<Void, Never>? {
        guard case .feed(let url) = address else {
            state = address.initialState
            return nil
        }
        if state.isChecking, let task { return task }
        state = .checking(host: UpdateCheck.host(of: url))
        let fetch = fetch, current = current
        let running = Task {
            let result = await UpdateCheck.run(url: url, current: current, fetch: fetch)
            // A check cancelled by closing the window must not write its late answer over the reset below.
            guard !Task.isCancelled else { return }
            self.state = result
        }
        task = running
        return running
    }

    /// Closing the window withdraws the question.
    func cancel() {
        guard state.isChecking else { return }
        task?.cancel()
        task = nil
        state = address.initialState
    }

    /// Adopts an update result already fetched by the opted-in weekly scheduler so opening the Updates window from
    /// the banner shows the available build immediately without a duplicate request.
    func adopt(_ newState: UpdateCheckState) {
        guard !state.isChecking else { return }
        state = newState
    }
}

// MARK: - The words

/// Every sentence the check shows, copies or reports, as functions of what is known, so a test can read each one
/// without a window or a network.
enum UpdateCheckCopy {
    nonisolated static func headline(_ state: UpdateCheckState) -> String {
        switch state {
        case .notConfigured: "No update address in this copy"
        case .notChecked: "Check for a newer build"
        case .checking: "Checking…"
        case .upToDate: "You have the newest build"
        case .updateAvailable: "A newer build is available"
        case .newerThanFeed: "This copy is newer than the feed"
        case .failed(let failure): failure.madeRequest ? "Could not check for updates" : "Update address refused"
        }
    }

    nonisolated static func sentence(_ state: UpdateCheckState, current: BuildStamp,
                                     system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        switch state {
        case .notConfigured:
            return "You have \(current.label). This copy was built without an update address, so Herdway made no request. New builds come from whoever sent you the disk image; tell them which build you have."
        case .notChecked(let host):
            return "You have \(current.label). Checking asks \(host) which build is the newest."
        case .checking(let host):
            return "Asking \(host) which build is the newest…"
        case .upToDate(let feed, let host):
            var s = "You have the newest build \(host) lists: \(current.label)" + published(feed) + "."
            // Two builds can share a number — an uncommitted tree, another branch with as many commits.
            if let mine = current.revision, let theirs = feed.revision, mine != theirs {
                s += " The feed names source \(theirs) for build \(feed.build), so this copy was built from other changes under the same number."
            }
            return s
        case .updateAvailable(let feed, let host):
            var s = "\(feed.label) is available from \(host)" + published(feed) + ". You have \(current.short)."
            if let needed = feed.minimumSystemVersion, !UpdateCheck.runs(feed, on: system) {
                s += " It needs macOS \(needed) or later and this Mac has \(macOS(system)), so it would not open here."
            } else if feed.dmg != nil {
                s += " Download opens its disk image in your browser; Herdway downloads and installs nothing itself. Quit Herdway and replace it in Applications with the new copy, as you installed this one."
            } else {
                s += " The feed gives no HTTPS download link, so ask whoever sent you Herdway for the disk image."
            }
            return s
        case .newerThanFeed(let feed, let host):
            return "You have \(current.short), newer than the \(feed.label) that \(host) lists as the newest. This copy was built after the feed was last updated, or from source."
        case .failed(let failure):
            return sentence(failure, current: current)
        }
    }

    nonisolated static func sentence(_ failure: UpdateCheckFailure, current: BuildStamp) -> String {
        switch failure {
        case .invalidAddress:
            return "The update address this copy was built with is not one Herdway can use, so it made no request. You have \(current.label); new builds come from whoever sent you the disk image."
        case .notHTTPS(let host):
            return "The update address this copy was built with is plain HTTP, so Herdway refused it and made no request: over HTTP, anyone between this Mac and \(host ?? "the server") could change the answer. You have \(current.label)."
        case .unreachable(let host, let problem):
            return "Herdway could not reach \(host): \(phrase(problem)). Nothing was changed; try again later."
        case .status(let host, let code):
            return "\(host) answered HTTP \(code)\(code == 404 ? " (not found)" : ""), so there is no feed to read at that address. Nothing was changed."
        case .redirected(let host, let target):
            return "\(host) redirected the request to " + (target ?? "another address") + ". Herdway follows no redirects, so it asked nowhere else; the update address has to be the feed's own."
        case .tooLarge(let host):
            return "The answer from \(host) was larger than \(UpdateCheck.maximumFeedBytes / 1024) KB, which no update feed is, so Herdway stopped reading it."
        case .unreadable(let host, let problem):
            return "\(host) answered, but not with an update feed Herdway can read: \(phrase(problem))."
        case .noLocalBuild(let host, let build):
            return "\(host) lists build \(build), but this copy carries no build number, so Herdway cannot tell whether that one is newer. You have Herdway \(current.version)."
        }
    }

    /// What was sent, said plainly under every answer. Nil where the sentence already says no request was made.
    nonisolated static func requestLine(_ state: UpdateCheckState) -> String? {
        func made(_ host: String) -> String {
            "Herdway made one request, to \(host), because you asked. It sent nothing but the request for the file — no version, no identifier, no cookie — no session data is sent."
        }
        switch state {
        case .notConfigured:
            return nil
        case .notChecked(let host):
            return "Checks run when you ask, or weekly after you opt in. Each check is one request to \(host), carrying no version, identifier or cookie."
        case .checking(let host):
            return "One request to \(host), because you asked."
        case .upToDate(_, let host), .updateAvailable(_, let host), .newerThanFeed(_, let host):
            return made(host)
        case .failed(let failure):
            return failure.madeRequest ? failure.host.map(made) : nil
        }
    }

    /// The image to open in the browser, only where there is a newer build this Mac can run.
    nonisolated static func download(_ state: UpdateCheckState,
                                     system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> URL? {
        guard case .updateAvailable(let feed, _) = state, UpdateCheck.runs(feed, on: system) else { return nil }
        return feed.dmg
    }

    /// What Copy Build Details puts on the clipboard, for a message to whoever sends the builds. The address is
    /// named by its server only, as in the diagnostic report.
    nonisolated static func buildDetails(_ current: BuildStamp, address: UpdateFeedAddress,
                                         system: String = SystemDescription.system) -> String {
        let feed: String
        switch address {
        case .notConfigured: feed = "none built in"
        case .refused(let why): feed = why == .invalidAddress ? "refused (not a usable address)" : "refused (not HTTPS)"
        case .feed: feed = address.host ?? "?"
        }
        return "\(current.label)\n\(system)\nUpdate address: \(feed)\n"
    }

    /// Settings ▸ General, beside the button.
    nonisolated static func settingsLine(_ address: UpdateFeedAddress) -> String {
        switch address {
        case .notConfigured:
            "This copy was built without an update address: checking shows which build you have, and new builds come from whoever sent it to you."
        case .refused:
            "This copy's update address is refused, so checking makes no request and says why."
        case .feed:
            "Herdway asks \(address.host ?? "the update address") for a newer build when you check, or weekly after you opt in."
        }
    }

    /// The diagnostic report's line. The server's name and not the address: a report is written to be passed on,
    /// and a feed's path can be the secret that keeps a private feed private — an unguessable folder, a signed
    /// link. The person reading the report sent the build and already knows the rest.
    nonisolated static func reportLine(_ address: UpdateFeedAddress) -> String {
        switch address {
        case .notConfigured: "no update address built in; checking makes no request"
        case .refused(.notHTTPS(let host)): "update address refused, not HTTPS" + (host.map { " (\($0))" } ?? "")
        case .refused: "update address refused, not a usable address"
        case .feed: "feed at \(address.host ?? "?"); manual checks or opted-in weekly checks"
        }
    }

    nonisolated static func macOS(_ v: OperatingSystemVersion) -> String {
        "macOS \(v.majorVersion).\(v.minorVersion)" + (v.patchVersion == 0 ? "" : ".\(v.patchVersion)")
    }

    /// ", published 2026-09-24", in UTC as the feed writes it, or nothing.
    nonisolated static func published(_ feed: UpdateFeed) -> String {
        feed.published.map { ", published " + $0.formatted(Date.ISO8601FormatStyle().year().month().day()) } ?? ""
    }

    nonisolated static func phrase(_ problem: UpdateCheckNetworkProblem) -> String {
        switch problem {
        case .timedOut: "it did not answer within \(Int(UpdateCheck.timeout)) seconds"
        case .offline: "this Mac is not connected to the internet"
        case .noSuchHost: "no server answers to that name"
        case .refused: "the server refused the connection"
        case .untrusted: "a secure connection to it could not be made"
        case .lost: "the connection was lost"
        case .other(let code): "network error \(code)"
        }
    }

    nonisolated static func phrase(_ problem: UpdateFeedProblem) -> String {
        switch problem {
        case .notJSON: "the answer is not JSON (a Wi-Fi sign-in page can do this)"
        case .notAnObject: "the answer is JSON, but not an object"
        case .noBuild: "it has no build number"
        case .badBuild: "its build number is not a positive whole number"
        case .unqualifiedChannel: "it describes a build that has not been approved for stable release"
        }
    }
}
