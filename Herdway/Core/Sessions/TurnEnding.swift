import Foundation

// MARK: - Why it stopped (RECORD_PLAN T89)
//
// A person who comes back to a stopped session asks whether it was their quota, the service or their own Wi-Fi, and
// both agents already wrote the answer down. Claude Code ends such a turn with an assistant record marked
// `isApiErrorMessage`, whose `error` names the kind and whose text is one of the binary's own sentences ("You've hit
// your session limit · resets 2:20am (America/New_York)", "API Error: Connection lost mid-response. The response above
// may be incomplete."); an Escape writes a user record "[Request interrupted by user]"; its own continue-at-reset writes
// `informational` records. Codex ends the turn with `task_complete` carrying `error {codex_error_info, message}`, or
// with `turn_aborted {reason}`. Every sentence and shape here was read from the Claude Code 2.1.294 binary's strings and
// from codex-rs at rust-v0.162.0-alpha.17.2 on 2026-10-09; the delivery record names the offsets and files.
//
// What is kept is the agent's kind, the family of its sentence, a limit's window and reset, the record's time and its
// line — never the sentence itself (RECORD_PLAN §3 rule 4), which the inspector reads back from the transcript. The one
// exception the plan allows is the free text of an error the catalogue cannot name, cut at 120 characters: that is all
// there is to say about it, and it is the agent's message, not the person's words.

/// One turn that did not simply finish, as its agent recorded it.
struct TurnEnding: Codable, Hashable, Sendable {
    /// What the column, the chips and the counts call it. Short words for a short list: a person does something
    /// different about "limit" than about "lost connection", and the agent's own sentence is one click away for the rest.
    enum Kind: String, Codable, Sendable, CaseIterable {
        /// A usage, spend, credit or rate limit the agent said the account had reached.
        case limit
        /// Positive evidence in the agent’s terminal record.
        case finished
        /// The service said it was overloaded, under high load, or limiting requests that were not the person's limit.
        case overloaded
        /// The request went out and the reply broke off, before any of it arrived or part way through: the connection was
        /// lost or dropped, the Mac slept, the stream stalled or came malformed.
        case lostConnection
        /// The request did not get through: the agent could not connect or reach the server, was refused, found no route
        /// or proxy, refused a certificate, or had no response before its time-out.
        case couldNotConnect
        /// Any other error the agent recorded — "Server error mid-response" among them: its sentence names the server,
        /// not the connection.
        case error
        /// The person stopped the turn.
        case stoppedByYou
        /// The agent ended the turn for a reason of its own (Codex's `replaced`, `review_ended`, `budget_limited`).
        case aborted

        /// The column's word.
        var label: String {
            switch self {
            case .finished: "finished"
            case .limit: "limit"
            case .overloaded: "overloaded"
            case .lostConnection: "lost connection"
            case .couldNotConnect: "could not connect"
            case .error: "error"
            case .stoppedByYou: "stopped by you"
            case .aborted: "ended by the agent"
            }
        }

        /// The diagnostic report's and the Overview's plural phrase: "3 on a lost connection".
        var reportLabel: String {
            switch self {
            case .finished: "finished"
            case .limit: "limit"
            case .overloaded: "overloaded"
            case .lostConnection: "lost connection"
            case .couldNotConnect: "could not connect"
            case .error: "other error"
            case .stoppedByYou: "stopped by you"
            case .aborted: "ended by the agent"
            }
        }

        /// Whether the person did it. Their own Escape is history, not news: it is counted but never makes a line of its
        /// own on the Overview.
        var isPersons: Bool { self == .stoppedByYou }
        /// The "Ended on an error" chip: every ending that was neither a limit nor the person.
        var isError: Bool { self == .overloaded || self == .lostConnection || self == .couldNotConnect || self == .error || self == .aborted }
    }

