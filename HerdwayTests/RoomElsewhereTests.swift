import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Herdway

// HANDOFF_PLAN T100 · Room elsewhere: beside a turn that ended on a limit, the other agent's cached quota window with
// its age. The sentence is pinned here in every shape it has — both agents, one agent, a fresh, an old and a missing
// reading, a model-scoped window, a window past its reset — and held to rule 4 of the plan: a reading, not advice.
// The quota fixtures go through `QuotaReader` where the shape is the vendor's, so a window is named as the card names it.

private var utc: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}

/// Monday 12 October 2026, 10:20 UTC: eighteen minutes after a reading taken at 10:02.
private let roomNow = utc.date(from: DateComponents(year: 2026, month: 10, day: 12, hour: 10, minute: 20))!

private func window(_ agent: AgentKind, _ label: String = "Weekly", used: Double = 29, resetIn: TimeInterval? = 3 * 86_400,
                    readAgo: TimeInterval? = 18 * 60, length: TimeInterval? = 604_800, scope: String? = nil,
                    family: String? = nil, active: Bool = false, spendControl: Bool = false) -> QuotaWindow {
    var w = QuotaWindow(agent: agent, label: label, usedPercent: used, resetsAt: resetIn.map { roomNow.addingTimeInterval($0) },
                        windowSeconds: length, fetchedAt: readAgo.map { roomNow.addingTimeInterval(-$0) }, plan: nil,
                        source: "~/fixture/quota-cache", note: nil, key: label + (family ?? ""), isActive: active)
    w.scopeLabel = scope
    w.limitName = family
    if spendControl { w.spendControlReached = true }
    return w
}

private func source(_ windows: [QuotaWindow] = [], installed: Set<AgentKind> = [.claude, .codex], expired: [String] = [],
                    read: Bool = true) -> RoomElsewhere.Source {
    RoomElsewhere.Source(quota: QuotaSnapshot(windows: windows, readAt: read ? roomNow : nil, expiredWindows: expired),
                         installed: installed)
}

private func limit(_ window: TurnEnding.Window? = .weekly, code: String = "rate_limit") -> TurnEnding {
    TurnEnding(kind: .limit, code: code, window: window, at: roomNow.addingTimeInterval(-60), record: 9)
}

/// The sentence beside a limit of `agent`, on the fixture's clock and calendar.
private func room(after agent: AgentKind = .claude, _ source: RoomElsewhere.Source, ending: TurnEnding = limit()) -> String? {
    RoomElsewhere.sentence(after: ending, agent: agent, source: source, now: roomNow, calendar: utc)
}

private func liveSession(_ agent: AgentKind = .claude, id: String = "s1", name: String = "Investigate dashboard layout shift",
                         cwd: String = "/Users/ana/code/atlas-web", turn: LiveTurn?) -> LiveSession {
    LiveSession(agent: agent, sessionId: id, pid: 4242, name: name, cwd: cwd, status: "running", startedAt: nil, version: nil,
                transcriptPath: nil, contextTokens: nil, contextWindow: 200_000, usage: nil, costEstimate: nil,
                lastActivity: nil, model: nil, isProcessAlive: true, turn: turn)
}

/// A turn that ended on a limit three minutes ago, as each agent's live record words it.
private func endedOnLimit(_ agent: AgentKind, at now: Date = roomNow) -> LiveTurn {
    LiveTurn(phase: .ready, since: now.addingTimeInterval(-185), ranFor: agent == .codex ? 845 : nil,
             problem: agent == .codex ? "usage_limit_exceeded" : "rate_limit", turnID: agent == .codex ? "t1" : nil)
}

/// Every form the sentence takes, for both agents: fresh (minutes old and just now), older by minutes, hours and days,
/// a reading with no time and one stamped in the future, a window past its reset with and without a printable clock, an
/// unreadable percentage, Codex's windows kept by name only, no reading at all, a model-scoped window, a Codex limit
/// family, a kind this build has never seen, spend control, and the edges of the percentage.
private func everySentence() -> [String] {
    var out: [String] = []
    for (ended, other) in [(AgentKind.claude, AgentKind.codex), (.codex, .claude)] {
        let label = other == .codex ? "Weekly" : "7-day"
        var shapes: [RoomElsewhere.Source] = [
            source([window(other, label)]),
            source([window(other, label, readAgo: 20)]),
            source([window(other, label, readAgo: 45 * 60)]),
            source([window(other, label, readAgo: 2 * 3600)]),
            source([window(other, label, readAgo: 27 * 3600)]),
            source([window(other, label, readAgo: nil)]),
            source([window(other, label, readAgo: -600)]),
            source([window(other, "5-hour", resetIn: -3600, readAgo: 2 * 3600, length: 18_000)]),
            source([window(other, "5-hour", resetIn: -500 * 86_400, readAgo: 2 * 3600, length: 18_000)]),
            source([window(other, label, used: .nan)]),
            source([], expired: ["\(other.shortName) Weekly"]),
            source([], expired: ["\(other.shortName) Weekly", "\(other.shortName) 5-hour"]),
            source([]),
            source([window(other, "7-day · Fable", used: 36, scope: "Fable", active: true)]),
            source([window(other, "Weekly", family: "GPT-5.3-Codex-Spark")]),
            source([window(other, "Weekly Fast", used: 41)]),
            source([window(other, label, spendControl: true)]),
            source([window(other, label, readAgo: 2 * 3600, spendControl: true)]),
        ]
        shapes += [0, 0.4, 99.6, 100].map { source([window(other, label, used: $0)]) }
        out += shapes.compactMap { room(after: ended, $0, ending: limit(ended == .codex ? .usage : .weekly)) }
    }
    return out
}

// MARK: - The sentence

