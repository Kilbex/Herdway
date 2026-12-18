import Foundation
import Testing
@testable import Herdway

/// T89 (docs/RECORD_PLAN.md): every sentence family of Claude Code 2.1.294's API-error records, the interruptions, the
/// continue-at-reset records, every Codex error kind and abort reason, the resets, and the one mapping live and history
/// share. The sentences are the binary's own (docs/RECORD_DELIVERY.md names their offsets).
@Suite struct TurnEndingCatalogueTests {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)   // 2026-09-21 13:46:40 UTC

    private func claude(_ text: String, code: String? = nil, quota: [String: Any]? = nil) -> TurnEnding {
        var record: [String: Any] = ["type": "assistant", "isApiErrorMessage": true, "timestamp": "2026-09-21T13:46:40.000Z"]
        if let code { record["error"] = code }
        if let quota { record["quotaLimits"] = quota }
        return TurnEnding.claudeAPIError(record, text: text, line: 7)
    }

    @Test func limitSentencesNameTheirWindow() {
        let session = claude("You've hit your session limit · resets 2:20am (America/New_York)", code: "rate_limit")
        #expect(session.kind == .limit && session.window == .session && session.sentence == .sessionLimit)
        #expect(session.resetText == "2:20am (America/New_York)")
        #expect(session.record == 7)
        let weekly = claude("You've hit your weekly limit · resets Oct 12, 3pm (America/New_York)", code: "rate_limit")
        #expect(weekly.window == .weekly && weekly.resetText == "Oct 12, 3pm (America/New_York)")
        #expect(claude("You've hit your Opus limit · resets 3am (Europe/London)", code: "rate_limit").window == .opus)
        #expect(claude("You've hit your Sonnet limit", code: "rate_limit").window == .sonnet)
        #expect(claude("You've reached your Fable limit. Run /usage-credits to continue.", code: "rate_limit").window == .fable)
        #expect(claude("You're out of usage credits · resets 3am (UTC)", code: "rate_limit").window == .credits)
        #expect(claude("You've hit your org's monthly spend limit · ask your admin for a higher limit", code: "rate_limit").window == .spend)
        #expect(claude("You've hit your team's shared budget · raise it at https://claude.ai/admin-settings/usage", code: "rate_limit").window == .spend)
        #expect(claude("Your org is out of usage · contact your admin", code: "rate_limit").window == .allowance)
        #expect(claude("Your seat type doesn't include usage credits", code: "rate_limit").window == .allowance)
        #expect(claude("You've hit your usage limit · resets 9am (UTC)", code: "rate_limit").window == .usage)
        let credit = claude("Credit balance is too low", code: "billing_error")
        #expect(credit.kind == .limit && credit.window == .credits && credit.sentence == .creditBalance)
    }

    @Test func theRecordsOwnQuotaLimitsDecideTheResetAndAGenericWindow() {
        let resets = 1_790_006_400.0
        let e = claude("You've hit your session limit · resets 2:20am (America/New_York)", code: "rate_limit",
                       quota: ["status": "rejected", "resetsAt": resets, "rateLimitType": "five_hour"])
        #expect(e.resetsAt == Date(timeIntervalSince1970: resets), "quotaLimits.resetsAt wins over the sentence")
        let generic = claude("You've hit your usage limit · resets 9am (UTC)", code: "rate_limit",
                             quota: ["resetsAt": resets, "rateLimitType": "seven_day"])
        #expect(generic.window == .weekly, "a generic sentence takes its window from rateLimitType")
        let noSentence = claude("No response requested.", code: "rate_limit", quota: ["resetsAt": resets, "rateLimitType": "five_hour"])
        #expect(noSentence.kind == .limit && noSentence.window == .session)
    }

    /// A sentence the catalogue does not know, on a record whose own `quotaLimits` says the account hit a limit, is a limit
    /// whatever its `error` word; an epoch in milliseconds reads as the same instant; and a reset written in the very
    /// minute the record was is that minute, not the next day's (mutation check, 2026-10-09).
    @Test func theRecordsOwnQuotaLimitsMakeAnUnknownSentenceALimit() throws {
        let unknown = claude("Something this build has never said", code: nil, quota: ["status": "rejected", "rateLimitType": "five_hour"])
        #expect(unknown.kind == .limit && unknown.window == .session)
        #expect(claude("Something this build has never said", code: "invalid_request").kind == .error, "no quota record: not a limit")
        let seconds = 1_790_006_400.0
        let inMs = claude("You've hit your session limit", code: "rate_limit", quota: ["resetsAt": seconds * 1000])
        #expect(inMs.resetsAt == Date(timeIntervalSince1970: seconds))
        let ny = try #require(TimeZone(identifier: "America/New_York"))
        var cal = Calendar(identifier: .gregorian); cal.timeZone = ny
        let written = try #require(cal.date(from: DateComponents(year: 2026, month: 9, day: 30, hour: 2, minute: 20, second: 30)))
        let reset = try #require(TurnEnding.claudeReset("2:20am (America/New_York)", after: written))
        #expect(cal.dateComponents([.day, .hour, .minute], from: reset) == DateComponents(day: 30, hour: 2, minute: 20), "the same minute, not tomorrow")
    }

    @Test func connectionAndCapacitySentencesAreNotLimits() {
        let lost = claude("API Error: Connection lost mid-response. The response above may be incomplete.", code: "server_error")
        #expect(lost.kind == .lostConnection && lost.sentence == .connectionLost && lost.message == nil && lost.resetText == nil)
        #expect(claude("API Error: Connection lost before a response was produced. Try again.", code: "server_error").kind == .lostConnection)
        #expect(claude("API Error: Your computer went to sleep mid-response. The response above may be incomplete.", code: "server_error").sentence == .computerSlept)
        #expect(claude("API Error: The response stream was malformed. The response above may be incomplete.", code: "server_error").sentence == .streamMalformed)
        #expect(claude("API Error: The response stalled before a response was produced. Try again.", code: "server_error").sentence == .stalled)
        #expect(claude("API Error: The response stopped arriving. The response above may be incomplete.", code: "server_error").sentence == .stoppedArriving)
        #expect(claude("API Error: Part of the response never arrived. The response above may be incomplete.", code: "server_error").sentence == .partialResponse)
        #expect(claude("API Error: Connection dropped (ECONNRESET)", code: "server_error").kind == .lostConnection)
        #expect(claude("API Error: Connection to the API was lost (ECONNRESET). This is usually temporary — try again.", code: "server_error").kind == .lostConnection)
        let connect = claude("API Error: Unable to connect to API (ECONNREFUSED)", code: "server_error")
        #expect(connect.kind == .couldNotConnect)
        #expect(claude("API Error: Unable to connect to API: SSL certificate has expired", code: "server_error").sentence == .certificate)
        #expect(claude("API Error: No response from API (waited 10 min). If a proxy…", code: "server_error").kind == .couldNotConnect)
        #expect(claude("Request timed out", code: "server_error").sentence == .timedOut)
        // "not your usage limit" carries "usage limit" too: the catalogue reads the more specific phrase first.
        let throttled = claude("API Error: Server is temporarily limiting requests (not your usage limit) · this may be a temporary capacity issue.", code: "rate_limit")
        #expect(throttled.kind == .overloaded && throttled.sentence == .serverLimiting)
        #expect(claude("Opus is experiencing high load, please use /model to switch to Sonnet", code: "rate_limit").kind == .overloaded)
        #expect(claude("API Error: Repeated 529 Overloaded errors. The API is at capacity — this is usually temporary.", code: "server_error").kind == .overloaded)
        #expect(claude("API Error: Server error mid-response. The response above may be incomplete.", code: "server_error").kind == .error)
        #expect(claude("Prompt is too long", code: "invalid_request").sentence == .promptTooLong)
        #expect(claude("Login expired · Please run /login", code: "authentication_failed").sentence == .authentication)
    }

    /// RECORD_PLAN T89's acceptance: a fixture for every sentence in the catalogue, each written as the Claude Code 2.1.294
    /// binary writes it (its strings, read 2026-10-09), and a catalogue entry with no fixture fails here.
    @Test func everySentenceInTheCatalogueHasAFixture() {
        typealias Row = (text: String, code: String, kind: TurnEnding.Kind, sentence: TurnEnding.Sentence, window: TurnEnding.Window?)
        let rows: [Row] = [
            ("API Error: Server is temporarily limiting requests (not your usage limit) · this may be a temporary capacity issue.", "rate_limit", .overloaded, .serverLimiting, nil),
            ("Opus is experiencing high load, please use /model to switch to Sonnet", "rate_limit", .overloaded, .highLoad, nil),
            ("API Error: Repeated 529 Overloaded errors", "server_error", .overloaded, .repeated529, nil),
            ("You've hit your session limit · resets 2:20am (America/New_York)", "rate_limit", .limit, .sessionLimit, .session),
            ("You've hit your weekly limit · resets Oct 12, 3pm (America/New_York)", "rate_limit", .limit, .weeklyLimit, .weekly),
            ("You've hit your Opus limit · resets 3am (Europe/London)", "rate_limit", .limit, .modelLimit, .opus),
            ("You've hit your Sonnet limit · progress saved", "rate_limit", .limit, .modelLimit, .sonnet),
            ("You've hit your Fable limit · resets Oct 12, 3pm (UTC)", "rate_limit", .limit, .modelLimit, .fable),
            ("You've reached your Fable limit.", "rate_limit", .limit, .modelLimit, .fable),
            ("You've hit your usage credit limit · progress saved", "rate_limit", .limit, .creditLimit, .credits),
            ("You're out of usage credits", "rate_limit", .limit, .creditLimit, .credits),
            ("Opus 5 requires usage credits · run /usage-credits to turn them on", "rate_limit", .limit, .creditLimit, .credits),
            ("API Error: Usage credits required for 1M context · run /usage-credits to turn them on", "rate_limit", .limit, .creditLimit, .credits),
            ("Credit balance is too low", "billing_error", .limit, .creditBalance, .credits),
            ("You've hit your org's monthly spend limit", "rate_limit", .limit, .spendLimit, .spend),
            ("You've hit your team's shared budget", "rate_limit", .limit, .spendLimit, .spend),
            ("Your org is out of usage · add funds to continue", "rate_limit", .limit, .allowance, .allowance),
            ("Your seat type doesn't include usage credits", "rate_limit", .limit, .allowance, .allowance),
            ("Your usage allocation has been disabled by your admin", "rate_limit", .limit, .allowance, .allowance),
            ("Your group's usage limit is set to $0", "rate_limit", .limit, .allowance, .allowance),
            ("This service is disabled for your org", "rate_limit", .limit, .allowance, .allowance),
            ("You've hit your org's monthly usage limit", "rate_limit", .limit, .allowance, .allowance),
            ("You've hit your individual usage limit", "rate_limit", .limit, .allowance, .allowance),
            ("You've hit your usage limit · resets 9am (UTC)", "rate_limit", .limit, .usageLimit, .usage),
            ("You've hit your limit · resets 3am (UTC)", "rate_limit", .limit, .usageLimit, .usage),
            ("API Error: Request rejected (429) · this may be a temporary capacity issue.", "rate_limit", .limit, .rejected429, nil),
            ("No response requested.", "rate_limit", .limit, .noResponseRequested, nil),
            ("API Error: Server error mid-response. The response above may be incomplete.", "server_error", .error, .serverErrorMidResponse, nil),
            ("API Error: Connection lost while your computer was asleep", "server_error", .lostConnection, .computerSlept, nil),
            ("API Error: Connection lost mid-response. The response above may be incomplete.", "server_error", .lostConnection, .connectionLost, nil),
            ("API Error: Connection closed before the response finished", "server_error", .lostConnection, .connectionLost, nil),
            ("API Error: Connection to the API was lost (ECONNRESET). This is usually temporary — try again.", "server_error", .lostConnection, .connectionLost, nil),
            ("API Error: Connection dropped (ECONNRESET)", "server_error", .lostConnection, .connectionLost, nil),
            ("API Error: Your computer went to sleep mid-response. The response above may be incomplete.", "server_error", .lostConnection, .computerSlept, nil),
            ("API Error: The response stream was malformed. The response above may be incomplete.", "server_error", .lostConnection, .streamMalformed, nil),
            ("API Error: The response stalled before a response was produced. Try again.", "server_error", .lostConnection, .stalled, nil),
            ("API Error: The response stopped arriving. The response above may be incomplete.", "server_error", .lostConnection, .stoppedArriving, nil),
            ("API Error: Part of the response never arrived. The response above may be incomplete.", "server_error", .lostConnection, .partialResponse, nil),
            ("API Error: Unable to connect to API: SSL certificate verification failed", "server_error", .couldNotConnect, .certificate, nil),
            ("API Error: Unable to connect to API: Self-signed certificate detected", "server_error", .couldNotConnect, .certificate, nil),
            ("API Error: Unable to connect to API: SSL error (ERR_SSL_PROTOCOL_ERROR)", "server_error", .couldNotConnect, .certificate, nil),
            ("API Error: Unable to connect to API (UNKNOWN_CERTIFICATE_VERIFICATION_ERROR)", "server_error", .couldNotConnect, .couldNotConnect, nil),
            ("API Error: Can't reach the API server — check your internet or DNS (ENOTFOUND)", "server_error", .couldNotConnect, .couldNotConnect, nil),
            ("API Error: No internet route — check your connection or VPN (ENETUNREACH)", "server_error", .couldNotConnect, .couldNotConnect, nil),
            ("API Error: Connection refused — a firewall or proxy may be blocking it (ECONNREFUSED)", "server_error", .couldNotConnect, .couldNotConnect, nil),
            ("API Error: Couldn't connect through your proxy (ECONNRESET)", "server_error", .couldNotConnect, .couldNotConnect, nil),
            ("API Error: No response from API (waited 10 min)", "server_error", .couldNotConnect, .noResponse, nil),
            ("Request timed out", "server_error", .couldNotConnect, .timedOut, nil),
            ("API Error: 500 Internal Server Error. This is a server-side issue, usually temporary — try again in a moment.", "server_error", .error, .serverError, nil),
            ("Prompt is too long", "invalid_request", .error, .promptTooLong, nil),
            ("API Error: Request too large (max 32MB). Double press esc to go back and try again.", "invalid_request", .error, .requestTooLarge, nil),
            ("Autocompact is thrashing: the context refilled right after each compaction", "invalid_request", .error, .autocompactThrashing, nil),
            ("API Error: Claude's response exceeded the 32000 output token maximum.", "max_output_tokens", .error, .outputLimit, nil),
            ("The model has reached its context window limit.", "max_output_tokens", .error, .outputLimit, nil),
            ("Not logged in · Please run /login", "authentication_failed", .error, .authentication, nil),
            ("Login expired · Please run /login", "authentication_failed", .error, .authentication, nil),
            ("OAuth token revoked · Please run /login", "authentication_failed", .error, .authentication, nil),
            ("Invalid API key · Please run /login", "authentication_failed", .error, .authentication, nil),
            ("Please run /login · API Error: 401", "authentication_failed", .error, .authentication, nil),
            ("Authentication error · This may be a temporary network issue, please try again", "authentication_failed", .error, .authentication, nil),
            ("Your account is on hold and can't use Claude Code. View details or appeal: https://claude.ai", "authentication_failed", .error, .authentication, nil),
        ]
        for row in rows {
            let e = claude(row.text, code: row.code)
            #expect(e.kind == row.kind && e.sentence == row.sentence && e.window == row.window, "\(row.text)")
            #expect(e.message == nil, "a sentence the catalogue names is not kept as free text: \(row.text)")
        }
        for entry in TurnEnding.claudeCatalogue {
            #expect(rows.contains { $0.text.contains(entry.needle) }, "no fixture for \"\(entry.needle)\"")
        }
    }

    /// A 429 Claude Code places in no window is a rate limit: the week's line says "usage or rate limit", not "usage limit".
    @Test func aRateLimitWithNoWindowIsNotCalledAUsageLimit() {
        var week = InterruptionWeek(since: at)
        week.counts = [.limit: 2]
        week.hasReadRecords = true
        #expect(RecordCopy.weekHeadline(week) == "This week: usage limit reached 2 times")
        week.unnamedLimits = 1
        #expect(RecordCopy.weekHeadline(week) == "This week: usage or rate limit reached 2 times")
    }

    @Test func anUnknownSentenceIsKeptAsTheAgentWroteItUpToTheLimit() {
        let long = "API Error: " + String(repeating: "something new ", count: 30)
        let e = claude(long, code: "unknown")
        #expect(e.kind == .error && e.sentence == nil && e.code == "unknown")
        #expect(e.message == String(long.prefix(TurnEnding.messageLimit)))
        let limit = claude("You've hit something we have not seen", code: "rate_limit")
        #expect(limit.kind == .limit, "Claude Code's own kind says it was a limit")
        // The plan's "fast limit" is a notification, never a record; were it written, it would still be a limit.
        #expect(claude("You've hit your fast limit · resets in 3 min", code: "rate_limit").kind == .limit)
    }

    @Test func interruptionsAndAutoContinue() {
        #expect(TurnEnding.claudeInterruption(text: "[Request interrupted by user]", at: at, line: 3)?.sentence == .interrupted)
        #expect(TurnEnding.claudeInterruption(text: "[Request interrupted by user for tool use]", at: at, line: 3)?.sentence == .interruptedForToolUse)
        #expect(TurnEnding.claudeInterruption(text: "Please stop [Request interrupted by user]", at: at, line: 3) == nil)
        #expect(TurnEnding.claudeAutoContinue("Usage limit reached · continuing automatically at 3am · esc to cancel") == .armed)
        #expect(TurnEnding.claudeAutoContinue("Usage limit reached · continuing automatically at 3am · esc or type to cancel") == .armed, "2.1.280's wording")
        #expect(TurnEnding.claudeAutoContinue("Usage limit reached again · continuing automatically at Oct 12, 3pm · esc to cancel") == .armed)
        #expect(TurnEnding.claudeAutoContinue("Usage limit reset · continuing automatically") == .resumed)
        #expect(TurnEnding.claudeAutoContinue("Usage limit available again · continuing now") == .resumed)
        #expect(TurnEnding.claudeAutoContinue("Automatic continue cancelled · /rate-limit-options to re-arm") == .cancelled)
        #expect(TurnEnding.claudeAutoContinue("Automatic continue stopped after repeated usage-limit hits · this task will not resume on its own") == .didNotRun)
        #expect(TurnEnding.claudeAutoContinue("Usage limit has reset · press enter to continue") == .didNotRun)
        #expect(TurnEnding.claudeAutoContinue("Goal paused · waiting") == nil)
    }

    @Test func claudeResetsAreTheNextSuchTimeInTheirZone() throws {
        let ny = try #require(TimeZone(identifier: "America/New_York"))
        var cal = Calendar(identifier: .gregorian); cal.timeZone = ny
        let written = cal.date(from: DateComponents(year: 2026, month: 9, day: 29, hour: 21, minute: 40, second: 37))!
        let reset = try #require(TurnEnding.claudeReset("2:20am (America/New_York)", after: written))
        #expect(cal.dateComponents([.month, .day, .hour, .minute], from: reset) == DateComponents(month: 9, day: 30, hour: 2, minute: 20))
        let dated = try #require(TurnEnding.claudeReset("Oct 12, 3pm (America/New_York)", after: written))
        #expect(cal.dateComponents([.month, .day, .hour, .minute, .second], from: dated) == DateComponents(month: 10, day: 12, hour: 15, minute: 0, second: 0))
        // A time with no minutes is on the hour, whatever minute the record was written in — read as 3:40, two records
        // of one limit written a minute apart named two resets and made two events (record probe, 2026-10-09).
        let onTheHour = try #require(TurnEnding.claudeReset("3am (America/New_York)", after: written))
        #expect(cal.dateComponents([.day, .hour, .minute, .second], from: onTheHour) == DateComponents(day: 30, hour: 3, minute: 0, second: 0))
        let aMinuteLater = try #require(TurnEnding.claudeReset("3am (America/New_York)", after: written.addingTimeInterval(60)))
        #expect(aMinuteLater == onTheHour)
        let withYear = try #require(TurnEnding.claudeReset("Jan 2, 2027, 9am (America/New_York)", after: written))
        #expect(cal.component(.year, from: withYear) == 2027)
        #expect(TurnEnding.claudeReset("whenever", after: written) == nil)
    }

    @Test func codexEndings() throws {
        func complete(_ error: Any) -> TurnEnding? {
            TurnEnding.codexComplete(["type": "task_complete", "turn_id": "t", "error": error], at: at, line: 9)
        }
        let limit = try #require(complete(["codex_error_info": "usage_limit_exceeded",
                                           "message": "You’ve hit your usage limit. Visit https://chatgpt.com/codex/settings/usage to purchase more credits or try again at Sep 29th, 2026 3:05 AM."]))
        #expect(limit.kind == .limit && limit.window == .usage && limit.resetText == "Sep 29th, 2026 3:05 AM")
        #expect(limit.resetsAt != nil && limit.message == nil)
        #expect(complete(["codex_error_info": "server_overloaded", "message": "Selected model is at capacity. Please try a different model."])?.kind == .overloaded)
        #expect(complete(["codex_error_info": "internal_server_error", "message": "We’re currently experiencing high demand"])?.kind == .error)
        let other = try #require(complete(["codex_error_info": "other", "message": "stream disconnected before completion: Transport error: network error"]))
        #expect(other.kind == .error && other.message?.hasPrefix("stream disconnected") == true, "Codex's own words, no kind of Herdway's")
        let object = try #require(complete(["codex_error_info": ["http_connection_failed": ["http_status_code": NSNull()]], "message": "x"]))
        #expect(object.code == "http_connection_failed" && object.kind == .couldNotConnect, "a variant with data is a one-key object")
        #expect(complete(["codex_error_info": ["response_stream_disconnected": ["http_status_code": 502]]])?.kind == .lostConnection)
        let bare = try #require(complete("stream disconnected"))
        #expect(bare.kind == .error && bare.code == "other" && bare.message == "stream disconnected", "a bare string is a message with no word")
        #expect(complete("")?.kind == .error)
        #expect(TurnEnding.codexComplete(["type": "task_complete", "turn_id": "t"], at: at, line: 1)?.kind == .finished, "a finished turn has positive evidence")
        #expect(TurnEnding.codexComplete(["type": "task_complete", "error": NSNull()], at: at, line: 1)?.kind == .finished)
        func aborted(_ reason: String?) -> TurnEnding? {
            var p: [String: Any] = ["type": "turn_aborted", "turn_id": "t"]
            if let reason { p["reason"] = reason }
            return TurnEnding.codexAborted(p, at: at, line: 2)
        }
        #expect(aborted("interrupted")?.kind == .stoppedByYou)
        #expect(aborted(nil)?.kind == .stoppedByYou)
        for reason in ["replaced", "review_ended", "budget_limited"] { #expect(aborted(reason)?.kind == .aborted, "\(reason)") }
        // A reason this build has never seen is still Codex's own decision, not an error: only `interrupted` is the person's.
        #expect(aborted("a_reason_from_a_later_codex")?.kind == .aborted)
    }

    /// Codex leaves the date out of a reset that falls on the same local day ("try again at 9:41 AM.") and opens the
    /// clause with a capital where the sentence has nothing before it (codex-rs `protocol/src/error.rs`,
    /// `format_retry_timestamp` and `retry_suffix`). Only the dated, lower-case form was read (hunt of 2026-10-10).
    @Test func codexSameDayResetsAreRead() throws {
        func limit(_ message: String, at recorded: Date?) throws -> TurnEnding {
            try #require(TurnEnding.codexComplete(["type": "task_complete", "turn_id": "t",
                                                   "error": ["codex_error_info": "usage_limit_exceeded", "message": message]], at: recorded, line: 9))
        }
        // The record's own local day, at the hour and minute the message names.
        func sameDay(_ hour: Int, _ minute: Int) -> Date? {
            var c = Calendar.current.dateComponents([.year, .month, .day], from: at)
            c.hour = hour; c.minute = minute
            return Calendar.current.date(from: c)
        }
        let plus = try limit("You've hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/codex/settings/usage to purchase more credits or try again at 11:41 PM.", at: at)
        #expect(plus.resetText == "11:41 PM")
        #expect(plus.resetsAt != nil && plus.resetsAt == sameDay(23, 41))
        let enterprise = try limit("You've hit your usage limit. Try again at 9:05 AM.", at: at)
        #expect(enterprise.resetText == "9:05 AM" && enterprise.resetsAt == sameDay(9, 5))
        #expect(try limit("You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at 12:07 AM.", at: at).resetsAt == sameDay(0, 7))
        #expect(try limit("You've hit your usage limit for codex_other. Switch to another model now, or try again at 12:30 PM.", at: at).resetsAt == sameDay(12, 30))
        // The dated form after a capital, and in the middle of a longer message.
        let dated = try limit("You've hit your usage limit. Try again at Sep 29th, 2026 3:05 AM.", at: at)
        #expect(dated.resetText == "Sep 29th, 2026 3:05 AM")
        #expect(dated.resetsAt != nil && dated.resetsAt == Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 29, hour: 3, minute: 5)))
        // No reset in the message; and a time of day with no record time to place it on.
        let later = try limit("You've hit your usage limit. Try again later.", at: at)
        #expect(later.resetText == nil && later.resetsAt == nil)
        let undated = try limit("You've hit your usage limit. Try again at 9:05 AM.", at: nil)
        #expect(undated.resetText == "9:05 AM" && undated.resetsAt == nil)
    }

    /// Every word the agents write for an ending, and the kind it is filed under (codex-rs `codex_error_info.rs` and
    /// `TurnAbortReason`, Claude Code 2.1.294's `error` values); case does not matter, and a word never seen is an error.
    @Test func everyCodeTheAgentsWriteHasItsKind() {
        let table: [(String, TurnEnding.Kind)] = [
            ("usage_limit_exceeded", .limit), ("usage_limit_reached", .limit), ("rate_limit", .limit), ("rate_limit_exceeded", .limit),
            ("rate_limit_error", .limit), ("rate_limited", .limit), ("billing_error", .limit), ("USAGE_LIMIT_EXCEEDED", .limit),
            ("server_overloaded", .overloaded), ("overloaded_error", .overloaded), ("overloaded", .overloaded), ("flex_unavailable", .overloaded),
            ("response_stream_disconnected", .lostConnection),
            ("http_connection_failed", .couldNotConnect), ("response_stream_connection_failed", .couldNotConnect),
            ("interrupted", .stoppedByYou),
            ("replaced", .aborted), ("review_ended", .aborted), ("budget_limited", .aborted), ("session_budget_exceeded", .aborted),
            ("internal_server_error", .error), ("other", .error), ("server_error", .error), ("something_new", .error),
        ]
        for (code, kind) in table { #expect(TurnEnding.kind(code: code) == kind, "\(code)") }
    }

    /// A Claude Code ending is one kind live and in history: the live card reads the sentence first too (the independent
    /// review, 2026-10-09: a lost connection's `server_error` read "server error" live, an overload's `rate_limit` a limit).
    @Test func liveAndHistoryReadAClaudeEndingAlike() {
        let cases: [(code: String, text: String, kind: TurnEnding.Kind)] = [
            ("server_error", "API Error: Connection lost mid-response. The response above may be incomplete.", .lostConnection),
            ("server_error", "API Error: Unable to connect to API (ECONNREFUSED)", .couldNotConnect),
            ("rate_limit", "Opus is experiencing high load, please use /model to switch to Sonnet", .overloaded),
            ("rate_limit", "You've hit your session limit · resets 2:20am (America/New_York)", .limit),
            ("server_error", "API Error: 500 Internal Server Error. This is a server-side issue, usually temporary.", .error),
        ]
        for c in cases {
            let record: [String: Any] = ["type": "assistant", "isApiErrorMessage": true, "error": c.code, "timestamp": "2026-10-08T14:03:00.000Z",
                                         "message": ["model": "<synthetic>", "role": "assistant", "content": [["type": "text", "text": c.text]]]]
            let tail = Data((String(decoding: try! JSONSerialization.data(withJSONObject: record), as: UTF8.self) + "\n").utf8)
            let live = ProcessMonitor.conversationEnd(tail).problem
            #expect(live.map(TurnEnding.kind(code:)) == c.kind, "\(c.text) live \(live ?? "nil")")
            #expect(TurnEnding.claudeAPIError(record, text: c.text, line: 1).kind == c.kind)
        }
        #expect(LiveStateCopy.ending("rate_limit") == "turn ended: usage or rate limit reached", "a limit keeps T81's words")
    }

    /// Live and history file one ending under the same kind: every word the live card prints for a code agrees with the
    /// kind the column shows for it, and the live card prints exactly what it printed before this round.
    @Test func liveAndHistoryAgree() {
        let codes = ["usage_limit_exceeded", "usage_limit_reached", "rate_limit", "rate_limit_error", "rate_limited", "server_overloaded",
                     "overloaded_error", "overloaded", "internal_server_error", "server_error", "api_error", "budget_limited", "replaced",
                     "review_ended", "other", "error", "unknown", "", "http_connection_failed", "response_stream_connection_failed",
                     "response_stream_disconnected", "something_new"]
        for code in codes {
            #expect(LiveStateCopy.problem(code) == TurnEnding.liveWords(code: code))
            let words = TurnEnding.liveWords(code: code), kind = TurnEnding.kind(code: code)
            switch kind {
            case .limit: #expect(words.contains("limit"), "\(code)")
            case .overloaded: #expect(words.contains("overloaded"), "\(code)")
            case .aborted: #expect(!words.contains("usage"), "\(code)")
            case .lostConnection, .couldNotConnect: #expect(words == kind.label, "\(code)")
            default: break
            }
        }
        #expect(LiveStateCopy.problem("rate_limit") == "usage or rate limit reached", "unchanged since T81")
        #expect(LiveStateCopy.ending("other") == "turn ended with an error")
    }
}