    /// The window or allowance a limit belongs to, named from the agent's own record — its sentence, or the
    /// `quotaLimits.rateLimitType` Claude Code writes on the same record — and never from the quota cache.
    enum Window: String, Codable, Sendable, CaseIterable {
        /// Claude Code's "session limit": the 5-hour window (`five_hour`).
        case session
        /// "weekly limit": the 7-day window (`seven_day`).
        case weekly
        /// A model's own weekly window: "Opus limit", "Sonnet limit", "Fable limit".
        case opus, sonnet, fable
        /// "usage credit limit", "out of usage credits", "requires usage credits", "Credit balance is too low".
        case credits
        /// A spend cap or a team's shared budget.
        case spend
        /// An organisation's or a seat's allowance: "Your org is out of usage", "Your seat type doesn't include…".
        case allowance
        /// "usage limit" with nothing more — Codex's always, and Claude Code's when its record names no window.
        case usage

        var label: String {
            switch self {
            case .session: "session limit (5-hour window)"
            case .weekly: "weekly limit"
            case .opus: "Opus limit"
            case .sonnet: "Sonnet limit"
            case .fable: "Fable limit"
            case .credits: "usage credits"
            case .spend: "spend limit"
            case .allowance: "your organisation's allowance"
            case .usage: "usage limit"
            }
        }

        /// From `quotaLimits.rateLimitType`.
        init?(rateLimitType: String?) {
            switch rateLimitType {
            case "five_hour": self = .session
            case "seven_day": self = .weekly
            case "seven_day_opus": self = .opus
            case "seven_day_sonnet": self = .sonnet
            case "seven_day_overage_included": self = .fable
            case "overage": self = .credits
            default: return nil
            }
        }
    }

    /// Which of the agent's own sentences the record carried, where the catalogue knows it. Kept instead of the text.
    enum Sentence: String, Codable, Sendable, CaseIterable {
        case sessionLimit, weeklyLimit, modelLimit, creditLimit, spendLimit, allowance, usageLimit, rejected429, noResponseRequested
        case highLoad, repeated529, serverLimiting, atCapacity
        case connectionLost, computerSlept, streamMalformed, stalled, stoppedArriving, partialResponse
        case couldNotConnect, certificate, noResponse, timedOut
        case serverError, serverErrorMidResponse, promptTooLong, requestTooLarge, autocompactThrashing, outputLimit
        case creditBalance, authentication
        case interrupted, interruptedForToolUse
    }

    /// Claude Code's own continue-at-reset, from the `informational` records after a limit (`/rate-limit-options`).
    enum AutoContinue: String, Codable, Sendable {
        /// "Usage limit reached · continuing automatically at 3am · esc to cancel".
        case armed
        /// "Usage limit reset · continuing automatically", "Usage limit available again · continuing now": it did.
        case resumed
        /// "Automatic continue cancelled · …".
        case cancelled
        /// It was armed and then did not run: turned off, stopped, blocked, or the reset came with no one there.
        case didNotRun
    }

    var kind: Kind
    /// The agent's own word for it, verbatim: Claude Code's `error` (`rate_limit`, `server_error`…), Codex's
    /// `codex_error_info` or its abort `reason`. Nil for an interruption, and for a Claude Code error record with no kind.
    var code: String?
    var sentence: Sentence?
    /// For a limit: which window or allowance, from the agent's record.
    var window: Window?
    /// For a limit: the reset as the agent wrote it — "2:20am (America/New_York)", "Sep 29th, 2026 3:05 AM".
    var resetText: String?
    /// The reset as an instant: Claude Code's `quotaLimits.resetsAt`, or Codex's "try again at" time.
    var resetsAt: Date?
    /// An error the catalogue does not name: the agent's message, at most `messageLimit` characters.
    var message: String?
    /// The record's own time.
    var at: Date?
    /// The record's line in the transcript, 1-based as `JSONL.forEachLine` counts — where the inspector reads it back.
    var record: Int
    var autoContinue: AutoContinue?
    /// The turn's start when this result was recorded. Later prompts must not
    /// change its duration in reconstructed follow-up counts. Nil in older caches.
    var turnStartedAt: Date? = nil