@Suite struct RoomElsewhereTests {
    /// §4's first sentence, in the house format: "71%" as every quota label writes it, the card's clock, the menu's age.
    @Test func aFreshReadingSaysWhenTheAgentReportedIt() {
        #expect(room(source([window(.codex)]))
                == "Codex: 71% of its Weekly window left, as it reported at 10:02 AM (18m ago).")
        // Both agents: a Codex limit reads Claude Code's window.
        #expect(room(after: .codex, source([window(.claude, "7-day", used: 28)]), ending: limit(.usage, code: "usage_limit_exceeded"))
                == "Claude Code: 72% of its 7-day window left, as it reported at 10:02 AM (18m ago).")
        #expect(room(source([window(.codex, readAgo: 20)]))
                == "Codex: 71% of its Weekly window left, as it reported at 10:19 AM (just now).")
    }

    /// The boundary is `QuotaReading.freshnessInterval`, the one every quota surface and notice uses: thirty minutes.
    @Test func freshnessIsTheQuotaSurfacesOwnThirtyMinutes() {
        #expect(QuotaReading.freshnessInterval == 30 * 60)
        #expect(room(source([window(.codex, readAgo: QuotaReading.freshnessInterval)]))
                == "Codex: 71% of its Weekly window left, as it reported at 9:50 AM (30m ago).")
        #expect(room(source([window(.codex, readAgo: QuotaReading.freshnessInterval + 1)]))
                == "Codex: 71% of its Weekly window left at its last reading, 30m ago.")
    }

    @Test func anOlderReadingSaysItsAgeAndNoClock() {
        #expect(room(source([window(.codex, readAgo: 2 * 3600)]))
                == "Codex: 71% of its Weekly window left at its last reading, 2h ago.")
        #expect(room(after: .codex, source([window(.claude, "7-day", used: 28, readAgo: 27 * 3600)]))
                == "Claude Code: 72% of its 7-day window left at its last reading, 1d 3h ago.")
        // A reading with no time, or one stamped ahead of the clock, says that where the age would be — never an age.
        #expect(room(source([window(.codex, readAgo: nil)]))
                == "Codex: 71% of its Weekly window left at its last reading, cache time not recorded.")
        #expect(room(source([window(.codex, readAgo: -600)]))
                == "Codex: 71% of its Weekly window left at its last reading, cache time is in the future.")
    }

    /// "No reading" is a claim about a cache, so it waits for the cache to have been read (`DataState`'s rule).
    @Test func aMissingReadingIsSaidOnlyOfACacheThatWasRead() {
        let onlyClaude = [window(.claude, "7-day", used: 28)]
        #expect(room(source(onlyClaude)) == "No Codex reading is cached.")
        #expect(room(after: .codex, source([window(.codex)])) == "No Claude Code reading is cached.")
        #expect(room(source(onlyClaude, read: false)) == nil, "the quota phase has not landed: nothing is known")
        #expect(room(source([], read: false)) == nil)
    }

    /// One agent only: nothing. And nothing for an agent whose endings and quota Herdway does not read.
    @Test func nothingIsSaidWhenTheOtherAgentIsNotInstalled() {
        let both = [window(.claude, "7-day", used: 28), window(.codex)]
        #expect(room(source(both, installed: [.claude])) == nil)
        #expect(room(after: .codex, source(both, installed: [.codex])) == nil)
        #expect(room(source([], installed: [.claude])) == nil, "not even \"no reading\"")
        #expect(room(source(both, installed: [.claude, .cursor, .antigravity]))?.contains("/usage") == true)
        let fromAntigravity = room(after: .antigravity, source(both, installed: [.claude, .codex, .antigravity]))
        #expect(fromAntigravity?.contains("Claude Code") == true && fromAntigravity?.contains("Codex") == true)
        for agent in AgentKind.allCases where agent != .claude && agent != .codex && agent != .antigravity {
            #expect(room(after: agent, source(both, installed: Set(AgentKind.allCases))) == nil, "\(agent)")
            #expect(RoomElsewhere.other(than: agent) == nil)
        }
        #expect(RoomElsewhere.other(than: .claude) == .codex && RoomElsewhere.other(than: .codex) == .claude)
    }

    /// Only a limit: an overloaded service, a lost connection or the person's own Escape gains no sentence.
    @Test func onlyALimitEndingGainsTheSentence() {
        let both = source([window(.claude, "7-day", used: 28), window(.codex)])
        for kind in TurnEnding.Kind.allCases {
            let ending = TurnEnding(kind: kind, at: roomNow, record: 1)
            #expect((room(both, ending: ending) != nil) == (kind == .limit), "\(kind)")
        }
        // Every window a limit can name, and the limit that names none.
        for w in TurnEnding.Window.allCases + [nil] { #expect(room(both, ending: limit(w)) != nil, "\(String(describing: w))") }
    }

    /// A model-scoped window is named as the quota card names it: the fixture is the `limits` array as Claude Code
    /// 2.1.294 caches it, read by `QuotaReader`, so the label is the card's own.
    @Test func aModelScopedWindowIsNamedAsTheCardNamesIt() throws {
        let reset = ISO8601DateFormatter().string(from: roomNow.addingTimeInterval(3 * 86_400))
        func limits(_ rows: [[String: Any]]) -> [QuotaWindow] {
            QuotaReader.parseClaude(["fetchedAtMs": roomNow.addingTimeInterval(-18 * 60).timeIntervalSince1970 * 1000,
                                     "utilization": ["limits": rows]], source: "~/.claude.json")
        }
        let all: [String: Any] = ["kind": "weekly_all", "group": "weekly", "percent": 20.0, "resets_at": reset, "severity": "normal", "is_active": false]
        let scoped: [String: Any] = ["kind": "weekly_scoped", "group": "weekly", "percent": 36.0, "resets_at": reset, "severity": "normal",
                                     "is_active": true, "scope": ["model": ["display_name": "Fable"]]]
        let windows = limits([all, scoped])
        let fable = try #require(windows.first { $0.scopeLabel == "Fable" })
        #expect(fable.label == "7-day · Fable", "the card's title")
        let sentence = try #require(room(after: .codex, source(windows)))
        #expect(sentence == "Claude Code: 64% of its 7-day Fable window left, as it reported at 10:02 AM (18m ago).")
        #expect(sentence.contains(QuotaReading(window: fable, now: roomNow).menuWindowLabel), "the menu's and the notice's spelling of that title")
        // A row scoped to a surface is named by the surface, as the reader labels it.
        let surface: [String: Any] = ["kind": "weekly_scoped", "group": "weekly", "percent": 50.0, "resets_at": reset, "severity": "normal",
                                      "is_active": true, "scope": ["surface": ["display_name": "Cowork"]]]
        #expect(room(after: .codex, source(limits([all, surface])))?.hasPrefix("Claude Code: 50% of its 7-day Cowork window left") == true)
        // A kind this build has never seen — `kind` is an open string in the 2.1.294 schema, so a fast-mode row would
        // arrive this way — is named by the reader's own label for it, which is the card's title.
        let unseen: [String: Any] = ["kind": "weekly_fast", "group": "weekly", "percent": 41.0, "resets_at": reset, "severity": "normal", "is_active": true]
        let fast = try #require(limits([all, unseen]).first { $0.isActive })
        #expect(room(after: .codex, source(limits([all, unseen])))?.hasPrefix("Claude Code: 59% of its \(fast.label) window left") == true)
        #expect(fast.label == "Weekly Fast")
    }

    /// A Codex limit family is a different allowance from the account's own weekly, and the sentence stands alone: it
    /// carries the family the card prints as "Limit family: …".
    @Test func aCodexLimitFamilyIsNamed() throws {
        let block: [String: Any] = ["limit_id": "codex_bengalfox", "limit_name": "GPT-5.3-Codex-Spark", "plan_type": "pro",
                                    "secondary": ["used_percent": 12.0, "window_minutes": 10_080.0,
                                                  "resets_at": roomNow.addingTimeInterval(3 * 86_400).timeIntervalSince1970]]
        let spark = QuotaReader.parseCodexRateLimits(block, fetchedAt: roomNow.addingTimeInterval(-18 * 60), source: "rollout")
        #expect(spark.first?.qualifier == "GPT-5.3-Codex-Spark")
        #expect(room(source(spark)) == "Codex: 88% of its Weekly GPT-5.3-Codex-Spark window left, as it reported at 10:02 AM (18m ago).")
        // The account's own family carries no name and reads plainly.
        #expect(RoomElsewhere.windowName(QuotaReading(window: window(.codex), now: roomNow)) == "Weekly")
        // A model scope is already in the label and is not said twice.
        #expect(RoomElsewhere.windowName(QuotaReading(window: window(.claude, "7-day · Fable", scope: "Fable"), now: roomNow)) == "7-day Fable")
    }

    /// One ordering. The window the sentence names is the one the menu-bar dropdown heads that agent's card with and
    /// the one the menu title's second chip names — `QuotaSnapshot.precedes`, never a rule of this file's own.
    @Test func theWindowIsTheOneEveryQuotaSurfaceLeadsWith() throws {
        let cases: [[QuotaWindow]] = [
            // Most spent first among fresh readings.
            [window(.claude, "5-hour", used: 2, resetIn: 3 * 3600, length: 18_000), window(.claude, "7-day", used: 72),
             window(.claude, "7-day · Fable", used: 36, scope: "Fable"), window(.codex, used: 49)],
            // The window the vendor marks active.
            [window(.claude, "7-day", used: 72), window(.claude, "7-day · Fable", used: 36, scope: "Fable", active: true), window(.codex)],
            // A fresh reading before an older one, whatever each has spent.
            [window(.claude, "7-day", used: 90, readAgo: 5 * 3600), window(.claude, "5-hour", used: 10, resetIn: 3 * 3600, length: 18_000), window(.codex)],
            // A usable reading before one past its reset.
            [window(.claude, "5-hour", used: 96, resetIn: -600, readAgo: 3 * 3600, length: 18_000), window(.claude, "7-day", used: 30, readAgo: 3 * 3600), window(.codex)],
        ]
        for windows in cases {
            let snapshot = QuotaSnapshot(windows: windows, readAt: roomNow)
            let card = try #require(snapshot.summaries(at: roomNow).first { $0.agent == .claude }?.primary)
            let said = try #require(room(after: .codex, source(windows)))
            #expect(said == RoomElsewhere.sentence(for: card, calendar: utc))
            #expect(said.contains("its \(card.menuWindowLabel) window"), "\(said)")
            let first = try #require(snapshot.readings(at: roomNow).first { $0.window.agent == .claude })
            #expect(first.id == card.id)
        }
        #expect(room(after: .codex, source(cases[0])) == "Claude Code: 28% of its 7-day window left, as it reported at 10:02 AM (18m ago).")
        #expect(room(after: .codex, source(cases[3])) == "Claude Code: 70% of its 7-day window left at its last reading, 3h ago.")
    }

    /// A reading older than its own window's reset describes a period that has ended. No percentage is printed for
    /// it, on any surface, and none is printed here; the words are the card's (`QuotaRunway`).
    @Test func aWindowPastItsResetPrintsNoPercentage() throws {
        let expired = window(.claude, "5-hour", used: 96, resetIn: -3600, readAgo: 2 * 3600, length: 18_000)
        let said = try #require(room(after: .codex, source([expired])))
        #expect(said == "Claude Code: its 5-hour window reset at 9:20 AM — waiting for Claude Code's next reading.")
        #expect(!said.contains("%") && !said.contains("96") && !said.contains("4"))
        let runway = QuotaRunway(QuotaReading(window: expired, now: roomNow), calendar: utc)
        #expect(runway.state == .resetPassed)
        #expect(runway.sentence == "Reset at 9:20 AM — waiting for Claude Code's next reading", "the card's words for it")
        #expect(QuotaReading(window: expired, now: roomNow).percentLabel == "—")
        // A reset so far back the card prints no clock for it.
        #expect(room(after: .codex, source([window(.claude, "5-hour", resetIn: -500 * 86_400, readAgo: 3600, length: 18_000)]))
                == "Claude Code: the reset time of its 5-hour window has passed — waiting for Claude Code's next reading.")
        // One second after the reset is past the reset.
        let justPast = try #require(room(source([window(.codex, used: 50, resetIn: -1, readAgo: 600)])))
        #expect(!justPast.contains("%"), "\(justPast)")
        // Codex windows past their reset are kept by name only. They are cached, so "no reading" would be false.
        #expect(room(source([], expired: ["Codex Weekly"])) == "Codex: its cached window has reset — waiting for Codex's next reading.")
        #expect(room(source([], expired: ["Codex Weekly", "Codex 5-hour · GPT-5.3-Codex-Spark"]))
                == "Codex: every cached window has reset — waiting for Codex's next reading.")
        // A current Codex window beside the ones that have reset is the one read.
        #expect(room(source([window(.codex)], expired: ["Codex 5-hour"]))?.hasPrefix("Codex: 71% of its Weekly window left") == true)
        // Names of Codex's say nothing about Claude Code.
        #expect(room(after: .codex, source([], expired: ["Codex Weekly"])) == "No Claude Code reading is cached.")
    }

    /// A percentage that is not a number is not a percentage of zero: no figure, as the menu bar and the card have it.
    @Test func anUnreadablePercentagePrintsNoNumber() throws {
        for used in [Double.nan, -5, .infinity] {
            let said = try #require(room(source([window(.codex, used: used)])))
            #expect(said == "Codex: no current reading of its Weekly window — waiting for Codex to write one.", "\(used)")
        }
        #expect(QuotaRunway(QuotaReading(window: window(.codex, used: .nan), now: roomNow), calendar: utc).sentence
                == "No current reading — waiting for Codex to write one")
    }

    @Test func spendControlIsSaidBesideThePercentage() {
        #expect(room(source([window(.codex, spendControl: true)]))
                == "Codex: 71% of its Weekly window left and spend control reached, as it reported at 10:02 AM (18m ago).")
        #expect(room(source([window(.codex, readAgo: 2 * 3600, spendControl: true)]))
                == "Codex: 71% of its Weekly window left and spend control reached at its last reading, 2h ago.")
    }

    /// The percentage is `QuotaReading.percentLabel`, the clock `QuotaRunway.clock`, the age `QuotaReading.cacheLabel`:
    /// whatever those print for a window, the sentence prints the same.
    @Test func thePercentageTheClockAndTheAgeAreTheQuotaSurfacesOwn() throws {
        for used in [0, 0.4, 28.4, 71.5, 99.6, 100, 104.2] {
            for readAgo in [0, 59, 61, 1_080, 1_800, 1_801, 11_100, 176_400] as [TimeInterval] {
                let w = window(.codex, used: used, readAgo: readAgo)
                let reading = QuotaReading(window: w, now: roomNow)
                let said = try #require(room(source([w])))
                #expect(said.hasPrefix("Codex: \(reading.percentLabel) of its Weekly window left"), "\(said)")
                let age = try #require(reading.cacheLabel.hasPrefix("Cached ") ? String(reading.cacheLabel.dropFirst("Cached ".count)) : nil)
                if reading.isFresh {
                    let fetched = try #require(w.fetchedAt)
                    let clock = try #require(QuotaRunway.clock(fetched, now: roomNow, calendar: utc))
                    #expect(said.hasSuffix(", as it reported at \(clock) (\(age))."), "\(said)")
                } else {
                    #expect(said.hasSuffix(" at its last reading, \(age)."), "\(said)")
                }
            }
        }
        #expect(room(source([window(.codex, used: 99.6)]))?.hasPrefix("Codex: <1% of its Weekly window left") == true)
        #expect(room(source([window(.codex, used: 104.2)]))?.hasPrefix("Codex: 0% of its Weekly window left") == true)
    }

    /// HANDOFF_PLAN §3 rule 4, over every sentence this code can produce and everywhere it is said: *switch*, *instead*,
    /// *will last*, *enough* do not appear — nor a run-out time, a recommendation, a cause or a promise.
    @Test func noSentenceGivesAdviceOrARunOutTime() {
        let sentences = everySentence()
        #expect(sentences.count == 2 * 22, "every shape, for both agents: \(sentences.count)")
        #expect(Set(sentences).count == sentences.count, "each shape is its own sentence")
        var said = sentences + [RoomElsewhere.note, ScreenNote.roomElsewhere(on: .overview).text, ScreenNote.roomElsewhere(on: .runtime).text]
        // As a notice's clause, as VoiceOver reads it under the ending, and as the whole notice body.
        for agent in [AgentKind.claude, .codex] {
            let session = liveSession(agent, turn: endedOnLimit(agent))
            for sentence in sentences {
                said.append(RoomElsewhere.clause(sentence))
                said.append(LiveStateWithRoom.spoken(session.state, now: roomNow, room: sentence))
                said.append(LiveNotifier.endedNotice(session, ranFor: 845, watched: agent == .claude, atLeast: false, key: "k", room: sentence).body)
            }
        }
        let banned = ["switch", "instead", "will last", "enough",
                      "will", "should", "recommend", "advise", "try", "plenty", "run out", "runs out", "ran out", "empty",
                      "because", "safe", "lasts", "forecast says", "!"]
        for sentence in said {
            let lower = sentence.lowercased()
            for word in banned {
                let found = word == "!" ? lower.contains("!") : lower.range(of: "\\b\(word)\\b", options: .regularExpression) != nil
                #expect(!found, "“\(sentence)” says “\(word)”")
            }
        }
        // And each sentence is a sentence: it names the agent it is about, and ends once.
        for sentence in sentences {
            #expect(sentence.contains("Codex") || sentence.contains("Claude Code"), "\(sentence)")
            #expect(sentence.hasSuffix(".") && !sentence.hasSuffix(".."), "\(sentence)")
            #expect(!sentence.contains("  ") && !sentence.contains("its  "), "\(sentence)")
        }
    }

    // MARK: Live and the quota card reach the same sentence

    /// A live card gates the sentence on the same mapping the Sessions column files an ending under.
    @Test func aLiveTurnGainsItOnlyWhenItsOwnWordIsALimit() {
        let both = source([window(.claude, "7-day", used: 28), window(.codex)])
        let words = ["usage_limit_exceeded", "usage_limit_reached", "rate_limit", "rate_limit_error", "billing_error",
                     "server_overloaded", "overloaded", "response_stream_disconnected", "http_connection_failed", "internal_server_error",
                     "other", "error", "replaced", "review_ended", "budget_limited", "interrupted", "a_word_no_build_has_written"]
        for word in words {
            let state = LiveState.ready(since: roomNow, ranFor: 600, interrupted: false, problem: word)
            let said = RoomElsewhere.sentence(afterLive: state, agent: .codex, source: both, now: roomNow, calendar: utc)
            #expect((said != nil) == (TurnEnding.kind(code: word) == .limit), "\(word)")
        }
        let limitState = LiveState.ready(since: roomNow, ranFor: 600, interrupted: false, problem: "usage_limit_exceeded")
        #expect(RoomElsewhere.sentence(afterLive: limitState, agent: .codex, source: both, now: roomNow, calendar: utc)
                == room(after: .codex, both))
        // No ending, no sentence: a turn that finished, one the person stopped, one still running or waiting.
        for state in [LiveState.ready(since: roomNow, ranFor: 600, interrupted: false), .ready(since: roomNow, ranFor: 600, interrupted: true),
                      .working(since: roomNow), .waiting(reason: "dialog open", since: roomNow), .running(lastActivity: roomNow)] {
            #expect(RoomElsewhere.sentence(afterLive: state, agent: .claude, source: both, now: roomNow, calendar: utc) == nil, "\(state)")
        }
    }

    /// The quota card's line: the events of the card's own window, whose agent is the one that hit the limit.
    @Test func theQuotaCardsEventsNameTheOtherAgent() throws {
        let both = source([window(.claude, "7-day", used: 100), window(.codex)])
        var record = ActivityFixtures.record("limit", agent: .claude, at: roomNow.addingTimeInterval(-5 * 3600))
        record.endings = [TurnEnding(kind: .limit, code: "rate_limit", sentence: .weeklyLimit, window: .weekly,
                                     resetsAt: roomNow.addingTimeInterval(3 * 86_400), at: roomNow.addingTimeInterval(-4 * 3600), record: 9)]
        let facts = RecordedFacts.build([record], now: roomNow, calendar: utc)
        let events = facts.events(in: both.quota.windows[0], now: roomNow)
        #expect(events.count == 1)
        #expect(RoomElsewhere.sentence(after: events, source: both, now: roomNow, calendar: utc) == room(both))
        #expect(RoomElsewhere.sentence(after: [], source: both, now: roomNow, calendar: utc) == nil, "no limit in this window: nothing")
    }

    // MARK: The ended notice

    private let settings = LiveNotifier.Settings()

    /// The clause, once, after the ending — and the whole body under 160 characters with it.
    @Test func theEndedNoticeCarriesTheClauseOnce() throws {
        let old = try #require(room(after: .codex, source([window(.claude, "7-day", used: 28, readAgo: 2 * 3600)])))
        let session = liveSession(.codex, turn: endedOnLimit(.codex))
        let notice = LiveNotifier.endedNotice(session, ranFor: 845, watched: false, atLeast: false, key: "t1", room: old)
        #expect(notice.title == "Codex stopped in atlas-web")
        #expect(notice.body == "Investigate dashboard layout shift · turn ended: usage limit reached · turn ran 14 min · "
                + "Claude Code: 72% of its 7-day window left at its last reading, 2h ago")
        #expect(notice.body.count < 160, "\(notice.body.count)")
        #expect(notice.body.components(separatedBy: "Claude Code:").count == 2, "once")
        // The fresh sentence, the longest, with a session named in a few words.
        let fresh = try #require(room(source([window(.codex)])))
        let short = LiveNotifier.endedNotice(liveSession(name: "Fix flaky export test", turn: endedOnLimit(.claude)), ranFor: 1_920,
                                             watched: true, atLeast: false, key: "k", room: fresh)
        #expect(short.body == "Fix flaky export test · turn ended: usage or rate limit reached · after 32 min · "
                + "Codex: 71% of its Weekly window left, as it reported at 10:02 AM (18m ago)")
        #expect(short.body.count < 160, "\(short.body.count)")
        // No sentence, no clause: the body is what it was.
        let plain = LiveNotifier.endedNotice(session, ranFor: 845, watched: false, atLeast: false, key: "t1")
        #expect(plain.body == "Investigate dashboard layout shift · turn ended: usage limit reached · turn ran 14 min")
        #expect(plain.id == notice.id, "the clause changes no identity: the notice is still said once per turn")
    }

    /// A body the clause would carry to 160 characters or past it loses the clause — never the ending.
    @Test func aBodyThatWouldNotFitShortensTheNameBeforeItDropsTheClause() throws {
        #expect(LiveNotifier.endedBodyLimit == 160)
        for sentence in everySentence() {
            for length in stride(from: 1, through: 220, by: 1) {
                let name = String(repeating: "n", count: length)
                let session = liveSession(.codex, name: name, turn: endedOnLimit(.codex))
                let plain = LiveNotifier.endedNotice(session, ranFor: 845, watched: false, atLeast: false, key: "k").body
                let body = LiveNotifier.endedNotice(session, ranFor: 845, watched: false, atLeast: false, key: "k", room: sentence).body
                let clause = RoomElsewhere.clause(sentence)
                // " · <ending> · <length>": what follows the name, and survives whatever the name's length.
                let rest = String(plain.dropFirst(length))
                #expect(body.contains(rest), "the ending and the length survive (\(length))")
                #expect(body.count < 160 || body == plain, "\(body.count)")
                if (plain + " · " + clause).count < 160 { #expect(body == plain + " · " + clause); continue }
                // What is left for the name once the ending, the length and the clause are in.
                let left = 159 - rest.count - " · ".count - clause.count
                if left >= LiveNotifier.endedNameMinimum {
                    #expect(body == String(repeating: "n", count: left - 1) + "…" + rest + " · " + clause, "the name gives way before the reading (\(length))")
                    #expect(body.count == 159)
                } else {
                    #expect(body == plain, "a clause no name could make room for is dropped, never the ending")
                }
            }
        }
        // The edge itself, with the sentence the plan leads with (74 characters as a clause).
        let fresh = try #require(room(source([window(.codex)])))
        #expect(RoomElsewhere.clause(fresh).count == 74)
        func body(nameLength: Int, room: String? = fresh) -> String {
            LiveNotifier.endedNotice(liveSession(.claude, name: String(repeating: "n", count: nameLength), turn: endedOnLimit(.claude)),
                                     ranFor: 600, watched: false, atLeast: false, key: "k", room: room).body
        }
        // name + " · turn ended: usage or rate limit reached · turn ran 10 min" (60) + " · " + 74.
        #expect(body(nameLength: 22).count == 159 && body(nameLength: 22).hasSuffix("(18m ago)"))
        #expect(body(nameLength: 23) == String(repeating: "n", count: 21) + "… · turn ended: usage or rate limit reached · turn ran 10 min · " + RoomElsewhere.clause(fresh))
        // A session with no name of its own is called by its 36-character id: the reading is still there.
        #expect(body(nameLength: 36).hasSuffix("(18m ago)") && body(nameLength: 36).count == 159)
        #expect(body(nameLength: 200).contains("turn ended: usage or rate limit reached") && body(nameLength: 200).hasSuffix("(18m ago)"))
        // A clause that would leave the name fewer than twelve characters is the one that goes.
        let long = String(repeating: "w", count: 90) + "."
        #expect(body(nameLength: 40, room: long) == String(repeating: "n", count: 40) + " · turn ended: usage or rate limit reached · turn ran 10 min")
    }

    /// End to end through the decision: a Codex turn that ran five minutes and ended on its usage limit is announced
    /// with Claude Code's reading; the same turn with no snapshot handed in says nothing about another agent; and a
    /// turn that ended on any other error never does.
    @Test func theDecisionAddsTheClauseToALimitEndingOnly() throws {
        func at(_ t: TimeInterval) -> Date { roomNow.addingTimeInterval(t) }
        let quota = source([window(.claude, "7-day", used: 28, readAgo: 2 * 3600), window(.codex, used: 100)])
        func ended(problem: String?, room: RoomElsewhere.Source?, name: String = "Port the billing tables") -> [LiveNotice] {
            var watch = LiveWatch(entries: [:], primed: true)
            let start = LiveTurn(phase: .working, since: at(0), turnID: "t1")
            func thread(_ turn: LiveTurn) -> [LiveSession] { [liveSession(.codex, name: name, turn: turn)] }
            watch = LiveNotifier.decide(thread(start), watch: watch, settings: settings, room: room, now: at(0)).watch
            let end = LiveTurn(phase: .ready, since: at(300), ranFor: 300, problem: problem, turnID: "t1")
            watch = LiveNotifier.decide(thread(end), watch: watch, settings: settings, room: room, now: at(300)).watch
            return LiveNotifier.decide(thread(end), watch: watch, settings: settings, room: room, now: at(306)).deliver
        }
        let said = ended(problem: "usage_limit_exceeded", room: quota)
        #expect(said.map(\.kind) == [.finished])
        // The age is counted to the decision's own clock: 2 h and 306 s after the reading.
        #expect(said.first?.body == "Port the billing tables · turn ended: usage limit reached · turn ran 5 min · "
                + "Claude Code: 72% of its 7-day window left at its last reading, 2h 5m ago")
        #expect(ended(problem: "usage_limit_exceeded", room: nil).first?.body
                == "Port the billing tables · turn ended: usage limit reached · turn ran 5 min")
        #expect(ended(problem: "server_overloaded", room: quota).first?.body
                == "Port the billing tables · turn ended: server overloaded · turn ran 5 min")
        #expect(ended(problem: nil, room: quota).first?.body == "Port the billing tables · turn ran 5 min")
        // One agent installed: the limit is announced as before.
        #expect(ended(problem: "usage_limit_exceeded", room: source(quota.quota.windows, installed: [.codex])).first?.body
                == "Port the billing tables · turn ended: usage limit reached · turn ran 5 min")
        // A session named at length: the same clause would carry the body to 160 characters, so the name is shortened
        // to make room for it — the title already names the project — and the ending and the reading are both said.
        let long = ended(problem: "usage_limit_exceeded", room: quota, name: "Investigate dashboard layout shift").first?.body
        let clause = "Claude Code: 72% of its 7-day window left at its last reading, 2h 5m ago"
        let rest = "turn ended: usage limit reached · turn ran 5 min"
        let kept = 159 - " · ".count - rest.count - " · ".count - clause.count
        #expect(kept >= LiveNotifier.endedNameMinimum && kept < 34)
        #expect(long == String("Investigate dashboard layout shift".prefix(kept - 1)) + "… · " + rest + " · " + clause)
        #expect(long?.count == 159)
    }

    // MARK: VoiceOver's words, and the note

    /// The ending, then the sentence — in the state line's element and in the card's own label.
    @Test func voiceOverReadsTheSentenceAfterTheEnding() throws {
        let sentence = try #require(room(source([window(.codex)])))
        let session = liveSession(turn: endedOnLimit(.claude))
        let line = LiveStateWithRoom.spoken(session.state, now: roomNow, room: sentence)
        #expect(line == "Ready, turn ended: usage or rate limit reached, 3 min. " + sentence)
        let card = RoomElsewhere.spoken(ending: LiveStateCopy.spoken(session, now: roomNow), room: sentence)
        #expect(card == "Investigate dashboard layout shift, Claude Code: Ready, turn ended: usage or rate limit reached, 3 min. " + sentence)
        for spoken in [line, card] {
            let ending = try #require(spoken.range(of: "turn ended: usage or rate limit reached"))
            let reading = try #require(spoken.range(of: sentence))
            #expect(ending.upperBound <= reading.lowerBound, "\(spoken)")
            #expect(spoken.components(separatedBy: sentence).count == 2, "once")
        }
        // No sentence: the label is the state line's own, unchanged.
        #expect(LiveStateWithRoom.spoken(session.state, now: roomNow, room: nil) == "Ready, turn ended: usage or rate limit reached, 3 min")
        #expect(RoomElsewhere.spoken(ending: "Limit reached today, 12:26 AM · 2 sessions", room: sentence)
                == "Limit reached today, 12:26 AM · 2 sessions. " + sentence)
        #expect(RoomElsewhere.spoken(ending: "It ended.", room: "It reads.") == "It ended. It reads.")
    }

    /// The claim behind the ⓘ: one sentence about what the line is, on demand, on the two screens that show the line.
    @Test func theNoteIsDeclaredOnceAndShownOnDemand() {
        let overview = ScreenNote.roomElsewhere(on: .overview), runtime = ScreenNote.roomElsewhere(on: .runtime)
        for note in [overview, runtime] {
            #expect(note.claim == .roomElsewhere)
            #expect(note.placement == .onDemand && note.scope == .row, "never body text: the sentence is the body text")
            #expect(note.text == RoomElsewhere.note)
            #expect(!note.anchor.isEmpty)
        }
        #expect(overview.screen == .overview && overview.anchor == "quota.card.info", "the quota card's own ⓘ")
        #expect(runtime.screen == .runtime && overview.id != runtime.id)
        #expect(ScreenNote.Claim.allCases.contains(.roomElsewhere))
        #expect(RoomElsewhere.note.contains("local readings") && RoomElsewhere.note.contains("automatic checks"))
    }
}