/// The derived numbers (RecordedFacts): limit events counted once per window, the week, projects, bypassed sessions,
/// the chips — and the words the Overview, the quota card and the report print from them.
@Suite struct RecordedFactsTests {
    private let now = Date(timeIntervalSince1970: 1_791_500_000)   // 2026-10-09
    private let cal: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "America/New_York")!; return c }()

    private func record(_ id: String, agent: AgentKind = .claude, project: String = "/code/app", parent: String? = nil,
                        hoursAgo: Double = 2, endings: [TurnEnding]? = [], commands: [String: Int]? = [:],
                        modes: [String]? = nil, prompts: PermissionTally? = nil, compactions: [Compaction]? = []) -> SessionRecord {
        var r = ActivityFixtures.record(id, agent: agent, at: now.addingTimeInterval(-hoursAgo * 3600), project: project, parent: parent)
        r.endings = endings; r.commandCounts = commands; r.permissionModes = modes; r.prompts = prompts; r.compactions = compactions
        r.commandNotes = (commands ?? [:]).flatMap { k, v in (0..<v).map { _ in CommandNote(kind: CommandReview.Kind(rawValue: k)!, record: 1) } }
        return r
    }
    private func limit(_ window: TurnEnding.Window, resets: Date?, hoursAgo: Double = 2, text: String? = nil) -> TurnEnding {
        TurnEnding(kind: .limit, code: "rate_limit", window: window, resetText: text, resetsAt: resets, at: now.addingTimeInterval(-hoursAgo * 3600), record: 1)
    }
    private func ending(_ kind: TurnEnding.Kind, hoursAgo: Double = 2) -> TurnEnding {
        TurnEnding(kind: kind, at: now.addingTimeInterval(-hoursAgo * 3600), record: 2)
    }

    @Test func aParallelBurstIsOneEventAndTwoWindowsAreTwo() {
        let reset = now.addingTimeInterval(3 * 3600)
        // Eighteen records within ninety seconds: parallel sessions and the runs one of them spawned.
        var records = (0..<12).map { i in record("s\(i)", endings: [limit(.session, resets: reset.addingTimeInterval(Double(i)))]) }
        records += (0..<6).map { i in record("p:agent-\(i)", parent: "s0", endings: [limit(.session, resets: reset.addingTimeInterval(20))]) }
        var events = LimitEvent.build(records, calendar: cal)
        #expect(events.count == 1)
        #expect(events.first?.records == 18)
        #expect(events.first?.sessions.count == 12, "a spawned run counts toward its session")
        // A second window the same day.
        records.append(record("w", endings: [limit(.weekly, resets: reset.addingTimeInterval(86_400))]))
        events = LimitEvent.build(records, calendar: cal)
        #expect(events.count == 2)
        // The same reset text met on two days, with no instant to pin it: two events.
        let a = record("a", endings: [limit(.session, resets: nil, hoursAgo: 30, text: "3am (UTC)")])
        let b = record("b", endings: [limit(.session, resets: nil, hoursAgo: 2, text: "3am (UTC)")])
        #expect(LimitEvent.build([a, b], calendar: cal).count == 2)
    }

    @Test func theWeekCountsLimitsByEventAndTheRestByTurn() throws {
        let reset = now.addingTimeInterval(3600)
        let records = [
            record("a", endings: [limit(.session, resets: reset), ending(.lostConnection), ending(.stoppedByYou)],
                   compactions: [Compaction(trigger: "auto", durationMs: 95_000, at: now.addingTimeInterval(-3600), record: 4)]),
            record("b", endings: [limit(.session, resets: reset), ending(.lostConnection, hoursAgo: 30)]),
            record("old", endings: [ending(.error, hoursAgo: 24 * 9)]),
            record("cursor", agent: .cursor, endings: nil),
        ]
        let week = InterruptionWeek.build(records, now: now, calendar: cal)
        #expect(week.counts[.limit] == 1 && week.limitRecords == 2)
        #expect(week.counts[.lostConnection] == 2 && week.counts[.stoppedByYou] == 1)
        #expect(week.counts[.error] == nil, "nine days ago is outside the week")
        #expect(week.compactions == 1 && week.compactionSeconds == 95)
        let headline = try #require(RecordCopy.weekHeadline(week))
        #expect(headline == "This week: 2 turns lost the connection · usage limit reached once, 1 compaction (2 min)")
        let beforeCompactions = headline.components(separatedBy: ",").first ?? headline
        #expect(beforeCompactions.split(separator: " ").count <= 16, "the line is held to sixteen words before its compaction clause")
        // A quiet week — nothing but the person's own Escape — has no line.
        let quiet = InterruptionWeek.build([record("q", endings: [ending(.stoppedByYou)])], now: now, calendar: cal)
        #expect(!quiet.hasNews && RecordCopy.weekHeadline(quiet) == nil)
        #expect(RecordCopy.reportInterruptions(quiet) == "stopped by you 1")
        #expect(RecordCopy.reportInterruptions(InterruptionWeek()) == "no turn-ending records in the last 7 days")
    }

    /// Edges a mutation check found unpinned (2026-10-09): resets jitter by minutes between parallel records, so the event
    /// clusters within `QuotaTrend.resetTolerance`; two windows that reset together are still two events; the week starts
    /// at the first of its seven local days; the project window is thirty days; an even number of samples has a median
    /// between its middle two; the bypass window is sixty days.
    @Test func eventsWeeksAndWindowsAtTheirEdges() throws {
        let reset = now.addingTimeInterval(3 * 3600)
        let jittered = [record("j1", endings: [limit(.session, resets: reset)]), record("j2", endings: [limit(.session, resets: reset.addingTimeInterval(200))])]
        #expect(LimitEvent.build(jittered, calendar: cal).count == 1, "200 s apart: one reset, read twice")
        let edge = [record("e1", endings: [limit(.session, resets: reset)]),
                    record("e2", endings: [limit(.session, resets: reset.addingTimeInterval(QuotaTrend.resetTolerance))])]
        #expect(LimitEvent.build(edge, calendar: cal).count == 1, "exactly the tolerance apart is still one")
        let apart = [record("k1", endings: [limit(.session, resets: reset)]), record("k2", endings: [limit(.session, resets: reset.addingTimeInterval(400))])]
        #expect(LimitEvent.build(apart, calendar: cal).count == 2)
        let together = [record("w1", endings: [limit(.session, resets: reset)]), record("w2", endings: [limit(.weekly, resets: reset.addingTimeInterval(30))])]
        #expect(LimitEvent.build(together, calendar: cal).count == 2, "two windows, two events")

        // The boundary computed here, not read back from the code under test — read back, it moved with an eight-day week
        // and the check could never fail (mutation check, 2026-10-10).
        let since = try #require(cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: now)))
        #expect(InterruptionWeek.build([], now: now, calendar: cal).since == since)
        let weekEdge = [record("in", endings: [TurnEnding(kind: .lostConnection, at: since.addingTimeInterval(3600), record: 1)]),
                        record("out", endings: [TurnEnding(kind: .error, at: since.addingTimeInterval(-3600), record: 1)])]
        let week = InterruptionWeek.build(weekEdge, now: now, calendar: cal)
        #expect(week.counts[.lostConnection] == 1 && week.counts[.error] == nil, "the hour before the first day is last week")

        let projects = ProjectRecordFacts.build([record("p-recent", hoursAgo: 24 * 10, commands: ["sudo": 1]),
                                                 record("p-old", hoursAgo: 24 * 31, commands: ["sudo": 5])], now: now)
        #expect(projects["/code/app"]?.commandCalls == 1, "thirty days, not thirty hours, and not thirty-one days")
        func timed(_ id: String, retry: Double) -> SessionRecord {
            var r = record(id); r.apiMs = 100_000; r.apiWithoutRetriesMs = 100_000 - retry; return r
        }
        #expect(ProjectRecordFacts.build([timed("e1", retry: 10_000), timed("e2", retry: 30_000)], now: now)["/code/app"]?.retryMedianMs == 20_000)

        let bypass = BypassedSessions.build([record("b-recent", hoursAgo: 24 * 59, modes: ["bypassPermissions"]),
                                             record("b-old", hoursAgo: 24 * 61, modes: ["bypassPermissions"])], now: now)
        #expect(bypass.sessions == ["claude|b-recent"], "sixty days")
        let order = BypassedSessions.build([record("b-older", hoursAgo: 24 * 10, modes: ["bypassPermissions"]),
                                            record("b-newer", hoursAgo: 24, modes: ["bypassPermissions"])], now: now)
        #expect(order.sessions == ["claude|b-newer", "claude|b-older"], "newest first, as Open those sessions lists them")
    }

    @Test func manyKindsStillFitTheLine() throws {
        let kinds: [TurnEnding.Kind] = [.lostConnection, .couldNotConnect, .overloaded, .error, .aborted]
        let records = [record("x", endings: kinds.flatMap { k in (0..<3).map { _ in ending(k) } } + [limit(.weekly, resets: now)])]
        let week = InterruptionWeek.build(records, now: now, calendar: cal)
        let headline = try #require(RecordCopy.weekHeadline(week))
        #expect(headline.split(separator: " ").filter { $0 != "·" }.count <= 16, "\(headline)")
        #expect(headline.hasSuffix(" · 10 more ended early"), "two kinds named, the other ten turns and the limit counted: \(headline)")
    }

    @Test func theQuotaCardShowsOnlyItsCurrentWindowsEvent() throws {
        let resets = now.addingTimeInterval(2 * 3600)
        let records = [record("a", endings: [limit(.session, resets: resets.addingTimeInterval(40), hoursAgo: 1)]),
                       record("b", endings: [limit(.session, resets: resets, hoursAgo: 0.5)]),
                       record("c", endings: [limit(.weekly, resets: resets)])]
        let facts = RecordedFacts.build(records, now: now, calendar: cal)
        let fiveHour = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 100, resetsAt: resets, windowSeconds: 18_000,
                                   fetchedAt: now, plan: nil, source: "fixture", note: nil, key: "five_hour")
        let events = facts.events(in: fiveHour, now: now)
        #expect(events.count == 1 && events.first?.sessions.count == 2)
        let line = try #require(RecordCopy.limitReachedLine(events, now: now))
        #expect(line.hasSuffix("· 2 sessions"))
        let elsewhere = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 3, resetsAt: resets.addingTimeInterval(18_000), windowSeconds: 18_000,
                                    fetchedAt: now, plan: nil, source: "fixture", note: nil, key: "five_hour")
        #expect(facts.events(in: elsewhere, now: now).isEmpty, "another period's window says nothing")
        #expect(facts.events(in: fiveHour, now: resets.addingTimeInterval(60)).isEmpty, "a window that has reset says nothing")
    }

    /// Two of Codex's limits met on one day, each naming its own same-day reset, are two events with a reset each — and
    /// the quota card can show the one that is its window's. Unread, both were one undated event of that day, and the
    /// card showed neither (hunt of 2026-10-10).
    @Test func codexLimitsWithSameDayResetsAreEventsOfTheirOwn() throws {
        func met(hoursAgo: Double, reset: String) throws -> TurnEnding {
            try #require(TurnEnding.codexComplete(["type": "task_complete", "error": ["codex_error_info": "usage_limit_exceeded",
                "message": "You've hit your usage limit. Visit https://chatgpt.com/codex/settings/usage to purchase more credits or try again at \(reset)."]],
                at: now.addingTimeInterval(-hoursAgo * 3600), line: 4))
        }
        let morning = try met(hoursAgo: 10, reset: "11:41 AM"), evening = try met(hoursAgo: 2, reset: "9:10 PM")
        let records = [record("a", agent: .codex, endings: [morning]), record("b", agent: .codex, endings: [evening, evening])]
        let events = LimitEvent.build(records, calendar: cal)
        #expect(events.count == 2)
        #expect(events.map(\.records).sorted() == [1, 2])
        #expect(events.allSatisfy { $0.resetsAt != nil })
        let reset = try #require(evening.resetsAt)
        let card = QuotaWindow(agent: .codex, label: "5-hour", usedPercent: 100, resetsAt: reset.addingTimeInterval(45), windowSeconds: 18_000,
                               fetchedAt: now, plan: nil, source: "fixture", note: nil, key: "primary")
        let shown = RecordedFacts.build(records, now: now, calendar: cal).events(in: card, now: reset.addingTimeInterval(-600))
        #expect(shown.map(\.records) == [2])
    }

    /// A limit recorded only as a "usage limit" — Claude Code's armed continue-at-reset in a session whose sub-agents met
    /// the limit — is the event of the named window whose reset it shares, counted once and named by that window.
    @Test func anUnnamedUsageLimitJoinsTheWindowWhoseResetItShares() throws {
        let reset = now.addingTimeInterval(3 * 3600)
        let armed = TurnEnding(kind: .limit, sentence: .usageLimit, window: .usage, resetText: "2:20am", resetsAt: reset.addingTimeInterval(-40),
                               at: now.addingTimeInterval(-3600), record: 9, autoContinue: .armed)
        let records = [record("s0", endings: [armed]), record("s0:agent-1", parent: "s0", endings: [limit(.session, resets: reset)])]
        let events = LimitEvent.build(records, calendar: cal)
        #expect(events.count == 1)
        #expect(events.first?.window == .session && events.first?.records == 2 && events.first?.sessions.count == 1)
        #expect(events.first?.resetsAt == reset, "named by the record that names its window")
        #expect(InterruptionWeek.build(records, now: now, calendar: cal).counts[.limit] == 1)
        let fiveHour = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 100, resetsAt: reset, windowSeconds: 18_000,
                                   fetchedAt: now, plan: nil, source: "fixture", note: nil, key: "five_hour")
        #expect(RecordedFacts.build(records, now: now, calendar: cal).events(in: fiveHour, now: now).map(\.records) == [2])
        // Alone, or beside a window with another reset, it is an event of its own.
        #expect(LimitEvent.build([record("s0", endings: [armed])], calendar: cal).map(\.window) == [.usage])
        let weekly = record("w", endings: [limit(.weekly, resets: reset.addingTimeInterval(86_400))])
        #expect(LimitEvent.build([record("s0", endings: [armed]), weekly], calendar: cal).count == 2)
    }

    @Test func projectsCountPromptsAndCommandsByTheSessionTheyBelongTo() {
        var tally = PermissionTally()
        tally.add(PermissionSource(decision: "accept", source: "user_temporary"))
        tally.add(PermissionSource(decision: "accept", source: "user_temporary"))
        tally.add(PermissionSource(decision: "accept", source: "config", reasonType: "mode"))
        tally.noteApproved("npm test"); tally.noteApproved("npm test")
        let records = [record("root", prompts: tally),
                       record("root:agent-1", project: "/tmp/worktree", parent: "root", commands: ["recursiveDelete": 2])]
        let facts = ProjectRecordFacts.build(records, now: now)
        let app = facts["/code/app"]
        #expect(app?.promptsAnswered == 2 && app?.sessionsWithAnswers == 1)
        #expect(app?.topPrefixes.first?.prefix == "npm test")
        #expect(app?.commandCalls == 2 && app?.commandSessions == 1, "a run's commands count toward its session's project")
        #expect(RecordCopy.projectPrompts(app!) == "Last 30 days: you answered 2 prompts in 1 session; most often npm test (2)")
        #expect(RecordCopy.projectCommands(app!) == "2 commands worth a look in 1 session (last 30 days)")
    }

    /// T92: the project card's retry figure is the median over the project's recorded sessions, labelled; a spawned run and
    /// a session with no cost record are not samples.
    @Test func theProjectsRetryFigureIsAMedianOfRecordedSessions() throws {
        func timed(_ id: String, api: Double?, clean: Double?, parent: String? = nil) -> SessionRecord {
            var r = record(id, parent: parent)
            r.apiMs = api; r.apiWithoutRetriesMs = clean
            return r
        }
        let records = [timed("a", api: 600_000, clean: 580_000), timed("b", api: 300_000, clean: 300_000),
                       timed("c", api: 1_200_000, clean: 1_080_000), timed("d", api: nil, clean: nil),
                       timed("p:agent-1", api: 9_000_000, clean: 1_000, parent: "a")]
        let f = try #require(ProjectRecordFacts.build(records, now: now)["/code/app"])
        #expect(f.retrySessions == 3 && f.retryMedianMs == 20_000, "20 s, none and 2 min: the spawned run and the unrecorded session are not samples")
        #expect(RecordCopy.projectRetries(f) == "Retries, last 30 days: median 20 s a session, 3% of its API time · 3 sessions recorded")
        #expect(RecordCopy.projectRetries(ProjectRecordFacts()) == nil)
        var quick = f
        quick.retryMedianMs = 500; quick.retryShareMedian = 0.004
        #expect(RecordCopy.projectRetries(quick) == "Retries, last 30 days: median under 1 s a session, under 1% of its API time · 3 sessions recorded")
    }

    /// "You answered 3 prompts in 1 session" for three answered in one session, though nine more recorded auto mode's
    /// decisions (the independent review, 2026-10-09).
    @Test func theProjectLineCountsTheSessionsThePromptsWereAnsweredIn() throws {
        var t = PermissionTally()
        for _ in 0..<3 { t.add(PermissionSource(decision: "accept", source: "user_temporary")) }
        var records = [record("answered", prompts: t)]
        for i in 0..<9 {
            var auto = PermissionTally()
            auto.add(PermissionSource(decision: "accept", source: "config", reasonType: "classifier"))
            records.append(record("auto\(i)", hoursAgo: Double(3 + i), prompts: auto))
        }
        let facts = try #require(ProjectRecordFacts.build(records, now: now)["/code/app"])
        #expect(facts.sessionsWithAnswers == 1)
        #expect(RecordCopy.projectPrompts(facts) == "Last 30 days: you answered 3 prompts in 1 session")
    }

    @Test func bypassedSessionsAndWhatTheyRan() throws {
        let records = [record("a", commands: ["recursiveDelete": 3, "sudo": 1], modes: ["bypassPermissions"]),
                       record("a:agent-1", parent: "a", commands: ["processKill": 2], modes: ["bypassPermissions"]),
                       record("b", modes: ["default"]),
                       record("c", commands: ["recursiveDelete": 9], modes: ["default", "auto"])]
        let b = BypassedSessions.build(records, now: now)
        #expect(b.sessions == ["claude|a"] && b.sessionsWithMode == 3)
        #expect(b.commandsByKind == [.recursiveDelete: 3, .sudo: 1, .processKill: 2])
        #expect(b.sessionsByMode == ["bypassPermissions": 1, "default": 2, "auto": 1])
        let detail = try #require(RecordCopy.bypassDetail(b))
        #expect(detail == "In the last 60 days, 1 session ran with prompts bypassed. In those sessions Claude Code asked to run: recursive delete 3 · sudo 1 · kills 2.")
        #expect(RecordCopy.modesEffectiveDetail(b) == "1 of 3 sessions ran with prompts bypassed · default in 2 · auto in 1 (last 60 days)")
        let card = try #require(DoctorEngine.claudePermissionPosture(postureConfig(["skipDangerousModePermissionPrompt": true]), bypassed: b))
        #expect(card.detail.hasSuffix(detail))
        #expect(card.fixes.first?.kind == .openSessions(ids: ["claude|a"], label: "Ran with prompts bypassed"))
        #expect(card.disposition == .review, "a way to look is not a change")
        #expect(DoctorEngine.claudePermissionPosture(postureConfig(["skipDangerousModePermissionPrompt": true]))?.fixes.isEmpty == true)
    }

    private func postureConfig(_ settings: [String: Any]) -> ClaudeConfig {
        let home = URL(fileURLWithPath: "/nonexistent/herdway-record-posture")
        return ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: settings, localSettings: [:])
    }

    @Test func chipsListSessionsWhoseRunsMatchWhenRunsAreHidden() {
        let records = [record("p", endings: []), record("p:agent-1", parent: "p", endings: [limit(.session, resets: now)]),
                       record("q", endings: [ending(.lostConnection)]), record("r", commands: ["sudo": 1]),
                       record("s", endings: [ending(.stoppedByYou)])]
        let facts = RecordedFacts.build(records, now: now, calendar: cal)
        func rows(_ chip: SessionChip, hide: Bool) -> [String] {
            SessionsView.rowSet(records, search: "", agent: nil, hideChildRuns: hide, showEmpty: true, sortOrder: [],
                                allowed: facts.chipMatches[chip]).rows.map(\.sessionId).sorted()
        }
        #expect(rows(.endedOnLimit, hide: true) == ["p"])
        #expect(rows(.endedOnLimit, hide: false) == ["p", "p:agent-1"])
        #expect(rows(.endedOnError, hide: true) == ["q"], "your own Escape is not an error")
        #expect(rows(.commandsWorthALook, hide: true) == ["r"])
        #expect(facts.withRuns(["claude|p"]) == ["claude|p", "claude|p:agent-1"])
    }

    @Test func aDeepRunKeepsItsSessionInTheLimitChipAndExactList() {
        var records = [record("root")]
        for depth in 1...16 {
            let parent = depth == 1 ? "root" : "run\(depth - 1)"
            records.append(record("run\(depth)", parent: parent,
                                  endings: depth == 16 ? [limit(.session, resets: now)] : []))
        }
        // Resolving the leaf first exercises the entire chain rather than only cached adjacent parents.
        records.reverse()
        let facts = RecordedFacts.build(records, now: now, calendar: cal)
        #expect(facts.roots.values.allSatisfy { $0 == "claude|root" })
        #expect(facts.withRuns(["claude|root"]) == Set(records.map(\.id)))
        let listed = SessionsView.rowSet(records, search: "", agent: nil, hideChildRuns: true,
                                         showEmpty: true, sortOrder: [], allowed: facts.chipMatches[.endedOnLimit]).rows
        #expect(listed.map(\.sessionId) == ["root"], "a limit deeper than eight runs still belongs to the session")
        #expect(facts.limitEvents.first?.sessions == ["claude|root"])
    }

    @Test func rootsKeepOrphansAndAgentsSeparate() {
        let records = [record("root"), record("orphan", parent: "missing"), record("child", parent: "orphan"),
                       record("other", agent: .codex, parent: "root")]
        #expect(RunRoots.map(records) == ["claude|root": "claude|root", "claude|orphan": "claude|orphan",
                                         "claude|child": "claude|orphan", "codex|other": "codex|other"])
    }

    @Test func rootsResolveCyclesWithoutChangingWithInputOrder() {
        var records = (0..<11).map { record("cycle\($0)", parent: "cycle\(($0 + 1) % 11)") }
        records.append(record("attached", parent: "cycle4"))
        records.append(record("self", parent: "self"))
        let roots = RunRoots.map(records)
        #expect(roots == RunRoots.map(Array(records.reversed())))
        for index in 0..<11 { #expect(roots["claude|cycle\(index)"] == "claude|cycle\(index)") }
        #expect(roots["claude|attached"] == "claude|cycle4")
        #expect(roots["claude|self"] == "claude|self")
    }

    @Test func changingRunAttributionChangesRecordedFactsEquality() {
        var earlier = RecordedFacts()
        earlier.roots = ["claude|child": "claude|a"]
        var later = earlier
        later.roots["claude|child"] = "claude|b"
        #expect(earlier != later)
        #expect(earlier.withRuns(["claude|a"]) == ["claude|a", "claude|child"])
        #expect(later.withRuns(["claude|a"]) == ["claude|a"])
    }

    @Test func theEndedCellSaysNotReadAndNeverZero() {
        #expect(RecordCopy.endedCell(record("a", endings: [])).text == "")
        #expect(RecordCopy.endedCell(record("b", endings: nil)).text == "—", "a tail-read rollout")
        #expect(RecordCopy.endedCell(record("c", agent: .cursor, endings: nil)).help?.contains("does not read Cursor") == true)
        let cell = RecordCopy.endedCell(record("d", endings: [ending(.stoppedByYou), ending(.lostConnection)]))
        #expect(cell.text == "lost connection +1" && !cell.persons)
        #expect(cell.help?.hasPrefix("2 turns did not finish: 1 lost connection, 1 stopped by you.") == true)
        #expect(RecordCopy.endedCell(record("e", endings: [ending(.stoppedByYou)])).persons)
    }

    /// RECORD_PLAN §3 rule 3, over every sentence these surfaces can print.
    @Test func noSentenceNamesACauseOrAVerdict() {
        var sentences: [String] = [RecordCopy.endedNote, RecordCopy.weekWorking, RecordCopy.limitReachedHelp, RecordCopy.promptsNote,
                                   RecordCopy.vendorCostPartial, RecordCopy.commandsNote(.claude), RecordCopy.commandsNote(.codex)]
        for chip in SessionChip.allCases { sentences += [chip.title, chip.help] }
        for kind in TurnEnding.Kind.allCases {
            sentences += [kind.label, kind.reportLabel]
            for agent in [AgentKind.claude, .codex] {
                for window in TurnEnding.Window.allCases + [nil] {
                    var e = TurnEnding(kind: kind, code: "other", window: window, resetText: "3am (UTC)", resetsAt: now, at: now, record: 1)
                    sentences.append(RecordCopy.endingTitle(e, agent: agent))
                    for step in [TurnEnding.AutoContinue.armed, .resumed, .cancelled, .didNotRun] {
                        e.autoContinue = step
                        sentences += RecordCopy.endingDetails(e, now: now)
                    }
                }
            }
        }
        for kind in CommandReview.Kind.allCases { sentences += [kind.label, kind.reportLabel, kind.explanation] }
        for place in CommandReview.Place.allCases { sentences.append(place.label) }
        let week = InterruptionWeek.build([record("w", endings: TurnEnding.Kind.allCases.map { ending($0) })], now: now, calendar: cal)
        sentences += [RecordCopy.weekHeadline(week) ?? "", RecordCopy.weekText(week), RecordCopy.reportInterruptions(week)]
        let banned = ["outage", "down", "unsafe", "dangerous", "safe", "harmless", "will", "stuck"]
        for sentence in sentences {
            let lower = sentence.lowercased()
            for word in banned {
                #expect(lower.range(of: "\\b\(word)\\b", options: .regularExpression) == nil, "“\(sentence)” says \(word)")
            }
        }
    }
}