    /// The longest free text kept for an error no catalogue entry names (RECORD_PLAN T89, Build 2).
    static let messageLimit = 120
}

// MARK: - Claude Code

extension TurnEnding {
    /// The sentence families of Claude Code 2.1.294's API-error records, each matched by a phrase its sentence carries.
    /// No phrase is a substring of another today, so the order is only a tie-break, kept most specific first for a
    /// sentence a later build writes with two of them. A sentence none of these matches is kept as a message
    /// (`messageLimit`) under the kind its `error` names.
    ///
    /// Two phrases from the plan are not here because the binary never writes them to a transcript: "…fast limit" (fast
    /// mode's limit is a notification only) and "experiencing high demand for <model>" (how the terminal displays the
    /// stored "Opus is experiencing high load…").
    static let claudeCatalogue: [(needle: String, sentence: Sentence, kind: Kind, window: Window?)] = [
        ("temporarily limiting requests", .serverLimiting, .overloaded, nil),
        ("experiencing high load", .highLoad, .overloaded, nil),
        ("Repeated 529", .repeated529, .overloaded, nil),
        ("hit your session limit", .sessionLimit, .limit, .session),
        ("hit your weekly limit", .weeklyLimit, .limit, .weekly),
        ("hit your Opus limit", .modelLimit, .limit, .opus),
        ("hit your Sonnet limit", .modelLimit, .limit, .sonnet),
        ("hit your Fable limit", .modelLimit, .limit, .fable),
        ("reached your Fable limit", .modelLimit, .limit, .fable),
        ("usage credit limit", .creditLimit, .limit, .credits),
        ("out of usage credits", .creditLimit, .limit, .credits),
        ("requires usage credits", .creditLimit, .limit, .credits),
        ("Usage credits required", .creditLimit, .limit, .credits),
        ("Credit balance is too low", .creditBalance, .limit, .credits),
        ("spend limit", .spendLimit, .limit, .spend),
        ("shared budget", .spendLimit, .limit, .spend),
        ("org is out of usage", .allowance, .limit, .allowance),
        ("seat type doesn't include", .allowance, .limit, .allowance),
        ("usage allocation has been disabled", .allowance, .limit, .allowance),
        ("usage limit is set to $0", .allowance, .limit, .allowance),
        ("service is disabled for your org", .allowance, .limit, .allowance),
        ("monthly usage limit", .allowance, .limit, .allowance),
        ("individual usage limit", .allowance, .limit, .allowance),
        ("hit your usage limit", .usageLimit, .limit, .usage),
        ("hit your limit", .usageLimit, .limit, .usage),
        ("Request rejected (429)", .rejected429, .limit, nil),
        ("No response requested.", .noResponseRequested, .limit, nil),
        ("Server error mid-response", .serverErrorMidResponse, .error, nil),
        ("computer was asleep", .computerSlept, .lostConnection, nil),
        ("Connection lost", .connectionLost, .lostConnection, nil),
        ("Connection closed before", .connectionLost, .lostConnection, nil),
        ("Connection to the API was lost", .connectionLost, .lostConnection, nil),
        ("Connection dropped", .connectionLost, .lostConnection, nil),
        ("went to sleep", .computerSlept, .lostConnection, nil),
        ("stream was malformed", .streamMalformed, .lostConnection, nil),
        ("stalled before a response", .stalled, .lostConnection, nil),
        ("stopped arriving", .stoppedArriving, .lostConnection, nil),
        ("never arrived", .partialResponse, .lostConnection, nil),
        ("SSL certificate", .certificate, .couldNotConnect, nil),
        ("Self-signed certificate", .certificate, .couldNotConnect, nil),
        ("SSL error", .certificate, .couldNotConnect, nil),
        ("Unable to connect to API", .couldNotConnect, .couldNotConnect, nil),
        ("Can't reach the API server", .couldNotConnect, .couldNotConnect, nil),
        ("No internet route", .couldNotConnect, .couldNotConnect, nil),
        ("Connection refused", .couldNotConnect, .couldNotConnect, nil),
        ("connect through your proxy", .couldNotConnect, .couldNotConnect, nil),
        ("No response from API", .noResponse, .couldNotConnect, nil),
        ("Request timed out", .timedOut, .couldNotConnect, nil),
        ("server-side issue", .serverError, .error, nil),
        ("Prompt is too long", .promptTooLong, .error, nil),
        ("Request too large", .requestTooLarge, .error, nil),
        ("Autocompact is thrashing", .autocompactThrashing, .error, nil),
        ("output token maximum", .outputLimit, .error, nil),
        ("context window limit", .outputLimit, .error, nil),
        ("Not logged in", .authentication, .error, nil),
        ("Login expired", .authentication, .error, nil),
        ("OAuth token revoked", .authentication, .error, nil),
        ("Invalid API key", .authentication, .error, nil),
        ("Please run /login", .authentication, .error, nil),
        ("Authentication error", .authentication, .error, nil),
        ("account is on hold", .authentication, .error, nil),
    ]