// MARK: - The model, the cards and what VoiceOver finds on them

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct RoomElsewhereSurfaceTests {
    private static let schemes: [ColorScheme] = [.light, .dark]

    /// The working-day model with Codex's reading four minutes old and Claude Code's a day and two hours old — the
    /// usual shape (HANDOFF_PLAN R32): Codex writes a reading every turn, Claude Code only when something asks.
    private func model() -> AppModel {
        let model = designModel()
        model.inventory.agents.removeAll { $0.kind == .antigravity }
        let now = model.quotaDisplayDate
        model.quota.windows = model.quota.windows.map { w in
            var w = w
            if w.agent == .claude { w.fetchedAt = now.addingTimeInterval(-26 * 3600) }
            return w
        }
        model.quota.readAt = now
        return model
    }

    /// SwiftUI has no accessibility nodes to give until it has drawn once.
    private func pump(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    private func settle(_ host: NSView, until done: () -> Bool) async throws {
        for _ in 0..<150 where !done() {
            pump(host)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The thin wrapper: the model's own snapshot, its installed agents and the clock every quota surface reads.
    @Test func theModelSuppliesTheSnapshotTheAgentsAndTheClock() throws {
        let model = model()
        let now = model.quotaDisplayDate
        let codex = try #require(model.quota.lead(at: now)).window
        #expect(codex.agent == .codex && codex.label == "Weekly")
        let afterClaude = try #require(model.roomElsewhere(after: limit(), agent: .claude))
        #expect(afterClaude == RoomElsewhere.sentence(for: QuotaReading(window: codex, now: now)))
        #expect(afterClaude.hasPrefix("Codex: 51% of its Weekly window left, as it reported at ") && afterClaude.hasSuffix(" (4m ago)."), "\(afterClaude)")
        // After a Codex limit: Claude Code's lead by the house order — its most-spent usable window — a day old.
        #expect(model.roomElsewhere(after: limit(.usage, code: "usage_limit_exceeded"), agent: .codex)
                == "Claude Code: 28% of its 7-day window left at its last reading, 1d 2h ago.")
        #expect(model.roomElsewhere(after: TurnEnding(kind: .overloaded, record: 1), agent: .claude) == nil)
        // The live card's and the quota card's ways in say the same thing.
        let live = liveSession(turn: endedOnLimit(.claude, at: now))
        #expect(model.roomElsewhere(for: live) == afterClaude)
        #expect(model.roomElsewhere(for: liveSession(turn: LiveTurn(phase: .working, since: now))) == nil)
        #expect(model.roomElsewhere(after: [LimitEvent]()) == nil)
        // Only the cached snapshot is read: asking changes nothing in it.
        let before = model.quota.windows
        _ = model.roomElsewhere(after: limit(), agent: .claude)
        #expect(model.quota.windows == before && model.quota.readAt == now)
        // One agent installed: nothing, wherever it is asked.
        model.inventory.agents.removeAll { $0.kind == .codex }
        #expect(model.roomSource.installed == [.claude, .cursor])
        #expect(model.roomElsewhere(after: limit(), agent: .claude) == nil)
        #expect(model.roomElsewhere(for: live) == nil)
        // A binary on the PATH with no folder was never run here: still one agent, as the quota card's own empty
        // state counts it (`emptyQuotaCopy`).
        model.quota.windows.removeAll { $0.agent == .codex }
        model.inventory.agents.append(AgentStatus(kind: .codex, homeExists: false, cliPath: "/usr/local/bin/codex", version: nil,
                                                  homePath: "/fixture/.codex", dataSizeBytes: 0, lastActivity: nil))
        #expect(model.installedAgents.contains { $0.kind == .codex } && !model.roomSource.installed.contains(.codex))
        #expect(model.roomElsewhere(after: limit(), agent: .claude) == nil)
        // Its folder exists and nothing in it carries a reading: that is said.
        model.inventory.agents.removeAll { $0.kind == .codex }
        model.inventory.agents.append(AgentStatus(kind: .codex, homeExists: true, cliPath: nil, version: nil,
                                                  homePath: "/fixture/.codex", dataSizeBytes: 0, lastActivity: nil))
        #expect(model.roomElsewhere(after: limit(), agent: .claude) == "No Codex reading is cached.")
    }

    /// The live card under the ending: one element reads the ending and then the sentence, and no element reads the
    /// sentence without the ending before it.
    @Test func theLiveCardReadsTheSentenceAfterTheEnding() async throws {
        let model = model()
        let now = model.quotaDisplayDate
        let session = liveSession(turn: endedOnLimit(.claude, at: now))
        let sentence = try #require(model.roomElsewhere(for: session))
        let card = LiveSessionCard(session: session, now: now).environmentObject(model).frame(width: 360).padding(20)
        let (window, host) = RightClick.host(card, size: NSSize(width: 400, height: 320))
        defer { window.close() }
        try await settle(host) { AXTree.words(in: host).contains { $0.contains(sentence) } }
        let words = AXTree.words(in: host)
        let line = LiveStateWithRoom.spoken(session.state, now: now, room: sentence)
        #expect(words.contains(line), "\(words)")
        let carrying = words.filter { $0.contains(sentence) }
        #expect(!carrying.isEmpty)
        for word in carrying {
            let ending = try #require(word.range(of: "turn ended: usage or rate limit reached"), "the sentence alone: \(word)")
            let reading = try #require(word.range(of: sentence))
            #expect(ending.upperBound <= reading.lowerBound, "\(word)")
        }
        // A card whose turn simply finished carries no such line.
        let finished = liveSession(turn: LiveTurn(phase: .ready, since: now.addingTimeInterval(-185), ranFor: 845))
        let (other, otherHost) = RightClick.host(LiveSessionCard(session: finished, now: now).environmentObject(model).frame(width: 360),
                                                 size: NSSize(width: 360, height: 300))
        defer { other.close() }
        try await settle(otherHost) { AXTree.words(in: otherHost).contains { $0.hasPrefix("Ready") } }
        #expect(!AXTree.words(in: otherHost).contains { $0.contains("Codex:") }, "\(AXTree.words(in: otherHost))")
    }

    /// Three sessions as Live Runtime draws them: Claude Code ended on a limit (Codex's fresh reading under it), a
    /// Codex thread ended on its limit (Claude Code's day-old reading), and one that finished (nothing).
    @Test func theLiveCardsRender() throws {
        let model = model()
        let now = model.quotaDisplayDate
        var claude = liveSession(turn: endedOnLimit(.claude, at: now))
        claude.contextTokens = 148_000
        claude.model = "claude-opus-5"
        var codex = liveSession(.codex, id: "t9", name: "Port the billing tables", cwd: "/Users/ana/code/ledger-api", turn: endedOnLimit(.codex, at: now))
        codex.contextTokens = 96_000
        codex.contextWindow = 272_000
        var finished = liveSession(id: "s3", name: "Tidy the release notes", cwd: "/Users/ana/code/orbit-cli",
                                   turn: LiveTurn(phase: .ready, since: now.addingTimeInterval(-90), ranFor: 320))
        finished.contextTokens = 31_000
        #expect(model.roomElsewhere(for: claude)?.hasPrefix("Codex: 51% of its Weekly window left, as it reported at ") == true)
        #expect(model.roomElsewhere(for: codex) == "Claude Code: 28% of its 7-day window left at its last reading, 1d 2h ago.")
        #expect(model.roomElsewhere(for: finished) == nil)
        for scheme in Self.schemes {
            let cards = BalancedGrid(minimumItemWidth: 320, spacing: 12) {
                LiveSessionCard(session: claude, now: now)
                LiveSessionCard(session: codex, now: now)
                LiveSessionCard(session: finished, now: now)
            }
            .padding(20).frame(width: 1_080).background(HerdwayTheme.canvas).environmentObject(model).preferredColorScheme(scheme)
            try renderForReview(cards, size: NSSize(width: 1_080, height: 300), name: "room-live-cards-\(scheme)")
            // The narrowest a card is laid out at, where the sentence wraps.
            try renderForReview(LiveSessionCard(session: claude, now: now).frame(width: 320).padding(20).background(HerdwayTheme.canvas)
                                    .environmentObject(model).preferredColorScheme(scheme),
                                size: NSSize(width: 360, height: 300), name: "room-live-card-narrow-\(scheme)")
        }
    }

    /// Limit events for the two windows the cards below show, as three Claude Code sessions and one Codex thread
    /// recorded them.
    private func limitRecords(_ model: AppModel, now: Date) throws -> (claude: QuotaWindow, codex: QuotaWindow) {
        let claude = try #require(model.quota.windows.first { $0.agent == .claude && $0.label == "7-day" })
        let codex = try #require(model.quota.windows.first { $0.agent == .codex })
        let claudeReset = try #require(claude.resetsAt)
        var records: [SessionRecord] = []
        for i in 0..<3 {
            var r = ActivityFixtures.record("limit-\(i)", agent: .claude, at: now.addingTimeInterval(-5 * 3600 - Double(i) * 60), project: "/code/atlas-web")
            r.endings = [TurnEnding(kind: .limit, code: "rate_limit", sentence: .weeklyLimit, window: .weekly,
                                    resetsAt: claudeReset.addingTimeInterval(Double(i) * 20),
                                    at: now.addingTimeInterval(-4.5 * 3600 + Double(i) * 30), record: 9)]
            records.append(r)
        }
        var thread = ActivityFixtures.record("limit-codex", agent: .codex, at: now.addingTimeInterval(-3 * 3600), project: "/code/ledger-api")
        thread.endings = [TurnEnding(kind: .limit, code: "usage_limit_exceeded", sentence: .usageLimit, window: .usage,
                                     resetsAt: codex.resetsAt, at: now.addingTimeInterval(-2 * 3600), record: 40)]
        records.append(thread)
        model.recordedFacts = RecordedFacts.build(records, now: now)
        return (claude, codex)
    }

    private func quotaCard(_ window: QuotaWindow, _ model: AppModel, now: Date) -> some View {
        QuotaWindowCard(window: window, now: now).environmentObject(model).padding(16)
            .groupBoxStyle(HerdwayCardStyle()).background(HerdwayTheme.canvas)
    }

    /// The quota card's "Limit reached" line gains the sentence for the current window, and only there: a window no
    /// session ran into says nothing about another agent.
    @Test func theQuotaCardCarriesTheSentenceUnderItsLimitLine() async throws {
        let model = model()
        let now = model.quotaDisplayDate
        let (claude, codex) = try limitRecords(model, now: now)
        let line = try #require(RecordCopy.limitReachedLine(model.recordedFacts.events(in: claude, now: now), now: now))
        let sentence = try #require(model.roomElsewhere(after: model.recordedFacts.events(in: claude, now: now), now: now))
        #expect(sentence.hasPrefix("Codex: 51% of its Weekly window left, as it reported at "), "\(sentence)")
        #expect(model.roomElsewhere(after: model.recordedFacts.events(in: codex, now: now), now: now)
                == "Claude Code: 28% of its 7-day window left at its last reading, 1d 2h ago.")
        let (window, host) = RightClick.host(quotaCard(claude, model, now: now), size: NSSize(width: 420, height: 600))
        defer { window.close() }
        try await settle(host) { AXTree.words(in: host).contains { $0.contains(sentence) } }
        let words = AXTree.words(in: host)
        let carrying = words.filter { $0.contains(sentence) }
        #expect(!carrying.isEmpty, "\(words)")
        for word in carrying {
            let limitRange = try #require(word.range(of: line), "the sentence without its limit line: \(word)")
            let reading = try #require(word.range(of: sentence))
            #expect(limitRange.upperBound <= reading.lowerBound, "\(word)")
        }
        // A window nobody ran into: no limit line and no sentence.
        let fable = try #require(model.quota.windows.first { $0.scopeLabel == "Fable" })
        #expect(model.recordedFacts.events(in: fable, now: now).isEmpty)
        let (other, otherHost) = RightClick.host(quotaCard(fable, model, now: now), size: NSSize(width: 420, height: 600))
        defer { other.close() }
        try await settle(otherHost) { AXTree.words(in: otherHost).contains { $0.contains("left") } }
        #expect(!AXTree.words(in: otherHost).contains { $0.contains("Codex:") || $0.contains("Limit reached") })
    }

    @Test func theQuotaCardsRender() throws {
        let model = model()
        let now = model.quotaDisplayDate
        let (claude, codex) = try limitRecords(model, now: now)
        for scheme in Self.schemes {
            // Each window's own card: a fresh reading of Codex under Claude Code's limit, a day-old reading of Claude
            // Code under Codex's.
            try renderForReview(quotaCard(claude, model, now: now).preferredColorScheme(scheme),
                                size: NSSize(width: 420, height: 560), name: "room-quota-card-claude-\(scheme)")
            try renderForReview(quotaCard(codex, model, now: now).preferredColorScheme(scheme),
                                size: NSSize(width: 420, height: 560), name: "room-quota-card-codex-\(scheme)")
            // The narrowest the Overview's grid lays a card out at.
            try renderForReview(quotaCard(claude, model, now: now).preferredColorScheme(scheme),
                                size: NSSize(width: 302, height: 600), name: "room-quota-card-narrow-\(scheme)")
        }
    }
}
