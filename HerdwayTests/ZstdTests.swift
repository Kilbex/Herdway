import Testing
import Foundation
import SQLite3
@testable import Herdway

// MARK: - Reading the rollouts Codex compresses
//
// Codex 0.163 compresses a rollout it has finished with into `rollout-….jsonl.zst` and removes the original, while
// its state database goes on naming the `.jsonl`. Herdway read every such thread — 1,666 of the 1,824 in this Mac's
// 90-day window — as a transcript "no longer on disk". `Zstd` decodes them; these hold the decoder to the frames
// `zstd` writes, and every reader of a rollout to the same answer from the compressed file as from the plain one.
//
// Measured before this suite was written (2026-10-18), outside it: the decoder's output matched `zstd -dc` byte for
// byte on 305 fixtures across every compression level, strategy and window, and on all 2,692 compressed rollouts on
// this Mac (13.1 GB of content); 700,000 damaged inputs under AddressSanitizer each ended in an error, never a crash.

/// The content the embedded fixtures were compressed from, rebuilt the same way on every run: `zstd` 1.5.7 made each
/// fixture from exactly these bytes, so a test can compare what the decoder gives with all of them.
enum ZstdFixtureContent {
    struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return state >> 33 }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    }

    static let words = ["the", "rollout", "token", "count"]

    /// JSON lines whose fields repeat often, with words drawn from a short list.
    static func text(lines: Int, seed: UInt64) -> Data {
        var g = Generator(state: seed)
        var out = ""
        for i in 0..<lines {
            let sentence = (0..<(2 + g.below(2))).map { _ in words[g.below(words.count)] }.joined(separator: " ")
            out += #"{"line":\#(i % 8),"kind":"\#(["event_msg", "response_item", "turn_context"][g.below(3)])","text":"\#(sentence)"}"# + "\n"
        }
        return Data(out.utf8)
    }

    /// A Codex rollout: `session_meta`, then turns with a tool call each, then the cumulative counter.
    static func rollout(id: String = "0199a6f0-0000-7000-8000-00000000c0de", turns: Int = 24) -> Data {
        let start = Date(timeIntervalSince1970: 1_791_536_400)    // 2026-10-09 09:00 UTC
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func at(_ s: Double) -> String { f.string(from: start.addingTimeInterval(s)) }
        var lines = [#"{"timestamp":"\#(at(0))","type":"session_meta","payload":{"id":"\#(id)","timestamp":"\#(at(0))","cwd":"/work/codex","thread_source":"user","cli_version":"0.163.0"}}"#]
        for j in 0..<turns {
            let t = at(Double(j + 1) * 60)
            lines += [
                #"{"timestamp":"\#(t)","type":"turn_context","payload":{"model":"gpt-5.5","effort":"high"}}"#,
                #"{"timestamp":"\#(t)","type":"event_msg","payload":{"type":"user_message","message":"Compressed task \#(j)"}}"#,
                #"{"timestamp":"\#(t)","type":"response_item","payload":{"type":"function_call","name":"exec","call_id":"c\#(j)","arguments":"{}"}}"#,
                #"{"timestamp":"\#(t)","type":"response_item","payload":{"type":"function_call_output","call_id":"c\#(j)","output":"done \#(j)"}}"#,
                #"{"timestamp":"\#(t)","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Answered turn \#(j) from the compressed rollout"}]}}"#,
                #"{"timestamp":"\#(t)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(1_000 * (j + 1)),"cached_input_tokens":\#(400 * (j + 1)),"output_tokens":\#(100 * (j + 1)),"reasoning_output_tokens":\#(10 * (j + 1)),"total_tokens":\#(1_100 * (j + 1))},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100,"total_tokens":1100},"model_context_window":258000}}}"#,
            ]
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// Bytes no match shortens: compressed, they stay one raw block.
    static func noise(count: Int = 1_500, seed: UInt64 = 7) -> Data {
        var g = Generator(state: seed)
        return Data((0..<count).map { _ in UInt8(truncatingIfNeeded: g.next()) })
    }
}

/// Frames `zstd` 1.5.7 wrote from `ZstdFixtureContent`, kept as base64 so the suite needs no `zstd` to run. Between
/// them: one-block and many-block frames, four Huffman streams and one, literals raw, RLE, coded with a new tree and
/// with the previous block's, sequence tables predefined, FSE-coded, RLE-coded and repeated, raw and RLE blocks, and
/// frames with and without a content size and a checksum — every path the frames Codex writes take.
enum ZstdFixtures {
    static func fixture(_ base64: String) -> Data { Data(base64Encoded: base64, options: .ignoreUnknownCharacters)! }

    /// `rollout()` at level 19, with its content size and checksum: one block, four Huffman streams.
    static let rollout = fixture("""
        KLUv/WTxZjUkAIYvgCFAa9z7FAu3G/3XakSw6SvwyYJFqJGQpKREXJKlMIqfrwmIAIoAYwAKBykvagptoXAWKlFvkhKJphDVAY14DMUDvYX2IolR
        oqnxEuDxUBiwngFTU1CcZ2quwUwNySnN0qbFQmskRiBhkhwCDgZRrUEGfyEQgQlfGEtUiWoc1ZCoZpEehoWhELW8BimR5DjXnEpUYzA8hSgDRAxA
        TBAThgUMEZgIV1SVKAa0PNcg56mG+kDEb02UQ2oix6E8tzwKeSAmoigiJ5KcQlhp2oJBxEyUixrKszxJSkROoyVID+GhHubQFu8ASVPigIdD06bm
        cNGASpSDKHKcWx5papHUqOQ1GK8hKY8GlSj3ogY1FNOCjKIQxbSFBi3R8yzMY6JGAmrPUZqLJMYhwS3v0DTn2sSAJAKVKEQ1xeKUurq6q6v6qpma
        mqqpmZyJmYiZiYnJGCbDZJiYjDHmjD37Z8+esf9/3f/1a/369b/WWr+WL/fly9dyd3dv7/b2du/uRu3mZm5u7mZmdublXV5e5t1dzV1d1dXVXVXV
        V03N1NTUzuzMu7y8zNu7ynZVV1d3lVVfNVNTUzU3kzNRURM1UTNRUVHxUVEZQ2WoDBWVoTLmjP2zZ8/Ys39d/2v9+vW/fq1fy3358rV8ubN7t7e3
        e3s3ejdzc3M3N7Mz7/LyMi/vau9qgbiokaRIRERBkqSQYTchSyCjUbMGUjgMwiAECAFCgBCkFEMhBEMUAUQRICSBQtAhDvG5B46MdTSp+U6kawnI
        CVw77mHSq7ZUanNOz88A2FI7tul5ClfpWpvZKbLZh3YC9469mPSqNpWadyJoVwKCT8DSyTFMWtV2ip5nog3bYgagRZpjZ5wj0CdT8clldNq8RqCV
        2mNNrye4Sq/ZstHhbFYAmOpv054nuKqu2ZkdkZt9sCew99jDVK9qqam5M9IzDuUE7h17MelVbSrVPKfnswCstB1r9jzBVXXNzuyI3OyDPYG9xx6m
        elVLTTXn7PkMQCu1x5peT3CVXrNZOyKb3R+0E7h37MGkV7Wo1LizREqhegdoKg4iqRCrjwt+QnXWZ2p+ADJMYkbVhFqH/09LqCCE/xLGTZhDOYGP
        cg2Q0LljCPRMRU/o1I3ISnhUM141bT7RVb8G9YwM5yComrNNbWuWwlQaETrNFFkJp/bER03WJ5rq77pw5pmRjoCIR98013gCqjQE1BkynEGgKsc2
        1apZgqloBNQ0I1IlHNUTjzKZT2iq/+pJKGjBz9jgDAS9crajptYTUKUjoXNsGINQVc5tql0DLCGhQgd76cX8v5P374PbpcAvJrXi+i0tDKc+95+P
        PLbwiTsyQY9spJewI4/ByRA8+dnL7efJCBwfbob3jjJNH0NJQBqJkoklT+Dj+WXI+LN8BZhJcZ7OMKcLIad4WZM9m8R/ppnS1kf6uVy1jekJKF5F
        eBN+Chk5OxXeGzDhUzEaTFlCpi2x/e9f00t9snc6hyMX2m6VBu6/cqbCdGOXVshIVTHffnzGu4MmZWKoP4irM/V3r1EzxYD1DCBUARoLIWU=
        """)

    /// `rollout()` with a 2 KiB window (`-19 --zstd=wlog=11`): thirteen blocks, sequence tables repeated and RLE-coded.
    static let rolloutSmallWindow = fixture("""
        KLUv/UQI8WZUDwCWGUsfUI0eM9Dxc1FZqmi2uSkACCqC1ER+RGs22slmZqKqAUEARAA/AAurt7YhP0YcGGZmhh+DSyQaXrYwLoUtdFSauGnXum/Z
        Jo3u7cu2p8nv2gYzB5hZghkJZrhhDA47y3aS7r1l/KUEzr1lg1y2nx3pCIrRsv1Kn6d3bSFQYH6Clq3UkMqX9E/62qzUN4BKZTkwMDSB2pEWpdpO
        vUpRb9B1jSQN6RNAKq0EywJs1/5079HdSbT2pHDZU9NTtFUoy9Z/tqSg6nYtv7ZrX0ukm5Lk3r9JPbI/tvZJJ++6QNz9Atu96yTpYtmubShL0zhN
        4ziMKDhsKwpnrNq7k3ZVVoNmnNRd112EBjt6zNyw9Uk1yT2lz4xUQ+g/Kiu9paNfJK3PwssCu3blU7GsOQJLIFCEDBUhPcPEjzR+uATPN53YiEQx
        wQ/nzE0sIZFU9o4DosHnJ4V3ucD9A78ganQAhQHc527QnFIBOBga1+sWrWfMUIEg48Dv4jx7/6PBR7jo+44r8TGCDnDgRAABeffjWXOpRZa5w8yF
        KS82EITIJbIdTdtAfXTWIgONPRNQkAL+i0Cj4HiNAoE30Ab+PrHnhPbGC9+w1bYpnwP/dJAT75I5VMTgoy2uSyhb32tdb1gq/W5ZQ61bgZkHdAIA
        sgEECNClA6DstIDHc/LBta6KAh+gcPgBsHOTDv0RRWbyaIXp75hpSqmi0DmJdEPwhN2klPx1yo+leaZHV5h+h5lSGirK/E7YKp+2vAkIBAIAssED
        BuBtmbLwIr/9I6/rq04VHuDQ3Q1KQWfUJh2bpBQq6vnGxG5SlvyVUuk809F10w6bUhoqau5OhCZNCZz0DBwCAKLBAwfgGQ4yDSAUJVWpux6OCB/g
        0NcYA0HUsUlKp6Keb0nIpCz1S0qleaaj659+h51SGipqfkuEJk2JH9P9KGcwLQ80AgDyAQYL4K0GMHgznOyAEAEQEGZmZLZt9jJXrQsf8HhQuilq
        7k6EJk2Jj+lazjM5Wme6Y9OUUkWZ3ZDYTUrJX1Nammc6mjlX3AIA0oEECPA5XwPp5cQY4/Puu7+75NICH+AwJyeiBx+Kl4g2PKRFKZKqKOR0EHkC
        FGfjtJ8okjohJwA4zJRKkWoiFOHluARnCo+vwd1i0pHyKS3l8+bE0RqTnZ6uBUQCAEJCBgvgLQYA6id35t2AcXAi01uvu+9qOuM4GgEg4OAPnli6
        fVKUtmkwzTQ52ul4k5RCRfVEtNBJKdXEBJjMNB3daXxTSuCMArwBAJKBAwfQpQMyXdEt3daOk5khHNAAOillE2Ga0XR0p/FNKa2K6ono0Ekp1SZg
        MtN0dKfxTSlVolD0AQDigQQI8DnHKpOV3ANrLa3P6+67Yhcf0AA9kTTTdHSn8U0pVRXlFWnhSVPCpsE00+Rop+NNUgoV1RORtuc8AewBAPKBBAjw
        Oecuk5UdBFpL6+Hr7ruuWR7QAIwe7XS8aUqlonoi0vaTUrJNwGSm6ehO45tSqirKK9LCk6akjAFkAgBiggUI4G1gKkPIBrs4wDnnnUMe8hweUuTW
        H6BgqA/w2Q2AHtk0paioPPdJNia9kgamg+mMpoq8YQJwvglKd4o6E6eHT5rSbAKmswtpDAIAAgIFCNA9qJQsAw4C2/y+tNZrEqWclREf0ADOlFZR
        vCJa6KQo0aZgMqfp0Z2Ob5rSVBSvmB4+6ZRQEzA9n4kjiwkNAgDiAQUJ8DlvlpVSygoCWbLkc07Wgw+M0R/QAA2qR0QLnRQlbTpMZzQ9utPxTVNa
        RfWI0uwnTWk2BZM5TY/udMyzBxoLIWU=
        """)

    /// `rollout()` with a 4 KiB window (`-3 --zstd=wlog=12`): literals that reuse the previous block's Huffman tree.
    static let rolloutTreeless = fixture("""
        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
        hR4TBY02O6lQupiCJvCOJnYkO93IeAoBGgshZQ==
        """)

    /// `text(lines: 30, seed: 3)` with no content size and no checksum (`--no-content-size --no-check`), as Codex writes none.
    static let small = fixture("""
        KLUv/QAItQkA4kYXGnC3Oj2gLWa06N22FpmiqqKYJEm0wrzqbsEBKqFjClsqHVPYUgkdU9hSaflwG2cjFXSRaD+ncnkgNZ7JEHI0xOGrCHfRO/l4
        exe0bzwgE9erBH07YB9yo7TrPnhDb6jB6qRQ2Ng7sCIJyso2EmBAQAQkooEhjJGSICg6KFFBTAvXhURIL6T+1UDDgqjed/tgg1fCHFt++1rueoPJ
        OuP3OMU9dQkJwlE57Xcwhgk27L3rlwXqZxPJxQaNNMnzmFuVpv7rVTqDVsh9Asfk/uxQdmf4u1pKMCxOmvmQxknLLkFUctt7+hN+fuTpCJ3ZrIw4
        tFc9f8zOyZEA1Ee5lq3QIibTQFxhVr99W13Wt40aPxJeH492/AdUYN7M3PhqrSx/fQDsGGbSwz7gwSaAQfLe/yI3VQ==
        """)

    /// `noise()`: a raw block.
    static let noise = fixture("""
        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
        lQ4=
        """)

    /// 300,000 zero bytes: RLE blocks.
    static let zeros = fixture("""
        KLUv/aTgkwQAVAAAEAAAAQD7/znAAgIAEAADnwQALSjeJg==
        """)
}

// MARK: - The decoder

@Suite struct ZstdDecoderTests {
    private func failure(_ body: () throws -> Data) -> Zstd.Failure? {
        do { _ = try body(); return nil } catch let failure as Zstd.Failure { return failure } catch { return nil }
    }

    @Test func eachFixtureDecodesToTheBytesItWasMadeFrom() throws {
        let rollout = ZstdFixtureContent.rollout()
        #expect(try Zstd.decompress(ZstdFixtures.rollout) == rollout)
        #expect(try Zstd.decompress(ZstdFixtures.rolloutSmallWindow) == rollout)
        #expect(try Zstd.decompress(ZstdFixtures.rolloutTreeless) == rollout)
        #expect(try Zstd.decompress(ZstdFixtures.small) == ZstdFixtureContent.text(lines: 30, seed: 3))
        #expect(try Zstd.decompress(ZstdFixtures.noise) == ZstdFixtureContent.noise())
        #expect(try Zstd.decompress(ZstdFixtures.zeros) == Data(count: 300_000))
    }

    /// Handed over a byte at a time, as a slow read might deliver it, every boundary inside a header and a block is crossed.
    @Test func theContentDoesNotDependOnHowTheFileArrives() throws {
        for (compressed, expected) in [(ZstdFixtures.rolloutSmallWindow, ZstdFixtureContent.rollout()), (ZstdFixtures.zeros, Data(count: 300_000))] {
            for size in [1, 7, 4_096] {
                var at = 0
                let stream = Zstd.Stream(input: Zstd.Input(refill: {
                    guard at < compressed.count else { return nil }
                    let n = min(size, compressed.count - at)
                    defer { at += n }
                    return compressed.subdata(in: at..<(at + n))
                }))
                var out = Data()
                while let piece = try stream.next() { out.append(piece) }
                #expect(out == expected, "\(compressed.count) bytes in pieces of \(size)")
                #expect(stream.consumed == UInt64(compressed.count))
            }
        }
    }

    @Test func framesFollowOneAnotherAndSkippableFramesAreSkipped() throws {
        // A skippable frame: its magic, a length of 3, and three bytes that are no one's content.
        let skippable = Data([0x5A, 0x2A, 0x4D, 0x18, 0x03, 0x00, 0x00, 0x00, 0x01, 0x02, 0x03])
        let joined = skippable + ZstdFixtures.small + ZstdFixtures.noise + skippable
        #expect(try Zstd.decompress(joined) == ZstdFixtureContent.text(lines: 30, seed: 3) + ZstdFixtureContent.noise())
        #expect(try Zstd.decompress(Data()) == Data())
    }

    @Test func aDamagedFrameIsAnErrorNotContent() {
        var flipped = ZstdFixtures.rollout
        flipped[flipped.count - 1] ^= 0x01    // the content checksum's last byte
        guard case .corrupt? = failure({ try Zstd.decompress(flipped) }) else { Issue.record("a wrong checksum was accepted"); return }
        for cut in [3, 10, ZstdFixtures.rollout.count / 2, ZstdFixtures.rollout.count - 1] {
            #expect(failure { try Zstd.decompress(ZstdFixtures.rollout.prefix(cut)) } == .truncated, "cut at \(cut)")
        }
        guard case .corrupt? = failure({ try Zstd.decompress(ZstdFixtures.small + Data("trailing".utf8)) }) else {
            Issue.record("bytes after the last frame were ignored"); return
        }
        guard case .corrupt? = failure({ try Zstd.decompress(Data("{\"type\":\"session_meta\"}\n".utf8)) }) else {
            Issue.record("plain JSON was decoded"); return
        }
    }

    /// Conforming frames the decoder does not read are refused as such, not as damage.
    @Test func aDictionaryOrAWindowOver128MiBIsUnsupported() {
        // A descriptor naming a one-byte dictionary id, a 2 MiB window, then dictionary 7.
        guard case .unsupported? = failure({ try Zstd.decompress(Data([0x28, 0xB5, 0x2F, 0xFD, 0x01, 0x58, 0x07])) }) else {
            Issue.record("a frame that needs a dictionary was not refused"); return
        }
        // A 2 GiB window: exponent 21 over the 2^10 base.
        guard case .unsupported? = failure({ try Zstd.decompress(Data([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0xA8])) }) else {
            Issue.record("a 2 GiB window was not refused"); return
        }
    }
}

// MARK: - Every reader of a rollout, on a compressed one

/// A box the read-progress callback can write into.
private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: UInt64 = 0
    var value: UInt64 {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

@Suite(.sandboxedWrites)
struct CompressedRolloutReadingTests {
    /// One rollout twice: as Codex wrote it, and as Codex compressed it.
    private func pair(_ purpose: String) throws -> (plain: URL, compressed: URL) {
        let dir = TestSandbox.tempDirectory(purpose)
        let plain = dir.appending(path: "rollout-a.jsonl"), compressed = dir.appending(path: "rollout-b.jsonl.zst")
        try ZstdFixtureContent.rollout().write(to: plain)
        try ZstdFixtures.rollout.write(to: compressed)
        return (plain, compressed)
    }

    private func lines(_ url: URL) -> [Data] {
        var out: [Data] = []
        JSONL.forEachLine(at: url) { out.append(Data($0)); return true }
        return out
    }

    @Test func theLineReadersReadTheContent() throws {
        let (plain, compressed) = try pair("zst-lines")
        #expect(JSONL.forEachLine(at: compressed) { _ in true })
        #expect(lines(plain).count == 1 + 24 * 6)
        #expect(lines(compressed) == lines(plain))
        #expect(JSONL.firstLine(of: compressed) == JSONL.firstLine(of: plain))
        #expect(JSONL.firstLine(of: compressed, maxBytes: 40) == JSONL.firstLine(of: plain, maxBytes: 40))
        for bytes in [1, 100, 4_096, 26_608, 26_609, 1 << 20] {
            #expect(JSONL.tail(of: compressed, bytes: bytes) == JSONL.tail(of: plain, bytes: bytes), "a \(bytes)-byte tail")
        }
        var bounded: [Data] = []
        let progress = ProgressBox()
        let control = JSONL.ReadControl(length: UInt64(FS.fileSize(compressed)), progress: { progress.value = $0 })
        #expect(JSONL.boundedLines(at: compressed, control: control) { bounded.append(Data($0)); return true } == .complete)
        #expect(bounded == lines(plain))
        // Progress is in the file's own bytes, the size the read's length was taken from.
        #expect(progress.value == UInt64(FS.fileSize(compressed)))
    }

    @Test func theContentSizeIsTheOneTheFrameHeaderDeclares() throws {
        let dir = TestSandbox.tempDirectory("zst-size")
        let sized = dir.appending(path: "rollout-d.jsonl.zst"), unsized = dir.appending(path: "rollout-e.jsonl.zst")
        try ZstdFixtures.rollout.write(to: sized)
        try ZstdFixtures.small.write(to: unsized)
        #expect(Zstd.contentSize(of: sized) == UInt64(ZstdFixtureContent.rollout().count))
        #expect(Zstd.contentSize(of: unsized) == nil, "a frame written with --no-content-size declares none")
        let plain = dir.appending(path: "rollout-f.jsonl")
        try ZstdFixtureContent.rollout().write(to: plain)
        #expect(Zstd.contentSize(of: plain) == nil)
    }

    /// A compressed rollout cut short is a read that failed, not a shorter rollout.
    @Test func aDamagedCompressedRolloutIsAFailedRead() throws {
        let url = TestSandbox.tempDirectory("zst-damaged").appending(path: "rollout-c.jsonl.zst")
        try ZstdFixtures.rollout.prefix(ZstdFixtures.rollout.count / 2).write(to: url)
        #expect(!JSONL.forEachLine(at: url) { _ in true })
        #expect(JSONL.tail(of: url, bytes: 1_024) == nil)
        #expect(JSONL.boundedLines(at: url, control: JSONL.ReadControl(length: UInt64(FS.fileSize(url)))) { _ in true } == .readFailed)
        #expect(RecapReader.readBackward(at: url, byteLimit: 4_096) { _ in true } == .readFailed)
    }

    /// The walk a handoff note takes from the end of a transcript.
    @Test func theBackwardWalkReadsTheSameLinesInTheSameOrder() throws {
        let (plain, compressed) = try pair("zst-backward")
        for limit in [500, 5_000, 26_609, .max] {
            var a: [Data] = [], b: [Data] = []
            let fromPlain = RecapReader.readBackward(at: plain, byteLimit: limit) { a.append(Data($0)); return true }
            let fromCompressed = RecapReader.readBackward(at: compressed, byteLimit: limit) { b.append(Data($0)); return true }
            #expect(fromCompressed == fromPlain, "limit \(limit)")
            #expect(b == a, "limit \(limit)")
        }
        var seen = 0
        #expect(RecapReader.readBackward(at: compressed) { _ in seen += 1; return seen < 3 } == .stopped)
        #expect(seen == 3)
    }

    @Test func searchFindsWhatACompressedRolloutSays() throws {
        let (plain, compressed) = try pair("zst-search")
        let query = try #require(TranscriptSearch.Query("Answered turn 7"))
        let fromPlain = TranscriptSearch.search(path: plain.path, agent: .codex, query: query)
        let fromCompressed = TranscriptSearch.search(path: compressed.path, agent: .codex, query: query)
        guard case .searched(let a) = fromPlain, case .searched(let b) = fromCompressed else {
            Issue.record("\(fromPlain) / \(fromCompressed)"); return
        }
        #expect(a.total > 0)
        #expect(b.passages == a.passages && b.total == a.total)
        // In the file's own bytes, as the index measures the file.
        #expect(a.bytesRead == FS.fileSize(plain))
        #expect(b.bytesRead == FS.fileSize(compressed))
        #expect(TranscriptSearch.codexHasUserEvents(at: compressed, limit: 1 << 20))
    }
}

// MARK: - Codex threads whose rollouts Codex compressed

@Suite(.sandboxedWrites)
struct CompressedCodexThreadTests {
    private static let start = Date(timeIntervalSince1970: 1_791_536_400)

    private func exec(_ db: URL, _ sql: String) {
        var handle: OpaquePointer?
        #expect(sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
    }

    /// A row as Codex leaves it after compressing the rollout: still naming the `.jsonl`.
    private func row(_ id: String, rollout: URL, in home: URL, updated: Date = Date().addingTimeInterval(-3_600)) {
        exec(home.appending(path: "state_5.sqlite"), """
            CREATE TABLE IF NOT EXISTS threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
              updated_at INTEGER NOT NULL, source TEXT NOT NULL, cwd TEXT NOT NULL, title TEXT NOT NULL,
              tokens_used INTEGER NOT NULL DEFAULT 0, model TEXT, cli_version TEXT NOT NULL DEFAULT '', thread_source TEXT);
            INSERT INTO threads (id, rollout_path, created_at, updated_at, source, cwd, title, tokens_used, model, cli_version, thread_source)
              VALUES ('\(id)', '\(rollout.path)', \(Int(Self.start.timeIntervalSince1970)), \(Int(updated.timeIntervalSince1970)), 'cli',
                      '/work/codex', 'Thread \(id)', 26400, 'gpt-5.5', '0.163.0', 'user');
            """)
    }

    private func rolloutName(_ id: String) -> String { "rollout-2026-10-09T09-00-00-\(id).jsonl" }

    @Test func aThreadIsReadFromTheRolloutCodexCompressed() throws {
        let home = TestSandbox.tempDirectory("zst-codex")
        let day = home.appending(path: "sessions/2026/10/09")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appending(path: "archived_sessions"), withIntermediateDirectories: true)
        let ids = (plain: "0199a6f0-0000-7000-8000-000000000001", compressed: "0199a6f0-0000-7000-8000-000000000002",
                   archived: "0199a6f0-0000-7000-8000-000000000003", gone: "0199a6f0-0000-7000-8000-000000000004")
        let plain = day.appending(path: rolloutName(ids.plain))
        try ZstdFixtureContent.rollout().write(to: plain)
        row(ids.plain, rollout: plain, in: home)
        let compressed = day.appending(path: rolloutName(ids.compressed))
        try ZstdFixtures.rollout.write(to: URL(fileURLWithPath: compressed.path + ".zst"))
        row(ids.compressed, rollout: compressed, in: home)
        // Archived, then compressed: the row still names the file under `sessions/`.
        let archived = day.appending(path: rolloutName(ids.archived))
        try ZstdFixtures.rolloutTreeless.write(to: home.appending(path: "archived_sessions/\(rolloutName(ids.archived)).zst"))
        row(ids.archived, rollout: archived, in: home)
        let gone = day.appending(path: rolloutName(ids.gone))
        row(ids.gone, rollout: gone, in: home)

        let threads = Dictionary(uniqueKeysWithValues: CodexSessions.threads(cutoff: Date().addingTimeInterval(-30 * 86_400), home: home).threads.map { ($0.id, $0) })
        #expect(threads[ids.compressed]?.rolloutPath == compressed.path + ".zst")
        #expect(threads[ids.archived]?.rolloutPath == home.appending(path: "archived_sessions/\(rolloutName(ids.archived)).zst").path)
        #expect(threads[ids.gone]?.rolloutPath == gone.path, "a rollout that is gone stays missing")

        let plainThread = try #require(threads[ids.plain])
        let reference = try #require(CodexSessions.indexed(plainThread).record)
        #expect(reference.usage.input > 0 && reference.usageAvailability == .complete && reference.transcriptFullyParsed)
        for id in [ids.compressed, ids.archived] {
            let thread = try #require(threads[id])
            let built = CodexSessions.indexed(thread)
            #expect(!built.readFailed)
            let record = try #require(built.record)
            #expect(record.usage == reference.usage)
            #expect(record.usageAvailability == .complete)
            #expect(record.transcriptFullyParsed)
            #expect(record.toolCalls == reference.toolCalls && record.turns == reference.turns && record.userMessages == reference.userMessages)
            #expect(record.firstPrompt == reference.firstPrompt)
            #expect(record.transcriptBytes == FS.fileSize(URL(fileURLWithPath: thread.rolloutPath)), "the size on disk")
            // Read from its tail, as a thread past 14 days is: the same counter, at the end of what it decodes to.
            let tail = try #require(CodexSessions.indexed(thread, readInFull: false).record)
            #expect(tail.usage == reference.usage && !tail.transcriptFullyParsed)
        }
        // The size that decides how a rollout is read is what it holds, not what it takes on disk.
        #expect(CodexSessions.contentBytes(URL(fileURLWithPath: compressed.path + ".zst")) == Int64(ZstdFixtureContent.rollout().count))
        #expect(CodexSessions.contentBytes(plain) == FS.fileSize(plain))
    }

    /// With no state database, the walk of `sessions/` finds compressed rollouts too, and a thread both forms of which
    /// are there is the plain one Codex writes to.
    @Test func theFolderWalkFindsCompressedRollouts() throws {
        let home = TestSandbox.tempDirectory("zst-walk")
        let day = home.appending(path: "sessions/2026/10/09")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let only = "0199a6f0-0000-7000-8000-000000000011", both = "0199a6f0-0000-7000-8000-000000000012"
        try ZstdFixtures.rollout.write(to: day.appending(path: rolloutName(only) + ".zst"))
        try ZstdFixtures.rollout.write(to: day.appending(path: rolloutName(both) + ".zst"))
        try ZstdFixtureContent.rollout().write(to: day.appending(path: rolloutName(both)))
        let threads = CodexSessions.threads(cutoff: Date().addingTimeInterval(-30 * 86_400), home: home).threads
        // By name: the walk reports the folder as the enumerator spells it (`/private/var/…`).
        func file(_ id: String) -> String? { threads.first { $0.id == id }.map { URL(fileURLWithPath: $0.rolloutPath).lastPathComponent } }
        #expect(threads.count == 2)
        #expect(file(only) == rolloutName(only) + ".zst")
        #expect(file(both) == rolloutName(both))
    }

    /// A compressed rollout has no tail to read without decoding all of it, so the audit charges it the whole file.
    @Test func theAuditChargesACompressedRolloutItsWholeFile() {
        #expect(SessionAudit.codexCost(5_000_000, tailOnly: true, path: "/x/rollout-a.jsonl") == Int64(CodexSessions.tailBytes))
        #expect(SessionAudit.codexCost(5_000_000, tailOnly: true, path: "/x/rollout-a.jsonl.zst") == 5_000_000)
        #expect(SessionAudit.codexCost(5_000_000, tailOnly: false, path: "/x/rollout-a.jsonl") == 5_000_000)
    }
}