    /// The ending a Claude Code assistant record marked `isApiErrorMessage` describes.
    ///
    /// A limit's window comes from the sentence first and `quotaLimits.rateLimitType` second; its reset from
    /// `quotaLimits.resetsAt` — epoch seconds Claude Code writes on the same record, on all 30 of this Mac's limit records —
    /// and from the sentence's own reset text only where that is missing.
    static func claudeAPIError(_ record: [String: Any], text: String, line: Int) -> TurnEnding {
        let code = record.string("error")?.nonEmpty
        let at = ClaudeTranscripts.date(record.string("timestamp"))
        let entry = claudeCatalogue.first { text.contains($0.needle) }
        let quota = record.dict("quotaLimits")
        var kind = entry?.kind ?? (code.map(Self.kind(code:)) ?? .error)
        // A limit the catalogue does not name is still a limit when Claude Code's own record carries `quotaLimits` (a
        // `rate_limit` word is a limit through `kind(code:)` already).
        if entry == nil, kind == .error, quota != nil { kind = .limit }
        var ending = TurnEnding(kind: kind, code: code, sentence: entry?.sentence, window: entry?.window, at: at, record: line)
        if kind == .limit {
            if ending.window == nil || ending.window == .usage, let w = Window(rateLimitType: quota?.string("rateLimitType")) { ending.window = w }
            ending.resetText = claudeResetText(text)
            if let seconds = quota?.double("resetsAt"), let resets = Date(recordedSeconds: seconds > 1e11 ? seconds / 1000 : seconds) {
                ending.resetsAt = resets
            } else {
                ending.resetsAt = ending.resetText.flatMap { claudeReset($0, after: at) }
            }
        }
        if entry == nil, !text.isEmpty { ending.message = String(text.prefix(messageLimit)) }
        return ending
    }

    /// The person's Escape: "[Request interrupted by user]" or "[Request interrupted by user for tool use]", the only two
    /// markers the binary writes.
    static func claudeInterruption(text: String, at: Date?, line: Int) -> TurnEnding? {
        let marker = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let sentence: Sentence
        switch marker {
        case "[Request interrupted by user]": sentence = .interrupted
        case "[Request interrupted by user for tool use]": sentence = .interruptedForToolUse
        default: return nil
        }
        return TurnEnding(kind: .stoppedByYou, sentence: sentence,
                          at: at, record: line)
    }

    /// What an `informational` record says about Claude Code continuing on its own, or nil when it says nothing about it.
    static func claudeAutoContinue(_ content: String) -> AutoContinue? {
        if content.hasPrefix("Automatic continue cancelled") { return .cancelled }
        if content.hasPrefix("Automatic continue") || content.hasPrefix("Usage limit has reset · press enter") { return .didNotRun }
        if content.hasPrefix("Usage limit reset · continuing") || content.hasPrefix("Usage limit available again") { return .resumed }
        if content.hasPrefix("Usage limit reached") && content.contains("continuing automatically") { return .armed }
        return nil
    }

    /// "2:20am" out of "Usage limit reached · continuing automatically at 2:20am · esc to cancel": the reset an armed
    /// notice names, for the one that has no limit record of its own to take it from (`RecordedOutcomes.noteAutoContinue`).
    static func claudeAutoContinueReset(_ content: String) -> String? {
        guard let marker = content.range(of: "continuing automatically at ") else { return nil }
        var tail = content[marker.upperBound...]
        if let dot = tail.range(of: " · ") { tail = tail[..<dot.lowerBound] }
        let t = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// "2:20am (America/New_York)" out of "You've hit your session limit · resets 2:20am (America/New_York)".
    static func claudeResetText(_ text: String) -> String? {
        guard let marker = text.range(of: "resets ") else { return nil }
        var tail = text[marker.upperBound...]
        if let dot = tail.range(of: " · ") { tail = tail[..<dot.lowerBound] }
        if let newline = tail.firstIndex(of: "\n") { tail = tail[..<newline] }
        let t = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The instant a reset names, in the zone the sentence gives: a time of day — the next one after the record — or a
    /// date and a time ("Oct 12, 3pm", "Jan 2, 2027, 9am"). Used only where `quotaLimits.resetsAt` is missing.
    static func claudeReset(_ text: String, after recordTime: Date?) -> Date? {
        guard let recordTime else { return nil }
        var zone = TimeZone.current
        var body = text
        if let open = text.lastIndex(of: "("), let close = text.lastIndex(of: ")"), open < close {
            if let z = TimeZone(identifier: String(text[text.index(after: open)..<close])) { zone = z }
            body = String(text[..<open]).trimmingCharacters(in: .whitespaces)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        // What the text leaves out comes from the start of the record's day: "3pm" is 15:00 — with the record's own time
        // as the default it was 15 and the minute the record was written, which moved the reset and split one event — and
        // "Oct 12, 3pm" takes the record's year.
        let dayStart = calendar.startOfDay(for: recordTime)
        func formatter(_ format: String) -> DateFormatter {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = zone; f.dateFormat = format
            f.defaultDate = dayStart
            return f
        }
        let upper = body.replacingOccurrences(of: "am", with: "AM").replacingOccurrences(of: "pm", with: "PM")
        for format in ["h:mma", "ha"] {
            guard let parsed = formatter(format).date(from: upper) else { continue }
            let hm = calendar.dateComponents([.hour, .minute], from: parsed)
            return calendar.nextDate(after: recordTime.addingTimeInterval(-60), matching: hm, matchingPolicy: .nextTime)
        }
        for format in ["MMM d, yyyy, h:mma", "MMM d, yyyy, ha", "MMM d, h:mma", "MMM d, ha"] {
            guard var d = formatter(format).date(from: upper) else { continue }
            // A date with no year is the next such date: a reset read in late December can fall in January.
            if !format.contains("yyyy"), d < recordTime.addingTimeInterval(-86_400), let next = calendar.date(byAdding: .year, value: 1, to: d) { d = next }
            return d
        }
        return nil
    }
}

// MARK: - Codex

extension TurnEnding {
    /// A `task_complete` that carries an `error`, or nil for one that finished.
    ///
    /// `codex_error_info` is a snake-case word for the plain variants (`usage_limit_exceeded`, `server_overloaded`,
    /// `other`…) and a one-key object for the ones that carry data — `{"http_connection_failed":{"http_status_code":null}}`
    /// — whose key is the word (codex-rs `protocol/src/codex_error_info.rs`). Over 30 days here: `usage_limit_exceeded`
    /// 34, `other` 12, `server_overloaded` 10, `internal_server_error` 2, `http_connection_failed` 1.
    static func codexComplete(_ payload: [String: Any], at: Date?, line: Int) -> TurnEnding? {
        guard payload.string("type") == "task_complete" else { return nil }
        guard let (code, message) = codexError(payload["error"]) else {
            guard payload["error"] == nil || payload["error"] is NSNull else { return TurnEnding(kind: .error, at: at, record: line) }
            return TurnEnding(kind: .finished, at: at, record: line)
        }
        let word = code ?? "other"
        var ending = TurnEnding(kind: kind(code: word), code: word, at: at, record: line)
        switch word {
        case "usage_limit_exceeded":
            ending.sentence = .usageLimit
            ending.window = .usage
            if let m = message {
                ending.resetText = codexResetText(m)
                ending.resetsAt = ending.resetText.flatMap { codexReset($0, recordedAt: at) }
            }
        case "server_overloaded":
            ending.sentence = .atCapacity
        default:
            // Codex's own message is all there is to say about an `other` (stream disconnected, a remote compaction that
            // failed, the context length), and the plan prints it with no kind word of Herdway's beside it.
            if let m = message?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty { ending.message = String(m.prefix(messageLimit)) }
        }
        return ending
    }

    /// What a `task_complete`'s `error` names: the `codex_error_info` word — written plain, or as the one key of the object
    /// the variants that carry data are written as — and the message. A bare string is a message with no word. Nil when
    /// the turn has no error. Live Runtime reads a thread's ending here too, so its card and the thread's row cannot name
    /// one ending two ways: the live card had called `{"http_connection_failed":{…}}` "an error" and shown a bare string
    /// as its own words.
    static func codexError(_ error: Any?) -> (code: String?, message: String?)? {
        switch error {
        case let e as [String: Any]:
            let info = e["codex_error_info"]
            let code = (info as? String) ?? (info as? [String: Any])?.keys.sorted().first
            return (code?.nonEmpty, e.string("message"))
        case let s as String where !s.isEmpty:
            return (nil, s)
        default:
            return nil
        }
    }

    /// A `turn_aborted`: the person's `interrupted`, or a reason of Codex's own (`replaced`, `review_ended`, `budget_limited`).
    /// A reason this build has not seen is filed as ended by the agent, where `kind(code:)` would say error: an abort is
    /// Codex's decision, and only `interrupted` is the person's.
    static func codexAborted(_ payload: [String: Any], at: Date?, line: Int) -> TurnEnding? {
        guard payload.string("type") == "turn_aborted" else { return nil }
        let reason = payload.string("reason")?.nonEmpty
        if reason == nil || reason == "interrupted" { return TurnEnding(kind: .stoppedByYou, code: reason, sentence: .interrupted, at: at, record: line) }
        return TurnEnding(kind: .aborted, code: reason, at: at, record: line)
    }

    /// "Sep 29th, 2026 3:05 AM" out of "…or try again at Sep 29th, 2026 3:05 AM.", and "9:41 AM" out of "…or try again at
    /// 9:41 AM.".
    ///
    /// Codex writes the date only when the reset falls on another local day than the message (codex-rs
    /// `protocol/src/error.rs` `format_retry_timestamp`: `%-I:%M %p`, else `%b %-d{suffix}, %Y %-I:%M %p`), and opens the
    /// clause with a capital for the plans whose sentence has nothing before it ("You've hit your usage limit. Try again
    /// at …"). Read for the dated form alone, 13 of the 85 usage-limit messages in one Mac's rollouts — the ones that
    /// reset soonest — had no reset, clustered by day instead of by window, and never reached the quota card (found by
    /// the hunt of 2026-10-10).
    static func codexResetText(_ message: String) -> String? {
        for pattern in [#"[Tt]ry again at [A-Z][a-z]{2} \d{1,2}(st|nd|rd|th)?, \d{4} \d{1,2}:\d{2} ?[AP]M"#,
                        #"[Tt]ry again at \d{1,2}:\d{2} ?[AP]M"#] {
            guard let r = message.range(of: pattern, options: .regularExpression) else { continue }
            return String(message[r].dropFirst("try again at ".count))
        }
        return nil
    }

    /// The instant Codex's reset names, in this Mac's zone: Codex prints local time. A time with no date is that time on
    /// the record's own local day — the one case in which Codex leaves the date out.
    static func codexReset(_ text: String, recordedAt: Date? = nil) -> Date? {
        let cleaned = text.replacingOccurrences(of: #"(\d)(st|nd|rd|th)"#, with: "$1", options: .regularExpression)
        for format in ["MMM d, yyyy h:mm a", "MMM d, yyyy h:mma"] {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = format
            if let d = f.date(from: cleaned) { return d }
        }
        guard let recordedAt else { return nil }
        let day = Calendar(identifier: .gregorian).startOfDay(for: recordedAt)
        for format in ["h:mm a", "h:mma"] {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = format
            f.defaultDate = day
            if let d = f.date(from: cleaned) { return d }
        }
        return nil
    }
}

// MARK: - The one mapping live and history share

extension TurnEnding {
    /// The kind an agent's own word names: Claude Code's `error`, Codex's `codex_error_info` or abort reason.
    /// `LiveStateCopy.problem`, which words a live turn's ending, is drawn from `liveWords` beside it, and a test holds
    /// the two together, so Live Runtime and the Sessions column cannot file one ending under two kinds.
    static func kind(code raw: String) -> Kind {
        switch raw.lowercased() {
        case "usage_limit_exceeded", "usage_limit_reached", "rate_limit", "rate_limit_exceeded", "rate_limit_error",
             "rate_limited", "billing_error": .limit
        case "server_overloaded", "overloaded_error", "overloaded", "flex_unavailable": .overloaded
        case "response_stream_disconnected": .lostConnection
        case "http_connection_failed", "response_stream_connection_failed": .couldNotConnect
        case "interrupted": .stoppedByYou
        // Codex's own turn or session budget, a turn replaced by the next one, a review that ended: the agent's reasons,
        // not the account's limit and not the person.
        case "replaced", "review_ended", "budget_limited", "session_budget_exceeded": .aborted
        default: .error
        }
    }

    /// The word a live card says for `ending`: the agent's own where it names the same kind, else the word for the kind —
    /// so `liveWords` and `kind(code:)` read one ending as Sessions files it.
    static func liveCode(for ending: TurnEnding) -> String {
        if let code = ending.code, kind(code: code) == ending.kind { return code }
        switch ending.kind {
        case .finished: return "finished"
        case .limit: return "usage_limit_reached"
        case .overloaded: return "overloaded"
        case .lostConnection: return "response_stream_disconnected"
        case .couldNotConnect: return "http_connection_failed"
        case .error: return "error"
        case .stoppedByYou: return "interrupted"
        case .aborted: return ending.code ?? "replaced"
        }
    }

    /// Why a turn ended without finishing, in a few words: the agents' own kinds where they name something a person
    /// can act on, "an error" for the ones that name nothing (`other`), and a kind this build has never seen printed as
    /// written with its underscores opened up. Moved here from `LiveStateCopy.problem`; the connection kinds, which the
    /// live card could not read before `codexError`, print the column's own words.
    static func liveWords(code raw: String) -> String {
        switch raw.lowercased() {
        case "usage_limit_exceeded", "usage_limit_reached": return "usage limit reached"
        case "server_overloaded", "overloaded_error", "overloaded": return "server overloaded"
        case "internal_server_error", "server_error", "api_error": return "server error"
        // The connection kinds Codex writes as one-key objects, in the words the Sessions column files them under.
        case "http_connection_failed", "response_stream_connection_failed": return TurnEnding.Kind.couldNotConnect.label
        case "response_stream_disconnected": return TurnEnding.Kind.lostConnection.label
        // Claude Code writes `rate_limit` for its session and weekly limits too: all 52 such records on the Mac
        // this was checked on read "You've hit your … limit" (review, 2026-10-04).
        case "rate_limit": return "usage or rate limit reached"
        case "rate_limit_error", "rate_limited": return "rate limited"
        case "budget_limited": return "budget limit reached"
        case "replaced": return "replaced by another turn"
        case "review_ended": return "review ended"
        case "", "other", "error", "unknown": return "an error"
        default:
            let words = raw.replacingOccurrences(of: "_", with: " ")
            return words.count > 40 ? String(words.prefix(39)) + "…" : words
        }
    }
}
