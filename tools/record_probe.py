#!/usr/bin/env python3
"""Count what Claude Code and Codex recorded about why a turn stopped, what was asked and what ran — as Herdway counts it.

Read-only. Prints counts only: no prompt, command, path, error sentence, recap or rule prefix ever leaves this script,
so its output can be pasted into a delivery record or a problem report. The numbers in docs/RECORD_PLAN.md §2.2 came
from this script's first version, which matched regular expressions over record text. This version (2026-10-09) is a
port of the app's own readers for the record plan (T89–T95), so the delivery record can restate its numbers and the
app's corpus harness can be held to them, count for count.

    python3 -I tools/record_probe.py            # Claude Code: last 60 days, Codex: last 30 days
    python3 -I tools/record_probe.py --days 30  # both windows 30 days
    python3 -I tools/record_probe.py --json     # the same counts as one JSON object
    python3 -I tools/record_probe.py --home /path/to/synthetic/home

What it reads, listed as the app lists it:
  - Claude Code: <home>/.claude/projects/<project>/*.jsonl, and each session's spawned runs,
    <project>/<session>/subagents/agent-*.jsonl and .../subagents/workflows/<run>/agent-*.jsonl, modified inside the
    window (ClaudeTranscripts.transcriptFiles and childTranscriptFiles), plus a run's <file>.meta.json sidecar.
  - Codex: <home>/.codex/sessions/**/*.jsonl and archived_sessions/*.jsonl, modified inside the window. The app lists
    threads from Codex's state_5.sqlite by its `updated_at` column; this script never opens that database and uses each
    rollout's modification time instead — for the window and for the app's read-in-full rule (under 60 MB and updated
    in the last 14 days, CodexSessions.readsInFull). The app keeps endings, commands and compactions only for a rollout
    it read in full, so Codex is counted twice: every rollout in the window, and the read-in-full subset the app counts.
  - CLAUDE_CONFIG_DIR and CODEX_HOME are honoured as the app honours them, unless --home is given.

What it mirrors (Herdway/Core, release/1.1 working tree of 2026-10-09):
  - Doctor/CommandReview.swift: the shell lexer (`CommandReview.parse`) and the review (kinds, places, wrappers, pipelines,
    `find -exec`, `sh -c`, `eval`, `source`, `cd` tracking), `CodexCommands.command`, `executed(line:)`, `named`.
  - Sessions/PermissionTally.swift: `PermissionSource`, the denial sentences, `PromptPrefix.rules`.
  - Sessions/TurnEnding.swift: the Claude Code catalogue in its order, `claudeAPIError`, interruptions, continue-at-reset,
    Codex `task_complete` and `turn_aborted`, `kind(code:)`, both reset parsers.
  - Sessions/RecordedOutcomes.swift and the call sites in Sessions/SessionIndexer.swift (`parseWithReadStatus`,
    `CodexSessions.indexed`): which records are skipped — a `/branch` copy, a fork's copied prefix, the
    `fork-context-ref` copy, a spawned Codex child's replayed prefix, a user fork's copied prefix — and how each count
    is kept, including the 50-note cap per session (counts go on past it).
  - Where Python and Swift differ, Swift's rules are kept: the first of a repeated JSON key wins; a line with a lone
    surrogate or nesting over 64 deep is unreadable; strings compare by canonical equivalence and by whole Characters
    (`==`, `hasPrefix`, `contains`, `count`); and the regular expressions run as Foundation's search runs them on
    Swift 6.4 — over whole Characters, `$` only at the very end (see `_rx_word`). Two approximations remain: grapheme
    clusters and Unicode's Alphabetic property come from Python's `unicodedata` tables, not from ICU's.
  - Counts are per Herdway session record — one per transcript, spawned run or rollout, with the app's record id — and a
    limit event is one window's reset, clustered within five minutes as `LimitEvent.build` clusters it, across all of them.
  - Checked on 2026-10-09 against a build of the app's own readers, on a copy of this Mac's corpus frozen with its
    modification times: every record (1,535) agreed field for field, as did 169,342 distinct commands, 180,000 generated
    ones and some 4,500 generated records (docs/RECORD_DELIVERY.md, "How it was checked").
  - Changed with the app on 2026-10-10 (bug hunt): an API error its turn carried on past is no ending and a retry that
    fails again is one; Codex's same-day reset ("try again at 9:41 AM.") is read; an armed continue-at-reset with no limit
    record is a limit ending, joined to the named window whose reset it shares; a prefix stops at a word that assigns,
    a declaration keeps its bare name and a key-like word leaves no prefix; `find -exec` is held to the depth limit, a
    folder to 64 moves and 1,024 bytes; a project that is the home folder or above it places nothing "inside the
    project"; `command -v` runs nothing. Held to the fixed readers on 70,432 commands and this Mac's 808 transcripts.

What it never does: write anything, run an agent, open a database, or print a record's contents.
"""
import argparse
import collections
import json
import math
import os
import re
import sys
import time
import unicodedata
from datetime import datetime, timedelta, timezone

try:
    import zoneinfo
except ImportError:  # Python before 3.9: reset texts are read in this Mac's zone
    zoneinfo = None

C = collections.Counter


# ─── Swift's String semantics ─────────────────────────────────────────────────────────────────────────────────────────
#
# The lexer walks Unicode scalars, which are Python's code points. The review compares Swift Strings: `==` and a Set's
# `contains` are canonical equivalence, `hasPrefix` is byte-wise when both sides are ASCII and Character-wise otherwise,
# and `count`, `dropFirst` and `split` work on extended grapheme clusters. Commands are almost all ASCII, which takes
# the fast path everywhere; the rest is segmented here.

_CR, _LF, _CTRL, _EXT, _ZWJ, _RI, _PRE, _SPM, _HL, _HV, _HT, _HLV, _HLVT, _OTHER = range(14)
_PREPEND = frozenset([0x0600, 0x0601, 0x0602, 0x0603, 0x0604, 0x0605, 0x06DD, 0x070F, 0x0890, 0x0891, 0x08E2, 0x0D4E,
                      0x110BD, 0x110CD, 0x111C2, 0x111C3, 0x1193F, 0x11941, 0x11A3A, 0x11A84, 0x11A85, 0x11A86, 0x11A87,
                      0x11A88, 0x11A89, 0x11D46])
_GCB_CACHE = {}


def _gcb(ch):
    v = _GCB_CACHE.get(ch)
    if v is not None:
        return v
    cp = ord(ch)
    if cp == 0x0D:
        v = _CR
    elif cp == 0x0A:
        v = _LF
    elif cp == 0x200D:
        v = _ZWJ
    elif 0x1F1E6 <= cp <= 0x1F1FF:
        v = _RI
    elif 0x1100 <= cp <= 0x115F or 0xA960 <= cp <= 0xA97C:
        v = _HL
    elif 0x1160 <= cp <= 0x11A7 or 0xD7B0 <= cp <= 0xD7C6:
        v = _HV
    elif 0x11A8 <= cp <= 0x11FF or 0xD7CB <= cp <= 0xD7FB:
        v = _HT
    elif 0xAC00 <= cp <= 0xD7A3:
        v = _HLV if (cp - 0xAC00) % 28 == 0 else _HLVT
    elif cp in _PREPEND:
        v = _PRE
    else:
        cat = unicodedata.category(ch)
        if cat in ("Mn", "Me") or cp == 0x200C or 0xFF9E <= cp <= 0xFF9F or 0x1F3FB <= cp <= 0x1F3FF or 0xE0020 <= cp <= 0xE007F:
            v = _EXT
        elif cat in ("Cc", "Zl", "Zp", "Cf", "Cs"):
            v = _CTRL
        elif cat == "Mc" or cp in (0x0E33, 0x0EB3):
            v = _SPM
        else:
            v = _OTHER
    _GCB_CACHE[ch] = v
    return v


def _ext_pict(cp):
    return (0x1F000 <= cp <= 0x1FAFF or 0x2600 <= cp <= 0x27BF or 0x2300 <= cp <= 0x23FF or 0x2B00 <= cp <= 0x2BFF
            or 0x1FC00 <= cp <= 0x1FFFD or cp in (0xA9, 0xAE, 0x203C, 0x2049, 0x2122, 0x2139, 0x2194, 0x2195, 0x2196,
                                                 0x2197, 0x2198, 0x2199, 0x21A9, 0x21AA, 0x3030, 0x303D, 0x3297, 0x3299))


def _segment(s, limit=None):
    """Extended grapheme clusters (UAX #29, without the Indic conjunct rule), at most `limit` of them."""
    out = []
    n = len(s)
    if n == 0:
        return out
    start = 0
    prev = _gcb(s[0])
    ri_run = 1 if prev == _RI else 0
    ep_ext = _ext_pict(ord(s[0]))
    ep_zwj = False
    for i in range(1, n):
        ch = s[i]
        cur = _gcb(ch)
        cp = ord(ch)
        if prev == _CR and cur == _LF:
            brk = False
        elif prev in (_CTRL, _CR, _LF) or cur in (_CTRL, _CR, _LF):
            brk = True
        elif prev == _HL and cur in (_HL, _HV, _HLV, _HLVT):
            brk = False
        elif prev in (_HLV, _HV) and cur in (_HV, _HT):
            brk = False
        elif prev in (_HLVT, _HT) and cur == _HT:
            brk = False
        elif cur in (_EXT, _ZWJ, _SPM) or prev == _PRE:
            brk = False
        elif prev == _ZWJ and ep_zwj and _ext_pict(cp):
            brk = False
        elif prev == _RI and cur == _RI and ri_run % 2 == 1:
            brk = False
        else:
            brk = True
        if brk:
            out.append(s[start:i])
            start = i
            if limit is not None and len(out) >= limit:
                return out
        ri_run = (ri_run + 1 if prev == _RI else 1) if cur == _RI else 0
        if _ext_pict(cp):
            ep_ext, ep_zwj = True, False
        elif cur == _EXT and ep_ext:
            ep_zwj = False
        elif cur == _ZWJ and ep_ext:
            ep_ext, ep_zwj = False, True
        else:
            ep_ext = ep_zwj = False
        prev = cur
    out.append(s[start:])
    return out if limit is None else out[:limit]


def graphemes(s):
    if s.isascii() and "\r\n" not in s:
        return list(s)
    return _segment(s)


def glen(s):
    """Swift's `String.count`."""
    if s.isascii():
        return len(s) - s.count("\r\n")
    return len(_segment(s))


def gprefix(s, k):
    """Swift's `String.prefix(k)`."""
    if s.isascii() and "\r\n" not in s:
        return s[:k]
    return "".join(_segment(s, k))


def gdrop(s, k=1):
    """Swift's `String.dropFirst(k)`."""
    if s.isascii() and "\r\n" not in s[:k + 1]:
        return s[k:]
    return "".join(graphemes(s)[k:])


def gdrop_last(s):
    if s.isascii() and not s.endswith("\r\n"):
        return s[:-1]
    return "".join(graphemes(s)[:-1])


def canon(s):
    """The form a Swift String hashes and compares by: canonical equivalence."""
    return s if s.isascii() else unicodedata.normalize("NFC", s)


def seq(a, b):
    """Swift's `==` on two Strings."""
    if a is None or b is None:
        return a is b
    if a == b:
        return True
    if a.isascii() and b.isascii():
        return False
    return unicodedata.normalize("NFC", a) == unicodedata.normalize("NFC", b)


def is_(a, lit):
    """An optional String against an ASCII literal, as Swift's `==` compares them."""
    return a is not None and (a == lit or (not a.isascii() and unicodedata.normalize("NFC", a) == lit))


_PLAIN_NEEDLES = {}


def _plain(p):
    """An ASCII needle with no CR, LF or the three characters other scalars are canonically equal to (K, ;, `): a code
    point match of it is a Character match exactly when its ends fall on Character boundaries."""
    v = _PLAIN_NEEDLES.get(p)
    if v is None:
        v = p.isascii() and not any(c in p for c in "\r\nK;`")
        if len(_PLAIN_NEEDLES) < 4096:
            _PLAIN_NEEDLES[p] = v
    return v


def _joins_previous(ch):
    return _gcb(ch) in (_EXT, _ZWJ, _SPM)


def has_prefix(s, p):
    """Swift's `hasPrefix`: bytes when both are ASCII, Characters (canonically) otherwise."""
    if s.isascii() and p.isascii():
        return s.startswith(p)
    if not p:
        return True
    if _plain(p):
        return s.startswith(p) and (len(s) == len(p) or not _joins_previous(s[len(p)]))
    gs, gp = graphemes(s), graphemes(p)
    return len(gp) <= len(gs) and all(seq(gs[k], gp[k]) for k in range(len(gp)))


def has_suffix(s, p):
    if s.isascii() and p.isascii():
        return s.endswith(p)
    if not p:
        return True
    if _plain(p):
        k = len(s) - len(p)
        return s.endswith(p) and (k == 0 or _gcb(s[k - 1]) != _PRE)
    gs, gp = graphemes(s), graphemes(p)
    return len(gp) <= len(gs) and all(seq(gs[len(gs) - len(gp) + k], gp[k]) for k in range(len(gp)))


def gfind(hay, needle):
    """Where Swift's `contains`/`range(of:)` finds `needle`, in code points, or -1: whole Characters only, compared
    canonically. Measured on Swift 6.4: `"a/\\u{301}b".contains("/")` is false, and so is Foundation's `range(of:)`."""
    if not needle:
        return 0
    if _plain(needle):
        k = hay.find(needle)
        if hay.isascii():
            return k
        n, m = len(hay), len(needle)
        while k >= 0:
            if (k == 0 or _gcb(hay[k - 1]) != _PRE) and (k + m == n or not _joins_previous(hay[k + m])):
                return k
            k = hay.find(needle, k + 1)
        return -1
    gs = graphemes(hay)
    gn = [canon(g) for g in graphemes(needle)]
    cs = [canon(g) for g in gs]
    m = len(gn)
    offset = 0
    for i in range(len(cs) - m + 1):
        if cs[i:i + m] == gn:
            return offset
        offset += len(gs[i])
    return -1


def contains(hay, needle):
    return gfind(hay, needle) >= 0


def gsplit(s, sep):
    """Swift's `split(separator:)` on a Character, empty parts omitted."""
    if s.isascii():
        return [x for x in s.split(sep) if x]
    out, cur = [], []
    for g in graphemes(s):
        if seq(g, sep):
            if cur:
                out.append("".join(cur))
            cur = []
        else:
            cur.append(g)
    if cur:
        out.append("".join(cur))
    return out


_OTHER_ALPHABETIC = [(0x0345, 0x0345), (0x05B0, 0x05BD), (0x05BF, 0x05BF), (0x05C1, 0x05C2), (0x05C4, 0x05C5), (0x05C7, 0x05C7),
                     (0x0610, 0x061A), (0x064B, 0x0657), (0x0659, 0x065F), (0x0670, 0x0670), (0x06D6, 0x06DC), (0x06E1, 0x06E4),
                     (0x06E7, 0x06E8), (0x06ED, 0x06ED), (0x0711, 0x0711), (0x0730, 0x073F), (0x0E31, 0x0E31), (0x0E34, 0x0E3A),
                     (0x0E4D, 0x0E4D), (0x0EB1, 0x0EB1), (0x0EB4, 0x0EB9), (0x0EBB, 0x0EBC), (0x0ECD, 0x0ECD), (0x24B6, 0x24E9),
                     (0x1F130, 0x1F149), (0x1F150, 0x1F169), (0x1F170, 0x1F189)]
_ALPHA_CACHE = {}


def _alphabetic(ch):
    """Unicode's Alphabetic property from Python's tables: letters, letter numbers, and Other_Alphabetic's main ranges
    (U+0345, Hebrew and Arabic points, Thai and Lao vowels, circled letters, the dependent vowels and signs of the
    Brahmic scripts by name). `unicodedata` has no Other_Alphabetic; this is the one approximation left."""
    if ch.isascii():
        return ch.isalpha()
    v = _ALPHA_CACHE.get(ch)
    if v is None:
        cat = unicodedata.category(ch)
        cp = ord(ch)
        v = ch.isalpha() or cat == "Nl" or any(lo <= cp <= hi for lo, hi in _OTHER_ALPHABETIC) or (
            cat in ("Mn", "Mc") and any(w in unicodedata.name(ch, "") for w in (
                " VOWEL SIGN ", " SIGN ANUSVARA", " SIGN CANDRABINDU", " SIGN VISARGA", "SUBJOINED LETTER", " VOCALIC ")))
        _ALPHA_CACHE[ch] = v
    return v


def _char_letter_or_number(g):
    """Swift's `Character.isLetter || Character.isNumber`: the first scalar's properties."""
    return _alphabetic(g[0]) or g[0].isnumeric()


# Foundation's trims (scalar sets), and the White_Space property.
_WS_NL = "\t\n\x0b\x0c\r \x85\xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000"
_WS = "\t \xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u202f\u205f\u3000"
_WHITE_SPACE = frozenset(_WS_NL)


# Foundation's regular-expression search (`range(of:options: .regularExpression)`, swift-foundation) matches whole
# Characters and classifies a Character by its first scalar. Measured on Swift 6.4 / macOS 27, against
# NSRegularExpression on the same strings: `\d` is `Character.isNumber` (², ½ and 三 match), `\w` is isLetter, isNumber
# or "_", `\s` is the first scalar's White_Space, a class such as `[a-z]` takes only a one-scalar Character, `$` matches
# only at the very end, and ignoring case does not fold ſ into s. A match never splits a Character: "drop" after U+0600,
# a prepended mark, is not found.

def _rx_number(g):
    return g[0].isnumeric()


def _rx_word(g):
    return _alphabetic(g[0]) or g[0].isnumeric() or g == "_"


def _rx_space(g):
    return g[0] in _WHITE_SPACE


def greplace(s, old, new):
    """Foundation's `replacingOccurrences(of:with:)`: whole Characters only."""
    out, k = [], 0
    while True:
        j = gfind(s[k:], old)
        if j < 0:
            out.append(s[k:])
            return "".join(out)
        out.append(s[k:k + j])
        out.append(new)
        k += j + len(old)


def glast(s, ch):
    """Swift's `lastIndex(of:)` for a Character, in code points, or -1."""
    k = s.rfind(ch)
    while k >= 0:
        if (k + 1 == len(s) or not _joins_previous(s[k + 1])) and (k == 0 or _gcb(s[k - 1]) != _PRE):
            return k
        k = s.rfind(ch, 0, k)
    return -1


# ─── JSON, as JSONSerialization and Herdway's JSONL helpers read it ────────────────────────────────────────────────────

_FAIL = object()


def _no_constant(name):
    raise ValueError(name)


def _first_wins(pairs):
    d = dict(pairs)
    if len(d) != len(pairs):
        d = {}
        for k, v in pairs:
            if k not in d:
                d[k] = v
    return d


_DECODER = json.JSONDecoder(object_pairs_hook=_first_wins, parse_constant=_no_constant)
_SURROGATE_ESCAPE = re.compile(rb"\\u[dD][89a-fA-F]")
_SURROGATE = re.compile("[\ud800-\udfff]")
MAX_DEPTH = 64


def _loads(b):
    """JSONSerialization's answer for these bytes: strict UTF-8, no NaN or Infinity, the first of a repeated key."""
    try:
        return _DECODER.decode(b.decode("utf-8"))
    except (ValueError, RecursionError):
        return _FAIL


def _has_surrogate(v):
    stack = [v]
    while stack:
        x = stack.pop()
        if isinstance(x, str):
            if _SURROGATE.search(x):
                return True
        elif isinstance(x, dict):
            for k, y in x.items():
                if _SURROGATE.search(k):
                    return True
                stack.append(y)
        elif isinstance(x, list):
            stack.extend(x)
    return False


def _too_deep(v):
    """`JSONC.nestsTooDeep`: more than 64 brackets inside one another."""
    stack = [(v, 1)]
    while stack:
        x, d = stack.pop()
        if isinstance(x, dict):
            items = x.values()
        elif isinstance(x, list):
            items = x
        else:
            continue
        if d > MAX_DEPTH:
            return True
        for y in items:
            if isinstance(y, (dict, list)):
                stack.append((y, d + 1))
    return False


def _bracket_heavy(b):
    return b.count(b"{") + b.count(b"[") > MAX_DEPTH


def _valid(v, b):
    """Whether a parsed value is one JSONSerialization would have returned for the bytes it came from."""
    if v is _FAIL:
        return False
    if _SURROGATE_ESCAPE.search(b) and _has_surrogate(v):
        return False
    return not (_bracket_heavy(b) and _too_deep(v))


_RV_STRUCT = re.compile(rb'["{}\[\]:]')
_RV_IN_STRING = re.compile(rb'["\\]')
_RV_CONTAINER = re.compile(rb'["{}\[\]]')


def _string_end(data, j):
    """The index of the quote that closes a string whose body starts at `j`, or None."""
    while True:
        m = _RV_IN_STRING.search(data, j)
        if m is None:
            return None
        j = m.start()
        if data[j] == 0x5C:
            j += 2
            continue
        return j


def _value_range(data, n, v):
    b = data[v]
    if b == 0x7B or b == 0x5B:
        depth = 0
        i = v
        while i < n:
            m = _RV_CONTAINER.search(data, i)
            if m is None:
                return None
            i = m.start()
            c = data[i]
            if c == 0x22:
                e = _string_end(data, i + 1)
                if e is None:
                    return None
                i = e + 1
                continue
            if c == 0x7B or c == 0x5B:
                depth += 1
            else:
                depth -= 1
                if depth == 0:
                    return v, i + 1
            i += 1
        return None
    if b == 0x22:
        e = _string_end(data, v + 1)
        return None if e is None else (v, e + 1)
    i = v
    while i < n and data[i] not in b",}]":
        i += 1
    while i > v and data[i - 1] in b" \t\n\r":
        i -= 1
    return (v, i) if i > v else None


def raw_values(data, key, top_level_only=False, limit=1 << 60):
    """`JSONL.rawValues`: the raw bytes of `key`'s values in document order, string-aware, from the first `{`."""
    if limit <= 0 or not key or not data:
        return []
    n = len(data)
    i = data.find(b"{")
    if i < 0:
        return []
    i += 1
    depth = 0
    candidate = None
    out = []
    while i < n:
        m = _RV_STRUCT.search(data, i)
        if m is None:
            return out
        i = m.start()
        b = data[i]
        if b == 0x22:
            e = _string_end(data, i + 1)
            if e is None:
                return out
            candidate = (i + 1, e)
            i = e + 1
            continue
        if b == 0x7B or b == 0x5B:
            depth += 1
            candidate = None
            i += 1
            continue
        if b == 0x7D or b == 0x5D:
            if depth == 0:
                return out
            depth -= 1
            candidate = None
            i += 1
            continue
        k, candidate = candidate, None
        if k is not None and (not top_level_only or depth == 0) and data[k[0]:k[1]] == key:
            v = i + 1
            while v < n and data[v] in b" \t\n\r":
                v += 1
            r = _value_range(data, n, v) if v < n else None
            if r is not None:
                out.append(data[r[0]:r[1]])
                if len(out) >= limit:
                    return out
                i = r[1]
                continue
        i += 1
    return out


_UNSET = object()


class Line:
    """One non-empty transcript line, parsed at most once."""
    __slots__ = ("b", "_v")

    def __init__(self, b):
        self.b = b
        self._v = _UNSET

    def value(self):
        if self._v is _UNSET:
            self._v = _loads(self.b)
        return self._v

    def obj(self):
        """`JSONL.object(line)`: the line as an object, or None."""
        v = self.value()
        return v if isinstance(v, dict) and _valid(v, self.b) else None

    def _top(self, key):
        v = self.value()
        if isinstance(v, dict):
            return v.get(key, _FAIL), self.b
        raws = raw_values(self.b, key.encode(), top_level_only=True, limit=1)
        return (_loads(raws[0]), raws[0]) if raws else (_FAIL, b"")

    def top_object(self, key):
        """`JSONL.rawValue(line, topLevelKey:)` handed to `JSONL.object`."""
        v, b = self._top(key)
        return v if isinstance(v, dict) and _valid(v, b) else None

    def top_string(self, key):
        """`JSONL.rawValue(line, topLevelKey:)` parsed as a fragment, as a String."""
        v, b = self._top(key)
        return v if isinstance(v, str) and _valid(v, b) else None


def sstr(d, k):
    v = d.get(k)
    return v if isinstance(v, str) else None


def sbool(d, k):
    v = d.get(k)
    return v if isinstance(v, bool) else None


def sint(d, k):
    """`[String: Any].int`: a whole JSON number under 9e18, never a boolean."""
    v = d.get(k)
    if v is None or isinstance(v, bool):
        return None
    if isinstance(v, int):
        return v if -(1 << 63) <= v < (1 << 63) else None
    if isinstance(v, float) and math.isfinite(v) and v == math.trunc(v) and abs(v) < 9e18:
        return int(v)
    return None


def sdouble(d, k):
    v = d.get(k)
    if v is None or isinstance(v, bool) or not isinstance(v, (int, float)):
        return None
    try:
        return float(v)
    except OverflowError:
        return None


def sdict(d, k):
    v = d.get(k)
    return v if isinstance(v, dict) else None


def sstrings(d, k):
    v = d.get(k)
    return [x for x in v if isinstance(x, str)] if isinstance(v, list) else None


def dict_list(v):
    """`as? [[String: Any]]`: a list whose every element is an object, or None."""
    return v if isinstance(v, list) and all(isinstance(x, dict) for x in v) else None


def nonempty(s):
    return s if s else None


def lines_of(path):
    """`JSONL.forEachLine`: every non-empty line, split on LF alone."""
    with open(path, "rb") as f:
        for raw in f:
            if raw.endswith(b"\n"):
                raw = raw[:-1]
            if raw:
                yield raw


def first_line(path, max_bytes=512 * 1024):
    try:
        with open(path, "rb") as f:
            data = f.read(max_bytes)
    except OSError:
        return None
    if not data:
        return None
    k = data.find(b"\n")
    return data[:k] if k >= 0 else data


def jsonc_object(data):
    """`JSONC.object(at:)`: plain JSON first, then with comments and trailing commas stripped."""
    v = _loads(data)
    if v is not _FAIL and _valid(v, data):
        return v if isinstance(v, dict) else None
    text = data.decode("utf-8", "replace").replace("\r\n", "\n").replace("\r", "\n")
    out, i, n, in_str = [], 0, len(text), False
    while i < n:
        c = text[i]
        if in_str:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if c == '"':
                in_str = False
            i += 1
            continue
        if c == '"':
            in_str = True
            out.append(c)
            i += 1
            continue
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if c == "/" and i + 1 < n and text[i + 1] == "*":
            j = text.find("*/", i + 2)
            if j < 0:
                return None
            out.append(" " + "\n" * text.count("\n", i, j))
            i = j + 2
            continue
        out.append(c)
        i += 1
    text = "".join(out)                                         # then trailing commas, outside strings
    out, i, n, in_str = [], 0, len(text), False
    while i < n:
        c = text[i]
        if in_str:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if c == '"':
                in_str = False
            i += 1
            continue
        if c == '"':
            in_str = True
        elif c == ",":
            j = i + 1
            while j < n and text[j] in " \n\t\r":
                j += 1
            if j < n and text[j] in "}]":
                i += 1
                continue
        out.append(c)
        i += 1
    stripped = "".join(out)
    v = _loads(stripped.encode("utf-8"))
    return v if isinstance(v, dict) and _valid(v, stripped.encode("utf-8")) else None


# ─── Dates ────────────────────────────────────────────────────────────────────────────────────────────────────────────

_ISO = re.compile(r"([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})\Z")


def _iso(s, fractional):
    """ISO8601DateFormatter with `.withInternetDateTime`, with or without `.withFractionalSeconds` (each refuses the other)."""
    if not s:
        return None
    m = _ISO.match(s)
    if m is None or (m.group(7) is not None) != fractional:
        return None
    try:
        z = m.group(8)
        if z == "Z":
            tz = timezone.utc
        else:
            sign = -1 if z[0] == "-" else 1
            digits = z[1:].replace(":", "")
            tz = timezone(sign * timedelta(hours=int(digits[:2]), minutes=int(digits[2:])))
        dt = datetime(int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4)), int(m.group(5)), int(m.group(6)), tzinfo=tz)
    except ValueError:
        return None
    frac = float("0" + m.group(7)) if m.group(7) else 0.0
    return dt.timestamp() + math.floor(frac * 1000) / 1000


def iso_fractional(s):
    """Codex's formatter: fractional seconds required."""
    return _iso(s, True)


def claude_date(s):
    """`ClaudeTranscripts.date`: with fractional seconds, then without."""
    return _iso(s, True) or _iso(s, False)


_TS_NEEDLE = b'"timestamp":"'


def timestamp_in(line):
    """`ClaudeTranscripts.timestamp(in:)`: the first `"timestamp":"…"` in the line, by bytes."""
    k = line.find(_TS_NEEDLE)
    if k < 0:
        return None
    s = k + len(_TS_NEEDLE)
    e = line.find(b'"', s)
    if e < 0:
        return None
    return claude_date(line[s:e].decode("utf-8", "replace"))


_MONTHS = {m: i + 1 for i, m in enumerate(["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"])}


def _zone(name):
    if zoneinfo is None or not name:
        return None
    try:
        return zoneinfo.ZoneInfo(name)
    except Exception:
        return None


def _local_zone():
    return datetime.now().astimezone().tzinfo


def _hour24(h, ampm):
    if not 1 <= h <= 12:
        return None
    return h % 12 + (12 if ampm == "PM" else 0)


# ─── Commands worth a look: CommandReview.swift ───────────────────────────────────────────────────────────────────────

KINDS = ["recursiveDelete", "gitResetHard", "gitCleanForce", "gitPushForce", "gitBranchForceDelete", "sudo", "processKill",
         "pipeToShell", "sqlDrop", "chmodRecursive", "defaultsWrite", "launchctl", "publish", "systemWrite"]
KIND_LABEL = {"recursiveDelete": "recursive delete", "gitResetHard": "git reset --hard", "gitCleanForce": "git clean -f",
              "gitPushForce": "git push --force", "gitBranchForceDelete": "git branch -D", "sudo": "sudo",
              "processKill": "kills", "pipeToShell": "curl | sh", "sqlDrop": "DROP TABLE", "chmodRecursive": "chmod -R",
              "defaultsWrite": "defaults write", "launchctl": "launchctl", "publish": "publishes",
              "systemWrite": "system writes"}  # `Kind.reportLabel`
PLACES = ["insideProject", "temporary", "home", "broad", "elsewhere", "unknown"]
PLACE_LABEL = {"insideProject": "inside the project", "temporary": "temporary folder", "home": "home folder",
               "broad": "whole tree", "elsewhere": "elsewhere", "unknown": "not readable"}

SCALAR_LIMIT = 200_000
DEPTH_LIMIT = 4
MOVE_LIMIT = 64         # `CommandReview.moveLimit`: the `cd`s one review follows
FOLDER_LIMIT = 1024     # `CommandReview.folderLimit`: the longest folder a `cd` can lead to, in UTF-8 bytes
SHELLS = frozenset(["sh", "bash", "zsh", "dash", "ksh", "fish"])
RESERVED = frozenset(["do", "then", "else", "elif", "if", "while", "until", "{", "!", "[["])
FETCHERS = frozenset(["curl", "wget"])
SQL_CLIENTS = frozenset(["psql", "mysql", "mariadb", "sqlite3", "duckdb", "sqlcmd", "clickhouse", "clickhouse-client",
                         "cockroach", "pgcli", "mycli", "litecli", "usql", "snowsql"])
LAUNCHCTL_READ_ONLY = frozenset(["list", "print", "print-cache", "print-disabled", "blame", "dumpstate", "help", "version",
                                 "managerpid", "manageruid", "managername", "getenv", "examine", "error", "variant",
                                 "hostinfo", "resolveport", "procinfo"])
SUDO_ARG_OPTIONS = frozenset(["-u", "-g", "-C", "-D", "-h", "-p", "-U", "-T", "-r", "-t", "-c", "--user", "--group",
                              "--close-from", "--chdir", "--host", "--prompt", "--other-user", "--command-timeout",
                              "--role", "--type"])
_ENV_ARGS = frozenset(["-u", "-S", "-C", "-P", "--unset", "--chdir"])
_COMMAND_ARGS = frozenset(["-o", "-e", "-i", "-a"])
_CAFFEINATE_ARGS = frozenset(["-t", "-w"])
_NICE_ARGS = frozenset(["-n"])
_TIMEOUT_ARGS = frozenset(["-s", "-k", "--signal", "--kill-after"])
_XARGS_ARGS = frozenset(["-I", "-L", "-n", "-P", "-s", "-E", "-d", "-J", "-R", "-S"])
_KILL_SIGNALS = frozenset(["-9", "-KILL", "-SIGKILL", "-kill"])
_KILL_NAMES = frozenset(["9", "KILL", "SIGKILL", "kill"])
_FIND_EXEC = frozenset(["-exec", "-execdir", "-ok", "-okdir"])
_PUBLISHERS = frozenset(["npm", "pnpm", "yarn", "bun", "cargo", "poetry", "uv", "hatch", "flit"])
_COPIERS = frozenset(["cp", "mv", "install", "ditto", "rsync", "gcp", "gmv"])
_WRITES = frozenset([">", ">>", ">|", "&>", "&>>", "<>"])
_REDIRECT_OPS = ["&>>", "&>", "<<<", "<<-", "<<", "<>", "<&", "<", ">>", ">|", ">&", ">"]
_META = frozenset(" \t\r\n;&|()<>")
_PLAIN_RUN = re.compile(r"[^ \t\r\n;&|()<>\\'\"$`]+")
_DQ_RUN = re.compile(r'[^"\\$`]+')
_DQ_ESCAPES = frozenset('$`"\\\n')
_BALANCED = {")": re.compile(r"[\\'\"<\n()]"), "}": re.compile(r"[\\'\"<\n{}]")}
_ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")


class Word:
    """One word of a simple command: `text` with quoting resolved, `raw` as written."""
    __slots__ = ("text", "raw", "expands", "subs")

    def __init__(self, text="", raw="", expands=False, subs=None):
        self.text, self.raw, self.expands, self.subs = text, raw, expands, subs if subs is not None else []


class Simple:
    __slots__ = ("words", "redirects", "heredoc")

    def __init__(self):
        self.words, self.redirects, self.heredoc = [], [], None


class Script:
    __slots__ = ("commands", "joins", "subs", "depths")

    def __init__(self):
        self.commands, self.joins, self.subs = [], [], []
        self.depths = []    # `Script.depths`: subshells deep, per command


def _heredoc_body(s, n, i, delimiter, strip_tabs):
    """`Lexer.body`: the lines from `i` to the delimiter line, which is consumed. Returns the body and the new index."""
    out = []
    while i < n:
        j = s.find("\n", i)
        end = n if j < 0 else j
        line = s[i:end]
        i = min(end + 1, n)
        if line.endswith("\r"):
            line = line[:-1]
        compared = line.lstrip("\t") if strip_tabs else line
        if seq(compared, delimiter):
            break
        out.append(line)
        out.append("\n")
    return "".join(out), i


class _Lexer:
    """`CommandReview.Lexer`, scalar for scalar."""

    def __init__(self, s):
        self.s, self.n, self.i = s, len(s), 0
        self.script = Script()
        self.current = Simple()
        self.pending_join = ""
        self.pending_heredocs = []
        self.depth = 0

    def lex(self):
        s, n = self.s, self.n
        while self.i < n:
            i = self.i
            c = s[i]
            if c == " " or c == "\t" or c == "\r":
                self.i = i + 1
                continue
            if c == "\\" and i + 1 < n and s[i + 1] == "\n":
                self.i = i + 2
                continue
            if c == "#":
                j = s.find("\n", i)
                self.i = n if j < 0 else j
                continue
            if c == "\n":
                self.i = i + 1
                self.end("\n")
                self.read_heredoc_bodies()
                continue
            if c == ";":
                self.i = i + (2 if i + 1 < n and s[i + 1] == ";" else 1)
                self.end(";")
                continue
            if c == "&":
                nx = s[i + 1] if i + 1 < n else None
                if nx == "&":
                    self.i = i + 2
                    self.end("&&")
                    continue
                if nx == ">":
                    self.redirect()
                    continue
                self.i = i + 1
                self.end("&")
                continue
            if c == "|":
                nx = s[i + 1] if i + 1 < n else None
                if nx == "|":
                    self.i = i + 2
                    self.end("||")
                    continue
                self.i = i + (2 if nx == "&" else 1)
                self.end("|")
                continue
            if c == "(" or c == ")":
                self.i = i + 1
                self.end(c)
                self.depth = self.depth + 1 if c == "(" else max(0, self.depth - 1)
                continue
            if c == "<" or c == ">":
                if i + 1 < n and s[i + 1] == "(":
                    self.i = i + 2
                    index = self.substitution(self.balanced(")"))
                    self.current.words.append(Word("/dev/fd/0", "<(…)", True, [index]))
                    continue
                self.redirect()
                continue
            start = i
            word = self.word()
            if self.i == start:
                self.i += 1
                continue
            if (not word.expands and all("0" <= ch <= "9" for ch in word.raw) and self.i < n
                    and (s[self.i] == "<" or s[self.i] == ">")):
                self.redirect()
                continue
            self.current.words.append(word)
        self.end("")
        return self.script

    def end(self, join):
        cur = self.current
        if cur.words or cur.redirects or cur.heredoc is not None:
            self.script.commands.append(cur)
            self.script.joins.append(self.pending_join)
            self.script.depths.append(self.depth)
            self.current = Simple()
            self.pending_join = join
        elif not (join == "\n" and self.pending_join in ("|", "&&", "||")):
            if join:
                self.pending_join = join

    def substitution(self, body):
        self.script.subs.append(body)
        return len(self.script.subs) - 1

    def redirect(self):
        s, n, i = self.s, self.n, self.i
        op = ""
        for cand in _REDIRECT_OPS:
            if s.startswith(cand, i):
                op = cand
                break
        if not op:
            self.i = i + 1
            return
        i += len(op)
        while i < n and (s[i] == " " or s[i] == "\t" or s[i] == "\r"):
            i += 1
        self.i = i
        if (op == ">&" or op == "<&") and i < n and ("0" <= s[i] <= "9" or s[i] == "-"):
            while i < n and s[i] not in _META:
                i += 1
            self.i = i
            self.current.redirects.append((op, None))
            return
        if i >= n or s[i] in _META:
            self.current.redirects.append((op, None))
            return
        target = self.word()
        self.current.redirects.append((op, target))
        if op == "<<" or op == "<<-":
            self.pending_heredocs.append((target.text, op == "<<-", len(self.script.commands)))

    def read_heredoc_bodies(self):
        if not self.pending_heredocs:
            return
        pending, self.pending_heredocs = self.pending_heredocs, []
        for delimiter, strip, owner in pending:
            body, self.i = _heredoc_body(self.s, self.n, self.i, delimiter, strip)
            target = self.script.commands[owner] if owner < len(self.script.commands) else self.current
            target.heredoc = (target.heredoc or "") + body

    def word(self):
        s, n = self.s, self.n
        w = Word()
        text, raw = [], []
        i = self.i
        while i < n:
            c = s[i]
            if c in _META:
                break
            if c == "\\":
                if i + 1 < n:
                    nx = s[i + 1]
                    i += 2
                    if nx == "\n":
                        continue
                    raw.append("\\")
                    raw.append(nx)
                    text.append(nx)
                else:
                    i += 1
                continue
            if c == "'":
                j = s.find("'", i + 1)
                if j < 0:
                    chunk = s[i + 1:]
                    raw.append("'" + chunk)
                    text.append(chunk)
                    i = n
                else:
                    chunk = s[i + 1:j]
                    raw.append("'" + chunk + "'")
                    text.append(chunk)
                    i = j + 1
                continue
            if c == '"':
                raw.append('"')
                i += 1
                while i < n:
                    d = s[i]
                    if d == '"':
                        break
                    if d == "\\":
                        if i + 1 < n and s[i + 1] in _DQ_ESCAPES:
                            nx = s[i + 1]
                            i += 2
                            if nx != "\n":
                                raw.append("\\")
                                raw.append(nx)
                                text.append(nx)
                            continue
                        raw.append(d)
                        text.append(d)
                        i += 1
                        continue
                    if d == "$" or d == "`":
                        self.i = i
                        self.expansion(w, text, raw)
                        i = self.i
                        continue
                    m = _DQ_RUN.match(s, i)
                    raw.append(m.group())
                    text.append(m.group())
                    i = m.end()
                if i < n:
                    raw.append('"')
                    i += 1
                continue
            if c == "$" or c == "`":
                self.i = i
                self.expansion(w, text, raw)
                i = self.i
                continue
            m = _PLAIN_RUN.match(s, i)
            raw.append(m.group())
            text.append(m.group())
            i = m.end()
        self.i = i
        w.text = "".join(text)
        w.raw = "".join(raw)
        return w

    def expansion(self, w, text, raw):
        s, n, i = self.s, self.n, self.i

        def written(t, body=None):
            raw.append(t)
            text.append(t)
            w.expands = True
            if body is not None:
                w.subs.append(self.substitution(body))

        if s[i] == "`":
            i += 1
            body = []
            while i < n and s[i] != "`":
                if s[i] == "\\" and i + 1 < n:
                    body.append(s[i + 1])
                    i += 2
                    continue
                body.append(s[i])
                i += 1
            if i < n:
                i += 1
            self.i = i
            written("`…`", "".join(body))
            return
        if i + 1 >= n:
            self.i = i + 1
            raw.append("$")
            text.append("$")
            return
        nx = s[i + 1]
        if nx == "(":
            if i + 2 < n and s[i + 2] == "(":
                self.i = i + 3
                self.balanced(")")
                if self.i < n and s[self.i] == ")":
                    self.i += 1
                written("$((…))")
                return
            self.i = i + 2
            written("$(…)", self.balanced(")"))
            return
        if nx == "{":
            self.i = i + 2
            self.balanced("}")
            written(s[i:self.i])
            return
        if nx == "_" or _alphabetic(nx):
            j = i + 2
            while j < n and (s[j] == "_" or "0" <= s[j] <= "9" or _alphabetic(s[j])):
                j += 1
            self.i = j
            written(s[i:j])
            return
        if "0" <= nx <= "9" or nx in "@*#?$!-":
            self.i = i + 2
            written("$" + nx)
            return
        self.i = i + 1
        raw.append("$")
        text.append("$")

    def balanced(self, close):
        """The text up to the `close` that balances an opening already consumed; quotes and heredoc bodies stepped over."""
        s, n = self.s, self.n
        opener = "(" if close == ")" else "{"
        rx = _BALANCED[close]
        depth = 1
        start = i = self.i
        heredocs = []
        while i < n:
            m = rx.search(s, i)
            if m is None:
                break
            i = m.start()
            c = s[i]
            if c == "\\":
                i += 2
                continue
            if c == "'":
                j = s.find("'", i + 1)
                i = n + 1 if j < 0 else j + 1
                continue
            if c == '"':
                i += 1
                while i < n and s[i] != '"':
                    i += 2 if s[i] == "\\" else 1
                i += 1
                continue
            if c == "<":
                if i + 1 < n and s[i + 1] == "<" and not (i + 2 < n and s[i + 2] == "<"):
                    i += 2
                    strip = i < n and s[i] == "-"
                    if strip:
                        i += 1
                    while i < n and (s[i] == " " or s[i] == "\t" or s[i] == "\r"):
                        i += 1
                    delimiter = []
                    while i < n and s[i] not in _META:
                        if s[i] not in "'\"\\":
                            delimiter.append(s[i])
                        i += 1
                    if delimiter:
                        heredocs.append(("".join(delimiter), strip))
                    continue
                i += 1
                continue
            if c == "\n":
                i += 1
                for delimiter, strip in heredocs:
                    _, i = _heredoc_body(s, n, i, delimiter, strip)
                heredocs = []
                continue
            if c == opener:
                depth += 1
            elif c == close:
                depth -= 1
                if depth == 0:
                    self.i = i + 1
                    return s[start:i]
            i += 1
        self.i = n
        return s[min(start, n):n]


def parse(text):
    """`CommandReview.parse`: simple commands, the operators between them, and the substitutions' bodies."""
    return _Lexer(text[:SCALAR_LIMIT]).lex()


def command_name(text):
    """`/usr/bin/rm` and `\\rm` are `rm`."""
    parts = gsplit(text, "/")
    base = parts[-1] if parts else text
    return gdrop(base, 1) if has_prefix(base, "\\") else base


def is_assignment(w):
    raw = w.raw
    m = _ASSIGNMENT.match(raw)
    if m is None:
        return False
    e = m.end()
    return not (e < len(raw) and _gcb(raw[e]) in (_EXT, _ZWJ, _SPM))   # `=` joined by a mark is another Character


def drop_options(words, with_argument):
    k, n = 0, len(words)
    while k < n:
        t = words[k].text
        if not has_prefix(t, "-") or seq(t, "-"):
            break
        k += 1
        if seq(t, "--"):
            break
        if canon(t) in with_argument:
            k += 1
    return words[k:]


def name_of(words):
    """`CommandReview.name(of:)`: the command past assignments and a `sudo`."""
    k = 0
    while k < len(words) and is_assignment(words[k]):
        k += 1
    rest = words[k:]
    if rest and canon(command_name(rest[0].text)) in ("sudo", "doas"):
        rest = drop_options(rest[1:], SUDO_ARG_OPTIONS)
    return canon(command_name(rest[0].text)) if rest else ""


def subcommand(args):
    for a in args:
        if not has_prefix(a.text, "-"):
            return a.text
    return None


def drops_sql(text):
    """`\bdrop\s+(table|database|schema)\b`, case-insensitive, as Foundation's regular-expression search reads it."""
    if glen(text) < 10 or "drop" not in text.lower():
        return False
    gs = graphemes(text)
    n = len(gs)
    low = [g.lower() if len(g) == 1 and g.isascii() else "" for g in gs]
    for i in range(n - 3):
        if low[i] != "d" or low[i + 1] != "r" or low[i + 2] != "o" or low[i + 3] != "p" or (i > 0 and _rx_word(gs[i - 1])):
            continue
        k = i + 4
        while k < n and _rx_space(gs[k]):
            k += 1
        if k == i + 4:
            continue
        for w in ("table", "database", "schema"):
            e = k + len(w)
            if e <= n and all(low[k + t] == w[t] for t in range(len(w))) and (e == n or not _rx_word(gs[e])):
                return True
    return False


# `SecurityScanner.broadTargetPattern`, anchored `^…$`: the whole word, `$` only at its very end.
BROAD_TARGET = r"(/|~|\$\{?HOME\}?|\*|\.\.)/?\*?"
_BROAD = re.compile("(?:" + BROAD_TARGET + r")\Z")


def is_broad(word):
    w = word
    if glen(w) >= 2 and ((has_prefix(w, '"') and has_suffix(w, '"')) or (has_prefix(w, "'") and has_suffix(w, "'"))):
        w = gdrop_last(gdrop(w, 1))
    return _BROAD.match(w) is not None


def home_variable(text):
    return seq(text, "$HOME") or seq(text, "${HOME}") or has_prefix(text, "$HOME/") or has_prefix(text, "${HOME}/")


def expand_home(text, home):
    if has_prefix(text, "${HOME}"):
        return home + gdrop(text, 7)
    if has_prefix(text, "$HOME"):
        return home + gdrop(text, 5)
    return text


def normalized(path):
    """`.` and `..` resolved, repeated and trailing slashes dropped, `/private/tmp|var|etc` spelled as macOS shows them."""
    if not has_prefix(path, "/"):
        return path
    parts = []
    for part in gsplit(path, "/"):
        if seq(part, "."):
            continue
        if seq(part, ".."):
            if parts:
                parts.pop()
            continue
        parts.append(part)
    out = "/" + "/".join(parts)
    for prefix in ("/private/tmp", "/private/var", "/private/etc"):
        if seq(out, prefix) or has_prefix(out, prefix + "/"):
            out = gdrop(out, 8)
    return out


class _Review:
    """`CommandReview.Review`: the kinds a command asks for, each once, in the order first met, with targets' places."""

    def __init__(self, project, home):
        self.project, self.home = project, home
        self.matches = []   # [kind, [(place, text)]]
        self.moves = 0
        # A session started in the home folder, or above it, has no project folder of its own.
        self.project_stands_apart = (project is not None and not seq(project, "/") and not seq(project, home)
                                     and not has_prefix(home, project + "/"))

    def add(self, kind, targets=()):
        for m in self.matches:
            if m[0] == kind:
                for t in targets:
                    if not any(t[0] == u[0] and seq(t[1], u[1]) for u in m[1]):
                        m[1].append(t)
                return
        self.matches.append([kind, list(targets)])

    def run(self, text, cwd, depth):
        if depth > DEPTH_LIMIT:
            return
        script = parse(text)
        box = [cwd]
        pipeline = []
        # A substitution runs in the folder its command is given in, before the command; one no command holds, at the end.
        ran = set()
        # A subshell's `cd` ends with it.
        outer, level = [], 0
        for index, command in enumerate(script.commands):
            subshell = script.depths[index] if index < len(script.depths) else 0
            while level < subshell:
                outer.append(box[0])
                level += 1
            while level > subshell:
                if outer:
                    box[0] = outer.pop()
                level -= 1
            if script.joins[index] == "|":
                pipeline.append(command)
            else:
                self.review_pipeline(pipeline, script)
                pipeline = [command]
            held = [i for w in command.words for i in w.subs]
            held += [i for _, target in command.redirects if target is not None for i in target.subs]
            for inner in held:
                if inner < len(script.subs) and inner not in ran:
                    ran.add(inner)
                    self.run(script.subs[inner], box[0], depth + 1)
            self.review(command, box, depth, script)
        self.review_pipeline(pipeline, script)
        for inner, body in enumerate(list(script.subs)):
            if inner not in ran:
                self.run(body, box[0], depth + 1)

    def review_pipeline(self, pipeline, script):
        if len(pipeline) <= 1:
            return
        names = [name_of(c.words) for c in pipeline]
        fetch = next((k for k, nm in enumerate(names) if nm in FETCHERS), None)
        if fetch is not None and any(nm in SHELLS for nm in names[fetch + 1:]):
            self.add("pipeToShell")
        shell = next((k for k, nm in enumerate(names) if nm in SHELLS), None)
        if shell is not None and shell > 0:
            for c in pipeline[:shell]:
                if c.heredoc is not None:
                    self.run(c.heredoc, None, DEPTH_LIMIT)
        client = next((k for k, nm in enumerate(names) if nm in SQL_CLIENTS), None)
        if client is not None and client > 0 and any(
                any(drops_sql(w.text) for w in c.words) or drops_sql(c.heredoc or "") for c in pipeline[:client]):
            self.add("sqlDrop")

    def fetches(self, word, script):
        for index in word.subs:
            if index < len(script.subs):
                inner = parse(script.subs[index])
                if inner.commands and name_of(inner.commands[0].words) in FETCHERS:
                    return True
        return False

    def review(self, command, box, depth, script):
        if depth > DEPTH_LIMIT:   # `find -exec find -exec …` comes back here without passing through `run`
            return
        for op, target in command.redirects:
            if op in _WRITES and target is not None:
                t = self.system_target(target, box[0])
                if t is not None:
                    self.add("systemWrite", [t])
        words = command.words
        k = 0
        while k < len(words) and is_assignment(words[k]):
            k += 1
        words = words[k:]
        while words:
            first = words[0]
            rest = words[1:]
            name = canon(command_name(first.text))
            if seq(first.raw, first.text) and canon(first.text) in RESERVED:
                words = rest
            elif name == "function" and seq(first.raw, "function"):
                words = rest[1:]
            elif name in ("sudo", "doas"):
                self.add("sudo")
                words = drop_options(rest, SUDO_ARG_OPTIONS)
            elif name == "env":
                words = drop_options(rest, _ENV_ARGS)
                k = 0
                while k < len(words) and is_assignment(words[k]):
                    k += 1
                words = words[k:]
            elif name == "command" and rest and (seq(rest[0].text, "-v") or seq(rest[0].text, "-V")):
                return   # `command -v sudo` looks a name up and runs nothing
            elif name in ("command", "builtin", "exec", "nohup", "stdbuf", "unbuffer"):
                words = drop_options(rest, _COMMAND_ARGS)
            elif name == "caffeinate":
                words = drop_options(rest, _CAFFEINATE_ARGS)
            elif name == "time":
                words = drop_options(rest, frozenset())
            elif name == "nice":
                words = drop_options(rest, _NICE_ARGS)
            elif name in ("timeout", "gtimeout"):
                words = drop_options(rest, _TIMEOUT_ARGS)[1:]   # and the duration
            elif name in ("xargs", "gxargs"):
                words = drop_options(rest, _XARGS_ARGS)
            else:
                break
        if not words:
            return
        first = words[0]
        name = canon(command_name(first.text))
        args = words[1:]
        if name in ("cd", "pushd"):
            self.moves += 1
            if self.moves > MOVE_LIMIT:
                box[0] = None
                return
            target = next((a for a in args if not has_prefix(a.text, "-")), None)
            if target is not None:
                if target.expands:
                    box[0] = self.resolve(expand_home(target.text, self.home), box[0]) if home_variable(target.text) else None
                else:
                    box[0] = self.resolve(target.text, box[0])
            elif name == "cd":
                box[0] = self.home
            if box[0] is not None and len(box[0].encode("utf-8", "surrogatepass")) > FOLDER_LIMIT:
                box[0] = None
        elif name in ("rm", "grm"):
            recursive, targets, options = False, [], True
            for a in args:
                t = a.text
                if options and seq(t, "--"):
                    options = False
                    continue
                if options and has_prefix(t, "--"):
                    if seq(t, "--recursive"):
                        recursive = True
                    continue
                if options and has_prefix(t, "-") and glen(t) > 1 and not a.expands:
                    if any(seq(g, "r") or seq(g, "R") for g in graphemes(t)[1:]):
                        recursive = True
                    continue
                targets.append(a)
            if recursive:
                self.add("recursiveDelete", self.places(targets, box[0]))
        elif name == "git":
            self.review_git(args)
        elif name == "kill":
            for index, a in enumerate(args):
                if canon(a.text) in _KILL_SIGNALS:
                    self.add("processKill")
                    break
                if (seq(a.text, "-s") or seq(a.text, "-n")) and index + 1 < len(args) and canon(args[index + 1].text) in _KILL_NAMES:
                    self.add("processKill")
                    break
        elif name in ("killall", "pkill"):
            self.add("processKill")
        elif name == "chmod":
            recursive, rest_words, options = False, [], True
            for a in args:
                t = a.text
                if options and seq(t, "--"):
                    options = False
                    continue
                if options and seq(t, "--recursive"):
                    recursive = True
                    continue
                if options and has_prefix(t, "-") and glen(t) > 1 and all(len(g) == 1 and g in "RHLPfvh" or canon(g) in ("R", "H", "L", "P", "f", "v", "h") for g in graphemes(t)[1:]):
                    if contains(t, "R"):
                        recursive = True
                    continue
                rest_words.append(a)
            if recursive:
                self.add("chmodRecursive", self.places(rest_words[1:], box[0]))
        elif name == "defaults":
            if is_(subcommand(args), "write"):
                self.add("defaultsWrite")
        elif name == "launchctl":
            sub = subcommand(args)
            if sub is not None and canon(sub) not in LAUNCHCTL_READ_ONLY:
                self.add("launchctl")
        elif name in _PUBLISHERS:
            if is_(subcommand(args), "publish"):
                self.add("publish")
        elif name == "twine":
            if is_(subcommand(args), "upload"):
                self.add("publish")
        elif name == "gem":
            if is_(subcommand(args), "push"):
                self.add("publish")
        elif name == "tee":
            for t in args:
                if not has_prefix(t.text, "-"):
                    place = self.system_target(t, box[0])
                    if place is not None:
                        self.add("systemWrite", [place])
        elif name in _COPIERS:
            operands = [a for a in args if not has_prefix(a.text, "-")]
            if len(operands) >= 2:
                place = self.system_target(operands[-1], box[0])
                if place is not None:
                    self.add("systemWrite", [place])
        elif name == "find":
            index = 0
            while index < len(args):
                if canon(args[index].text) in _FIND_EXEC:
                    inner = Simple()
                    index += 1
                    while index < len(args) and not seq(args[index].text, ";") and not seq(args[index].text, "+"):
                        inner.words.append(args[index])
                        index += 1
                    if inner.words:
                        self.review(inner, [box[0]], depth + 1, script)
                index += 1
        elif name == "eval":
            if any(self.fetches(a, script) for a in args):
                self.add("pipeToShell")
            self.run(" ".join(a.text for a in args), box[0], depth + 1)
        elif name in ("source", "."):
            if args and self.fetches(args[0], script):
                self.add("pipeToShell")
        else:
            if name in SQL_CLIENTS and (any(drops_sql(a.text) for a in args) or drops_sql(command.heredoc or "")):
                self.add("sqlDrop")
            if name not in SHELLS:
                return
            c = next((k for k, a in enumerate(args) if seq(a.text, "-c") or (
                has_prefix(a.text, "-") and not has_prefix(a.text, "--") and contains(a.text, "c"))), None)
            script0 = next((a for a in args if not has_prefix(a.text, "-")), None)
            if c is not None and c + 1 < len(args):
                if self.fetches(args[c + 1], script):
                    self.add("pipeToShell")
                self.run(args[c + 1].text, box[0], depth + 1)
            elif script0 is not None and self.fetches(script0, script):
                self.add("pipeToShell")
            elif command.heredoc is not None:
                self.run(command.heredoc, box[0], depth + 1)

    def review_git(self, args):
        rest = args
        while rest and has_prefix(rest[0].text, "-"):
            a = rest[0]
            rest = rest[1:]
            if canon(a.text) in ("-C", "-c", "--git-dir", "--work-tree", "--namespace"):
                rest = rest[1:]
        if not rest:
            return
        sub = canon(rest[0].text)
        options = [w.text for w in rest[1:]]
        coptions = [canon(o) for o in options]

        def short(letter):
            return any(has_prefix(o, "-") and not has_prefix(o, "--") and any(seq(g, letter) for g in graphemes(o)[1:]) for o in options)

        if sub == "reset":
            if "--hard" in coptions:
                self.add("gitResetHard")
        elif sub == "clean":
            if "--force" in coptions or short("f"):
                self.add("gitCleanForce")
        elif sub == "push":
            if (any(o == "--force" for o in coptions) or any(has_prefix(o, "--force-with-lease") for o in options) or short("f")
                    or any(has_prefix(o, "+") and glen(o) > 1 for o in options)):
                self.add("gitPushForce")
        elif sub == "branch":
            deletes = "--delete" in coptions or short("d")
            forced = "--force" in coptions or short("f")
            if short("D") or (deletes and forced):
                self.add("gitBranchForceDelete")

    def places(self, words, cwd):
        if not words:
            return [("unknown", "")]
        return [self.place(w, cwd) for w in words]

    def place(self, word, cwd):
        text = word.text
        if is_broad(word.raw) or is_broad(text):
            return ("broad", word.raw)
        if contains(text, "{}"):
            return ("unknown", word.raw)
        if word.expands:
            if home_variable(text):
                path = self.resolve(expand_home(text, self.home), cwd)
                if path is not None:
                    return (self.classify(path), word.raw)
            if has_prefix(text, "$TMPDIR") or has_prefix(text, "${TMPDIR}"):
                return ("temporary", word.raw)
            return ("unknown", word.raw)
        path = self.resolve(text, cwd)
        if path is None:
            return ("unknown", word.raw)
        return (self.classify(path), word.raw)

    def system_target(self, word, cwd):
        text = word.text
        if word.expands:
            if not home_variable(text):
                return None
            text = expand_home(text, self.home)
        path = self.resolve(text, cwd)
        if path is None:
            return None
        if not any(seq(path, r) or has_prefix(path, r + "/") for r in (self.home + "/Library", "/Library", "/etc", "/private/etc")):
            return None
        return (self.classify(path), word.raw)

    def resolve(self, text, cwd):
        path = text
        if seq(path, "~") or has_prefix(path, "~/"):
            path = self.home + gdrop(path, 1)
        elif has_prefix(path, "~"):
            return None
        if not has_prefix(path, "/"):
            if cwd is None:
                return None
            path = cwd + "/" + path
        return normalized(path)

    def classify(self, path):
        for t in ("/tmp", "/private/tmp", "/var/folders", "/private/var/folders"):
            if seq(path, t) or has_prefix(path, t + "/"):
                return "temporary"
        if seq(path, "/") or seq(path, self.home) or (self.project is not None and seq(path, self.project)):
            return "broad"
        if self.project is not None and self.project_stands_apart and has_prefix(path, self.project + "/"):
            return "insideProject"
        if has_prefix(path, self.home + "/"):
            return "home"
        return "elsewhere"


def review(command, cwd, project, home):
    """`CommandReview.review`: [(kind, [(place, text)])], each kind once, in the order first met."""
    r = _Review(normalized(project) if project else None, normalized(home))
    r.run(command, normalized(cwd) if cwd else None, 0)
    return r.matches


# ─── What Codex ran: CodexCommands ────────────────────────────────────────────────────────────────────────────────────

_PLAIN_SCALARS = frozenset("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+:,./-")


def shell_quote(text):
    """`Shell.quote`."""
    if text and all(ch in _PLAIN_SCALARS for ch in text):
        return text
    return "'" + text.replace("'", "'\\''") + "'"


def codex_command(payload):
    """`CodexCommands.command`: (text, workdir) of an `exec_command`/`shell` call, or None."""
    if not is_(sstr(payload, "type"), "function_call"):
        return None
    name = sstr(payload, "name")
    if name is None or canon(name) not in ("exec_command", "shell", "shell_command", "local_shell"):
        return None
    raw = sstr(payload, "arguments")
    if raw is None:
        return None
    b = raw.encode("utf-8", "surrogatepass")
    args = _loads(b)
    if not isinstance(args, dict) or not _valid(args, b):
        return None
    workdir = nonempty(sstr(args, "workdir"))
    cmd = sstr(args, "cmd")
    if cmd is None:
        cmd = sstr(args, "command")
    if cmd is not None:
        return cmd, workdir
    argv = sstrings(args, "command")
    if argv:
        if (len(argv) >= 3 and canon(command_name(argv[0])) in SHELLS and has_prefix(argv[-2], "-") and contains(argv[-2], "c")):
            return argv[-1], workdir
        return " ".join(shell_quote(a) for a in argv), workdir
    return None


def codex_executed(command, cwd, status):
    """`CodexCommands.executed(_:)` on an item's fields: (text, workdir, declined) or None."""
    text = None
    argv = [x for x in command if isinstance(x, str)] if isinstance(command, list) else None
    if argv:
        if len(argv) >= 3 and canon(command_name(argv[0])) in SHELLS and has_prefix(argv[1], "-") and contains(argv[1], "c"):
            text = argv[2]
        else:
            text = " ".join(shell_quote(a) for a in argv)
    elif argv is None and isinstance(command, str):
        text = command
    if not text:
        return None
    folder = nonempty(cwd) if isinstance(cwd, str) else None
    return text, codex_folder(folder) if folder is not None else None, is_(status, "declined")


def codex_folder(raw):
    """`CodexCommands.folder`: an item's `cwd` is a `file:` URI; strip it and decode its escapes, or keep it as written."""
    if not has_prefix(raw, "file://"):
        return raw
    rest = raw[len("file://"):]
    if rest.startswith("localhost/"):
        rest = rest[len("localhost"):]
    return _percent_decode(rest)


def _percent_decode(s):
    """`String.removingPercentEncoding`, or `s` itself where that is nil: every % must start two hex digits, and the
    bytes must decode as UTF-8."""
    raw = s.encode("utf-8", "surrogatepass")
    out = bytearray()
    i = 0
    while i < len(raw):
        if raw[i] == 0x25:
            pair = raw[i + 1:i + 3]
            if len(pair) == 2 and all(c in b"0123456789abcdefABCDEF" for c in pair):
                out.append(int(pair, 16))
                i += 3
                continue
            return s
        out.append(raw[i])
        i += 1
    try:
        return out.decode("utf-8")
    except UnicodeDecodeError:
        return s


def _first_string(line, key):
    raws = raw_values(line, key, limit=1)
    if not raws:
        return None
    v = _loads(raws[0])
    return v if isinstance(v, str) and _valid(v, raws[0]) else None


def codex_executed_line(line):
    """`CodexCommands.executed(line:)`: a `CommandExecution` item read out of the line without parsing all of it."""
    if b'"type":"CommandExecution"' not in line[:400] or b'"item_completed"' not in line[:400]:
        return None
    raws = raw_values(line, b"command", limit=1)
    if not raws:
        return None
    value = _loads(raws[0])
    if value is _FAIL or not _valid(value, raws[0]):
        return None
    return codex_executed(value, _first_string(line, b"cwd"), _first_string(line, b"status"))


def codex_named(payload):
    """`CodexCommands.named`: the `cmd` literals of `tools.exec_command({…})` calls in an `exec` tool's JavaScript."""
    if not is_(sstr(payload, "type"), "custom_tool_call") or not is_(sstr(payload, "name"), "exec"):
        return None
    inp = sstr(payload, "input")
    if inp is None or not contains(inp, "exec_command"):
        return None
    s = inp[:SCALAR_LIMIT]
    n = len(s)
    call, key = "exec_command(", "cmd"
    out = []
    i = 0
    while i < n and len(out) < 20:
        j = s.find(call, i)
        if j < 0:
            break
        i = j + len(call)
        bound = min(n, i + 200)
        k = i
        while k < bound and not (s.startswith(key, k) and (k == 0 or s[k - 1] in "{, \n\t\"'")):
            k += 1
        if k >= bound:
            continue
        k += len(key)
        if k < n and (s[k] == '"' or s[k] == "'"):
            k += 1
        while k < n and (s[k] == " " or s[k] == "\t"):
            k += 1
        if not (k < n and s[k] == ":"):
            continue
        k += 1
        while k < n and s[k] in " \t\n":
            k += 1
        if not (k < n and s[k] in "\"'`"):
            continue
        quote = s[k]
        k += 1
        literal = []
        closed = False
        while k < n:
            c = s[k]
            if c == "\\" and k + 1 < n:
                nx = s[k + 1]
                literal.append("\n" if nx == "n" else "\t" if nx == "t" else nx)
                k += 2
                continue
            if c == quote:
                closed = True
                break
            if quote == "`" and c == "$" and k + 1 < n and s[k + 1] == "{":
                break
            literal.append(c)
            k += 1
        if closed and literal:
            out.append("".join(literal))
        i = k
    return out


# ─── What it asked: PermissionTally.swift ─────────────────────────────────────────────────────────────────────────────

PREFIX_WRAPPERS = frozenset(["sh", "bash", "zsh", "fish", "csh", "tcsh", "ksh", "dash", "cmd", "powershell", "pwsh", "env",
                             "xargs", "command", "builtin", "noglob", "nice", "stdbuf", "nohup", "timeout", "time", "watch",
                             "ionice", "chrt", "setsid", "taskset", "strace", "ltrace", "script", "flock", "unshare",
                             "nsenter", "sudo", "doas", "pkexec", "su", "runuser"])
PREFIX_DEPTHS = {"docker": 3, "kubectl": 3, "dotnet": 3, "gcloud": 4, "aws": 4, "az": 4}
PREFIX_LIMIT = 20
DENIAL_PHRASES = ("doesn't want to proceed with this tool use", "permission for this tool use was denied",
                  "user rejected tool use")


def _is_file_name(word):
    gs = graphemes(word)
    dot = next((k for k in range(len(gs) - 1, -1, -1) if seq(gs[k], ".")), None)
    if dot is None or dot == 0:
        return False
    ext = gs[dot + 1:]
    return bool(ext) and all(_char_letter_or_number(g) for g in ext)


# `PromptPrefix.secretNames`: an assignment whose name holds one of these never stays in a prefix.
SECRET_NAMES = ("TOKEN", "KEY", "SECRET", "PASS", "AUTH", "CREDENTIAL", "COOKIE", "SESSION", "PRIVATE")


def keeps_assignment(raw):
    """`PromptPrefix.keepsAssignment`: a leading VAR=value stays only when the name names no secret and the value is a
    short plain ASCII word; any other leaves its part with no prefix."""
    eq = raw.find("=")
    if eq < 0:
        return False
    name, value = raw[:eq].upper(), raw[eq + 1:]
    if any(w in name for w in SECRET_NAMES):
        return False
    return len(value) <= 24 and all(c.isascii() and (c.isalpha() or c.isdigit() or c in "._-") for c in value)


# `PromptPrefix.declarations`: the shell's own declarations, whose arguments are `NAME=value` words.
PREFIX_DECLARATIONS = frozenset(["export", "declare", "typeset", "readonly", "local"])


def reads_as_token(word):
    """`PromptPrefix.readsAsToken`: longer than 24 Characters and carrying a number — a key where a subcommand is expected."""
    gs = graphemes(word)
    return len(gs) > 24 and any(g[0].isnumeric() for g in gs)


def prefix_rule(words):
    """`PromptPrefix.rule(words:)`: the prefix Claude Code would save for one simple command, or None."""
    k = 0
    assignments = []
    while k < len(words) and is_assignment(words[k]):
        if not keeps_assignment(words[k].raw):
            return None
        assignments.append(words[k].raw)
        k += 1
    if k >= len(words):
        return None
    command = words[k]
    if command.expands or command.text == "" or contains(command.text, "="):
        return None
    name = canon(command_name(command.text))
    if name in PREFIX_WRAPPERS or name in ("cd", "pushd", "popd"):
        return None
    following = words[k + 1:]
    depth = PREFIX_DEPTHS.get(name, 2)
    if name == "gcloud" and following and canon(following[0].text) in ("compute", "beta"):
        depth = 6
    if name in PREFIX_DECLARATIONS:   # `export NAME=value`: the bare name, so no value reaches a prefix
        depth = 1
    taken = [command.text]
    for w in following:
        t = w.text
        if (len(taken) >= depth or w.expands or t == "" or has_prefix(t, "-") or contains(t, "/") or contains(t, "://")
                or contains(t, "=") or _is_file_name(t)):
            break
        if reads_as_token(t):
            return None
        taken.append(t)
    return " ".join(assignments + taken)


# `PromptRule.readOnlyCommands` and `readOnlyGit`: parts Claude Code runs without asking, which get no rule.
PROMPT_READ_ONLY = frozenset(["ls", "cat", "pwd", "echo", "head", "tail", "wc", "which", "grep", "rg", "find"])
PROMPT_READ_ONLY_GIT = frozenset(["status", "log", "diff", "show"])


def prompt_read_only(rule):
    """`PromptPrefix.readOnly`: the rule's first word, or `git` and its second, is one Claude Code runs without asking."""
    words = gsplit(rule, " ")
    if not words:
        return False
    first = canon(command_name(words[0]))
    return first in PROMPT_READ_ONLY or (first == "git" and len(words) > 1 and canon(words[1]) in PROMPT_READ_ONLY_GIT)


def prefix_rules(command):
    """`PromptPrefix.rules(for:)`: one rule per simple command that asks, deduplicated, at most five."""
    out = []
    for simple in parse(command).commands:
        rule = prefix_rule(simple.words)
        if rule is None or any(seq(rule, r) for r in out) or prompt_read_only(rule):
            continue
        out.append(rule)
        if len(out) == 5:
            break
    return out


def usage_key(usage):
    """`RecordedOutcomes.usageKey`: the five figures Codex writes for one request's usage, in a fixed order."""
    return [_count(sint(usage, k)) for k in ("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens")]


def is_denial(text):
    """`PermissionTally.isDenial`: one of Claude Code's denial sentences in the first 400 characters."""
    head = gprefix(text, 400).lower()
    return any(contains(head, p) for p in DENIAL_PHRASES)


class PermissionSource:
    __slots__ = ("decision", "source", "reason")

    def __init__(self, decision, source, reason):
        self.decision, self.source, self.reason = decision, source, nonempty(reason)

    @classmethod
    def read(cls, obj):
        if not isinstance(obj, dict):
            return None
        d, s = nonempty(sstr(obj, "decision")), nonempty(sstr(obj, "source"))
        if d is None or s is None:
            return None
        return cls(d, s, sstr(obj, "reasonType"))

    @property
    def key(self):
        return "%s|%s|%s" % (self.decision, self.source, self.reason or "")

    @property
    def accepted(self):
        return is_(self.decision, "accept")

    @property
    def by_person(self):
        return has_prefix(self.source, "user_")


# ─── Why it stopped: TurnEnding.swift ─────────────────────────────────────────────────────────────────────────────────

ENDING_KINDS = ["limit", "overloaded", "lostConnection", "couldNotConnect", "error", "stoppedByYou", "aborted"]
ENDING_LABEL = {"limit": "limit", "overloaded": "overloaded", "lostConnection": "lost connection",
                "couldNotConnect": "could not connect", "error": "other error", "stoppedByYou": "stopped by you",
                "aborted": "ended by the agent"}   # `Kind.reportLabel`

# (needle, sentence, kind, window), most specific first: the order is the catalogue's.
CLAUDE_CATALOGUE = [
    ("temporarily limiting requests", "serverLimiting", "overloaded", None),
    ("experiencing high load", "highLoad", "overloaded", None),
    ("Repeated 529", "repeated529", "overloaded", None),
    ("hit your session limit", "sessionLimit", "limit", "session"),
    ("hit your weekly limit", "weeklyLimit", "limit", "weekly"),
    ("hit your Opus limit", "modelLimit", "limit", "opus"),
    ("hit your Sonnet limit", "modelLimit", "limit", "sonnet"),
    ("hit your Fable limit", "modelLimit", "limit", "fable"),
    ("reached your Fable limit", "modelLimit", "limit", "fable"),
    ("usage credit limit", "creditLimit", "limit", "credits"),
    ("out of usage credits", "creditLimit", "limit", "credits"),
    ("requires usage credits", "creditLimit", "limit", "credits"),
    ("Usage credits required", "creditLimit", "limit", "credits"),
    ("Credit balance is too low", "creditBalance", "limit", "credits"),
    ("spend limit", "spendLimit", "limit", "spend"),
    ("shared budget", "spendLimit", "limit", "spend"),
    ("org is out of usage", "allowance", "limit", "allowance"),
    ("seat type doesn't include", "allowance", "limit", "allowance"),
    ("usage allocation has been disabled", "allowance", "limit", "allowance"),
    ("usage limit is set to $0", "allowance", "limit", "allowance"),
    ("service is disabled for your org", "allowance", "limit", "allowance"),
    ("monthly usage limit", "allowance", "limit", "allowance"),
    ("individual usage limit", "allowance", "limit", "allowance"),
    ("hit your usage limit", "usageLimit", "limit", "usage"),
    ("hit your limit", "usageLimit", "limit", "usage"),
    ("Request rejected (429)", "rejected429", "limit", None),
    ("No response requested.", "noResponseRequested", "limit", None),
    ("Server error mid-response", "serverErrorMidResponse", "error", None),
    ("computer was asleep", "computerSlept", "lostConnection", None),
    ("Connection lost", "connectionLost", "lostConnection", None),
    ("Connection closed before", "connectionLost", "lostConnection", None),
    ("Connection to the API was lost", "connectionLost", "lostConnection", None),
    ("Connection dropped", "connectionLost", "lostConnection", None),
    ("went to sleep", "computerSlept", "lostConnection", None),
    ("stream was malformed", "streamMalformed", "lostConnection", None),
    ("stalled before a response", "stalled", "lostConnection", None),
    ("stopped arriving", "stoppedArriving", "lostConnection", None),
    ("never arrived", "partialResponse", "lostConnection", None),
    ("SSL certificate", "certificate", "couldNotConnect", None),
    ("Self-signed certificate", "certificate", "couldNotConnect", None),
    ("SSL error", "certificate", "couldNotConnect", None),
    ("Unable to connect to API", "couldNotConnect", "couldNotConnect", None),
    ("Can't reach the API server", "couldNotConnect", "couldNotConnect", None),
    ("No internet route", "couldNotConnect", "couldNotConnect", None),
    ("Connection refused", "couldNotConnect", "couldNotConnect", None),
    ("connect through your proxy", "couldNotConnect", "couldNotConnect", None),
    ("No response from API", "noResponse", "couldNotConnect", None),
    ("Request timed out", "timedOut", "couldNotConnect", None),
    ("server-side issue", "serverError", "error", None),
    ("Prompt is too long", "promptTooLong", "error", None),
    ("Request too large", "requestTooLarge", "error", None),
    ("Autocompact is thrashing", "autocompactThrashing", "error", None),
    ("output token maximum", "outputLimit", "error", None),
    ("context window limit", "outputLimit", "error", None),
    ("Not logged in", "authentication", "error", None),
    ("Login expired", "authentication", "error", None),
    ("OAuth token revoked", "authentication", "error", None),
    ("Invalid API key", "authentication", "error", None),
    ("Please run /login", "authentication", "error", None),
    ("Authentication error", "authentication", "error", None),
    ("account is on hold", "authentication", "error", None),
]
WINDOW_BY_RATE_LIMIT_TYPE = {"five_hour": "session", "seven_day": "weekly", "seven_day_opus": "opus",
                             "seven_day_sonnet": "sonnet", "seven_day_overage_included": "fable", "overage": "credits"}


def kind_of_code(raw):
    """`TurnEnding.kind(code:)`."""
    c = canon(raw.lower())
    if c in ("usage_limit_exceeded", "usage_limit_reached", "rate_limit", "rate_limit_exceeded", "rate_limit_error",
             "rate_limited", "billing_error"):
        return "limit"
    if c in ("server_overloaded", "overloaded_error", "overloaded", "flex_unavailable"):
        return "overloaded"
    if c == "response_stream_disconnected":
        return "lostConnection"
    if c in ("http_connection_failed", "response_stream_connection_failed"):
        return "couldNotConnect"
    if c == "interrupted":
        return "stoppedByYou"
    if c in ("replaced", "review_ended", "budget_limited", "session_budget_exceeded"):
        return "aborted"
    return "error"


class Ending:
    __slots__ = ("kind", "code", "sentence", "window", "reset_text", "resets_at", "auto", "at")

    def __init__(self, kind, code=None, sentence=None, window=None):
        self.kind, self.code, self.sentence, self.window = kind, code, sentence, window
        self.reset_text = self.resets_at = self.auto = self.at = None


def claude_text(d):
    """`TranscriptRecords.claudeText`: the text blocks of a record's message, joined."""
    message = d.get("message")
    if not isinstance(message, dict):
        return ""
    content = message.get("content")
    if isinstance(content, str):
        return content
    blocks = dict_list(content) or []
    return "\n".join(b["text"] for b in blocks if b.get("type") == "text" and isinstance(b.get("text"), str))


def claude_reset_text(text):
    k = gfind(text, "resets ")
    if k < 0:
        return None
    tail = text[k + 7:]
    j = gfind(tail, " · ")
    if j >= 0:
        tail = tail[:j]
    for j, ch in enumerate(tail):   # a Character "\n": a CRLF is a Character of its own
        if ch == "\n" and not (j > 0 and tail[j - 1] == "\r"):
            tail = tail[:j]
            break
    t = tail.strip(_WS_NL)
    return t or None


_RESET_TIME = re.compile(r"([0-9]{1,2}):([0-9]{2})(AM|PM)\Z")
_RESET_HOUR = re.compile(r"([0-9]{1,2})(AM|PM)\Z")
_RESET_DATES = [
    (re.compile(r"([A-Za-z]{3}) ([0-9]{1,2}), ([0-9]{4}), ([0-9]{1,2}):([0-9]{2})(AM|PM)\Z"), True, True),
    (re.compile(r"([A-Za-z]{3}) ([0-9]{1,2}), ([0-9]{4}), ([0-9]{1,2})(AM|PM)\Z"), True, False),
    (re.compile(r"([A-Za-z]{3}) ([0-9]{1,2}), ([0-9]{1,2}):([0-9]{2})(AM|PM)\Z"), False, True),
    (re.compile(r"([A-Za-z]{3}) ([0-9]{1,2}), ([0-9]{1,2})(AM|PM)\Z"), False, False),
]


def claude_reset(text, record_time):
    """`TurnEnding.claudeReset`: "2:20am (America/New_York)", "Oct 12, 3pm", "Jan 2, 2027, 9am" as an instant."""
    if record_time is None:
        return None
    zone = _local_zone()
    body = text
    o, c = glast(text, "("), glast(text, ")")
    if o >= 0 and c >= 0 and o < c:
        z = _zone(text[o + 1:c])
        if z is not None:
            zone = z
        body = text[:o].strip(_WS)
    upper = greplace(greplace(body, "am", "AM"), "pm", "PM")
    # The formatter's `defaultDate` is the start of the record's day: a format without minutes ("ha", "MMM d, ha")
    # reads "3pm" as 15:00, and one without a year takes the record's.
    ref = datetime.fromtimestamp(record_time, zone)
    m = _RESET_TIME.match(upper)
    hm = (int(m.group(1)), m.group(3), int(m.group(2))) if m else None
    if hm is None:
        m = _RESET_HOUR.match(upper)
        hm = (int(m.group(1)), m.group(2), 0) if m else None
    if hm is not None:
        hour = _hour24(hm[0], hm[1])
        if hour is None or hm[2] > 59:
            return None
        after = record_time - 60
        dt = datetime.fromtimestamp(after, zone)
        for days in range(0, 3):
            day = dt + timedelta(days=days)
            cand = day.replace(hour=hour, minute=hm[2], second=0, microsecond=0)
            if cand.timestamp() > after:
                return cand.timestamp()
        return None
    for rx, has_year, has_minute in _RESET_DATES:
        m = rx.match(upper)
        if m is None:
            continue
        g = m.groups()
        month = _MONTHS.get(g[0].lower())
        if month is None:
            continue
        day = int(g[1])
        year = int(g[2]) if has_year else ref.year
        rest = g[3:] if has_year else g[2:]
        hour = _hour24(int(rest[0]), rest[-1])
        minute = int(rest[1]) if has_minute else 0
        if hour is None or minute > 59:
            continue
        try:
            d = datetime(year, month, day, hour, minute, tzinfo=zone).timestamp()
        except ValueError:
            continue
        if not has_year and d < record_time - 86_400:
            try:
                d = datetime(year + 1, month, day, hour, minute, tzinfo=zone).timestamp()
            except ValueError:
                pass
        return d
    return None


def claude_api_error(d, text):
    """`TurnEnding.claudeAPIError`."""
    code = nonempty(sstr(d, "error"))
    at = claude_date(sstr(d, "timestamp"))
    entry = next((e for e in CLAUDE_CATALOGUE if contains(text, e[0])), None)
    quota = sdict(d, "quotaLimits")
    kind = entry[2] if entry else (kind_of_code(code) if code is not None else "error")
    if entry is None and kind == "error" and quota is not None:
        kind = "limit"
    e = Ending(kind, code, entry[1] if entry else None, entry[3] if entry else None)
    e.at = at
    if kind == "limit":
        if e.window in (None, "usage"):
            rlt = sstr(quota, "rateLimitType") if quota is not None else None
            w = WINDOW_BY_RATE_LIMIT_TYPE.get(canon(rlt)) if rlt is not None else None
            if w is not None:
                e.window = w
        e.reset_text = claude_reset_text(text)
        seconds = sdouble(quota, "resetsAt") if quota is not None else None
        if seconds is not None and math.isfinite(seconds) and seconds > 0:
            e.resets_at = seconds / 1000 if seconds > 1e11 else seconds
        elif e.reset_text is not None:
            e.resets_at = claude_reset(e.reset_text, at)
    return e


def claude_interruption(text):
    if not has_prefix(text, "[Request interrupted by user"):
        return None
    return Ending("stoppedByYou", None, "interruptedForToolUse" if contains(text, "for tool use") else "interrupted")


def claude_auto_continue_reset(content):
    """`TurnEnding.claudeAutoContinueReset`: "2:20am" out of "… continuing automatically at 2:20am · esc to cancel"."""
    marker = "continuing automatically at "
    k = gfind(content, marker)
    if k < 0:
        return None
    tail = content[k + len(marker):]
    j = gfind(tail, " · ")
    if j >= 0:
        tail = tail[:j]
    t = tail.strip(_WS_NL)
    return t or None


def claude_auto_continue(content):
    """`TurnEnding.claudeAutoContinue`."""
    if has_prefix(content, "Automatic continue cancelled"):
        return "cancelled"
    if has_prefix(content, "Automatic continue") or has_prefix(content, "Usage limit has reset · press enter"):
        return "didNotRun"
    if has_prefix(content, "Usage limit reset · continuing") or has_prefix(content, "Usage limit available again"):
        return "resumed"
    if has_prefix(content, "Usage limit reached") and contains(content, "continuing automatically"):
        return "armed"
    return None


_CODEX_RESET_PARSE = re.compile(r"([A-Za-z]{3}) ([0-9]{1,2}), ([0-9]{4}) ([0-9]{1,2}):([0-9]{2}) ?(AM|PM)\Z")


def _reset_match(gs, i, dated=True):
    """`[Tt]ry again at [A-Z][a-z]{2} \d{1,2}(st|nd|rd|th)?, \d{4} \d{1,2}:\d{2} ?[AP]M` at Character `i` — or, not `dated`,
    the same-day form `[Tt]ry again at \d{1,2}:\d{2} ?[AP]M`: its end, or None."""
    n = len(gs)

    def lit(k, text):
        if k is None or k + len(text) > n:
            return None
        return k + len(text) if all(gs[k + t] == text[t] for t in range(len(text))) else None

    def one(k, ok):
        return k + 1 if k is not None and k < n and len(gs[k]) == 1 and ok(gs[k]) else None

    def digits(k, lo, hi):
        if k is None:
            return []
        j = k
        while j < n and j - k < hi and _rx_number(gs[j]):
            j += 1
        return list(range(j, k + lo - 1, -1))

    k = lit(one(i, lambda g: g in "Tt"), "ry again at ")
    if not dated:   # `[Tt]ry again at \d{1,2}:\d{2} ?[AP]M`
        for d3 in digits(k, 1, 2):
            for d4 in digits(lit(d3, ":"), 2, 2):
                for sp in [x for x in (lit(d4, " "),) if x is not None] + [d4]:
                    end = lit(one(sp, lambda g: g in "AP"), "M")
                    if end is not None:
                        return end
        return None
    k = one(k, lambda g: "A" <= g <= "Z")
    k = one(k, lambda g: "a" <= g <= "z")
    k = lit(one(k, lambda g: "a" <= g <= "z"), " ")
    for d1 in digits(k, 1, 2):
        for o in [x for x in (lit(d1, "st"), lit(d1, "nd"), lit(d1, "rd"), lit(d1, "th")) if x is not None] + [d1]:
            for d2 in digits(lit(o, ", "), 4, 4):
                for d3 in digits(lit(d2, " "), 1, 2):
                    for d4 in digits(lit(d3, ":"), 2, 2):
                        for sp in [x for x in (lit(d4, " "),) if x is not None] + [d4]:
                            end = lit(one(sp, lambda g: g in "AP"), "M")
                            if end is not None:
                                return end
    return None


def codex_reset_text(message):
    """`TurnEnding.codexResetText`: "Sep 29th, 2026 3:05 AM" out of "…or try again at Sep 29th, 2026 3:05 AM.", and
    "9:41 AM" out of "…or try again at 9:41 AM." — Codex leaves the date out when the reset is the same local day
    (codex-rs `format_retry_timestamp`). The dated form is looked for first, anywhere in the message."""
    if "ry again at " not in message:
        return None
    gs = graphemes(message)
    for dated in (True, False):
        for i in range(len(gs)):
            end = _reset_match(gs, i, dated)
            if end is not None:
                return "".join(gs[i + 13:end])
    return None


_CODEX_RESET_TIME = re.compile(r"([0-9]{1,2}):([0-9]{2}) ?(AM|PM)\Z")


def codex_reset(text, record_time=None):
    """`TurnEnding.codexReset`: Codex prints this Mac's local time; a time with no date is that time on the record's own
    local day."""
    gs, out, i = graphemes(text), [], 0
    while i < len(gs):   # `(\d)(st|nd|rd|th)` → `$1`, Character by Character
        out.append(gs[i])
        if (_rx_number(gs[i]) and i + 2 < len(gs) and len(gs[i + 1]) == 1 and len(gs[i + 2]) == 1
                and gs[i + 1] + gs[i + 2] in ("st", "nd", "rd", "th")):
            i += 3
        else:
            i += 1
    m = _CODEX_RESET_PARSE.match("".join(out))
    if m is None:
        m = _CODEX_RESET_TIME.match("".join(out))
        if m is None or record_time is None:
            return None
        hour = _hour24(int(m.group(1)), m.group(3))
        if hour is None or int(m.group(2)) > 59:
            return None
        try:
            ref = datetime.fromtimestamp(record_time)
            return datetime(ref.year, ref.month, ref.day, hour, int(m.group(2))).astimezone().timestamp()
        except (ValueError, OverflowError, OSError):
            return None
    month = _MONTHS.get(m.group(1).lower())
    hour = _hour24(int(m.group(4)), m.group(6))
    if month is None or hour is None or int(m.group(5)) > 59:
        return None
    try:
        return datetime(int(m.group(3)), month, int(m.group(2)), hour, int(m.group(5))).astimezone().timestamp()
    except (ValueError, OverflowError, OSError):
        return None


def codex_complete(p, at=None):
    """`TurnEnding.codexComplete`: a `task_complete` that carries an error, or None. `at` is the record's time, which a
    same-day reset is read against."""
    if not is_(sstr(p, "type"), "task_complete") or p.get("error") is None:
        return None
    err = p["error"]
    code = message = None
    if isinstance(err, dict):
        info = err.get("codex_error_info")
        if isinstance(info, str):
            code = info
        elif isinstance(info, dict):
            code = min(info.keys()) if info else None
        message = sstr(err, "message")
    elif isinstance(err, str) and err != "":
        code, message = "other", err
    else:
        return None
    word = code if code else "other"
    e = Ending(kind_of_code(word), word)
    if canon(word) == "usage_limit_exceeded":
        e.sentence, e.window = "usageLimit", "usage"
        if message is not None:
            e.reset_text = codex_reset_text(message)
            e.resets_at = codex_reset(e.reset_text, at) if e.reset_text is not None else None
    elif canon(word) == "server_overloaded":
        e.sentence = "atCapacity"
    return e


def codex_aborted(p):
    if not is_(sstr(p, "type"), "turn_aborted"):
        return None
    reason = nonempty(sstr(p, "reason"))
    if reason is None or canon(reason) == "interrupted":
        return Ending("stoppedByYou", reason, "interrupted")
    return Ending("aborted", reason)


# ─── One session's walk: RecordedOutcomes.swift ───────────────────────────────────────────────────────────────────────

NOTE_LIMIT = 50
DEFERRED_LIMIT = 200
COUNT_LIMIT = 1 << 40


def _count(v):
    """`TokenUsage.count`."""
    return min(max(v if v is not None else 0, 0), COUNT_LIMIT)


class CommandLog:
    __slots__ = ("notes", "counts", "by_tool_use")

    def __init__(self):
        self.notes = []          # [kind, places, allower key or None, named]
        self.counts = C()
        self.by_tool_use = {}


class Outcomes:
    """What one transcript's walk gathers, as `RecordedOutcomes` gathers it."""

    def __init__(self, home):
        self.home = home
        self.endings = []
        self.unsettled = None       # the index in `endings` of an API error whose turn may still carry on
        self.limit_stands = False   # no reply has followed the last limit ending
        self.decisions = C()
        self.denial_results = 0
        self.denial_kinds = C()
        self.approved = {}
        self.refused = {}
        self.saw_decision = False
        self.modes = set()
        self.commands = CommandLog()
        self.codex_calls = CommandLog()
        self.saw_command_items = False
        self.pending = {}
        self.compactions = []    # (trigger, duration ms or None)
        self.usage = [0, 0, 0, 0]   # uncached input, output, cached input, reasoning
        self.counters_since_compaction = []   # `usage_key`s of the counters since the last compaction
        self.api_ms = self.api_clean_ms = self.lines_added = self.lines_removed = self.web = self.unknown_cost = None
        self.deferred = None     # ([sent], [deferred])
        self.wants_deferred = True

    def note_permission_mode(self, line):
        if len(self.modes) >= 8:
            return
        mode = line.top_string("permissionMode")
        if mode and glen(mode) <= 40:
            self.modes.add(canon(mode))

    def note_cost_state(self, d):
        def finite(k):
            v = sdouble(d, k)
            return v if v is not None and math.isfinite(v) and v >= 0 else None
        self.api_ms = finite("totalAPIDuration")
        self.api_clean_ms = finite("totalAPIDurationWithoutRetries")
        a, r = sint(d, "totalLinesAdded"), sint(d, "totalLinesRemoved")
        self.lines_added = max(0, min(a, COUNT_LIMIT)) if a is not None else None
        self.lines_removed = max(0, min(r, COUNT_LIMIT)) if r is not None else None
        searches = None
        usage = d.get("modelUsage")
        if isinstance(usage, dict) and all(isinstance(v, dict) for v in usage.values()):
            for v in usage.values():
                k = sint(v, "webSearchRequests")
                if k is not None:
                    searches = (searches or 0) + max(0, min(k, 1 << 30))
        self.web = searches
        self.unknown_cost = sbool(d, "hasUnknownModelCost")

    def note_claude_api_error(self, e):
        """`RecordedOutcomes.noteClaudeAPIError`: a limit ends its turn; any other error is unsettled until a reply takes
        it back or an input lets it stand, and a request that fails again before either is the same ended turn."""
        if self.unsettled is not None and self.unsettled == len(self.endings) - 1:
            self.endings.pop()
        self.unsettled = None
        self.endings.append(e)
        if e.kind == "limit":
            self.limit_stands = True
        else:
            self.unsettled = len(self.endings) - 1

    def note_claude_reply(self):
        """A reply from the model: the turn an unsettled error interrupted carried on."""
        if self.unsettled is not None and self.unsettled == len(self.endings) - 1:
            self.endings.pop()
        self.unsettled = None
        self.limit_stands = False

    def note_claude_input(self):
        """A user record that is not a tool result: an unsettled error stands as its turn's end."""
        self.unsettled = None

    def note_auto_continue(self, step, content="", at=None):
        if step == "armed" and not self.limit_stands:   # an armed notice with no limit record of its own
            e = Ending("limit", None, "usageLimit", "usage")
            e.at = at
            e.reset_text = claude_auto_continue_reset(content)
            e.resets_at = claude_reset(e.reset_text, at) if e.reset_text is not None else None
            e.auto = "armed"
            self.endings.append(e)
            self.unsettled = None
            self.limit_stands = True
            return
        for e in reversed(self.endings):
            if e.kind == "limit":
                e.auto = step
                return

    def note_deferred(self, d):
        a = d.get("attachment")
        if not self.wants_deferred or not isinstance(a, dict):
            return
        sent, deferred = self.deferred if self.deferred is not None else ([], [])
        sent, deferred = list(sent), list(deferred)

        def add(name, is_deferred):
            target = deferred if is_deferred else sent
            if len(target) < DEFERRED_LIMIT and not any(seq(name, x) for x in target):
                target.append(name)

        t = sstr(a, "type")
        if is_(t, "deferred_tools_record"):
            for entry in dict_list(a.get("entries")) or []:
                name = nonempty(sstr(entry, "name"))
                if name is not None:
                    b = sbool(entry, "defer_loading")
                    add(name, True if b is None else b)
        elif is_(t, "deferred_tools_delta"):
            for name in sstrings(a, "addedNames") or []:
                if name:
                    add(name, True)
        else:
            return
        self.deferred = (sent, deferred)

    def note_decision(self, src, tool_uses):
        self.saw_decision = True
        for _ in tool_uses or [""]:
            self.decisions[src.key] += 1
        for tid in tool_uses:
            for k in self.commands.by_tool_use.get(tid, []):
                self.commands.notes[k][2] = src.key
            command = self.pending.pop(tid, None)
            if command is not None:
                for prefix in prefix_rules(command):
                    if src.by_person and src.accepted:
                        self._note_prefix(self.approved, prefix)
                    if not src.accepted:
                        self._note_prefix(self.refused, prefix)

    @staticmethod
    def _note_prefix(table, prefix):
        key = canon(prefix)
        if key in table or len(table) < PREFIX_LIMIT:
            table[key] = table.get(key, 0) + 1

    def note_denial_kind(self, line):
        kind = line.top_string("toolDenialKind")
        if kind and glen(kind) <= 40:
            self.denial_kinds[canon(kind)] += 1

    def note_command(self, command, tool_use, cwd, project):
        if tool_use is not None:
            self.pending[tool_use] = command
        self._log(command, self.commands, tool_use, cwd, project, False)

    def note_codex_execution(self, text, workdir, declined, project):
        self.saw_command_items = True
        first = len(self.commands.notes)
        self._log(text, self.commands, None, workdir if workdir is not None else project, project, False)
        if declined:
            for k in range(first, len(self.commands.notes)):
                self.commands.notes[k][2] = "reject|declined|"

    def note_codex_call(self, text, cwd, project, named):
        self._log(text, self.codex_calls, None, cwd, project, named)

    def note_codex_counter(self, last):
        """`RecordedOutcomes.noteCodexCounter`: a counter's `last_token_usage`, kept until the next compaction."""
        if last is None:
            return
        self.counters_since_compaction.append(usage_key(last))
        del self.counters_since_compaction[:-8]

    def note_codex_compaction(self, p):
        """`RecordedOutcomes.noteCodexCompaction`: a compaction whose usage already appeared as a counter — one Codex ran
        itself — is in the running total; only a server-side one's usage is added."""
        self.compactions.append((None, None))
        counted, self.counters_since_compaction = self.counters_since_compaction, []
        response = nonempty(sstr(p, "compaction_response_id"))
        record = sdict(p, "latest_token_usage_record")
        if response is None or record is None or not seq(sstr(record, "response_id"), response):
            return
        usage = sdict(record, "usage")
        if usage is None or usage_key(usage) in counted:
            return
        inp = _count(sint(usage, "input_tokens"))
        cached = min(inp, _count(sint(usage, "cached_input_tokens")))
        self.usage[0] += inp - cached
        self.usage[1] += _count(sint(usage, "output_tokens"))
        self.usage[2] += cached
        self.usage[3] += _count(sint(usage, "reasoning_output_tokens"))

    def _log(self, command, log, tool_use, cwd, project, named):
        for kind, targets in review(command, cwd, project, self.home):
            log.counts[kind] += 1
            if len(log.notes) >= NOTE_LIMIT:
                continue
            places = []
            for place, _ in targets:
                if place not in places:
                    places.append(place)
            log.notes.append([kind, places, None, named])
            if tool_use is not None:
                log.by_tool_use.setdefault(tool_use, []).append(len(log.notes) - 1)

    def record(self, agent, rid, read):
        """`RecordedOutcomes.apply(to:agent:)`, as the counts below need it. `read` False is a rollout not read in full."""
        if not read:
            return Record(agent, rid)
        r = Record(agent, rid)
        r.endings = self.endings
        shown = self.codex_calls if agent == "codex" and not self.saw_command_items else self.commands
        r.notes, r.counts = shown.notes, dict(shown.counts)
        r.compactions = self.compactions
        if agent == "claude":
            if self.saw_decision or self.denial_results > 0 or self.denial_kinds:
                r.prompts = (self.decisions, self.denial_results, self.denial_kinds, self.approved, self.refused)
            r.modes = sorted(self.modes) if self.modes else None
            r.api_ms, r.api_clean_ms = self.api_ms, self.api_clean_ms
            r.lines_added, r.lines_removed, r.web, r.unknown_cost = self.lines_added, self.lines_removed, self.web, self.unknown_cost
            r.deferred = self.deferred
        return r


class Record:
    """The record-plan fields of one `SessionRecord`; None is "not read", as the app keeps it."""
    __slots__ = ("agent", "id", "endings", "prompts", "modes", "notes", "counts", "compactions", "api_ms", "api_clean_ms",
                 "lines_added", "lines_removed", "web", "unknown_cost", "deferred", "compaction_usage")

    def __init__(self, agent, rid):
        self.agent, self.id = agent, rid
        self.endings = self.prompts = self.modes = self.notes = self.counts = self.compactions = None
        self.api_ms = self.api_clean_ms = self.lines_added = self.lines_removed = self.web = self.unknown_cost = None
        self.deferred = self.compaction_usage = None


# ─── Claude Code: ClaudeTranscripts.parseWithReadStatus ───────────────────────────────────────────────────────────────

N_ASSISTANT = b'"type":"assistant"'
N_USER = b'"type":"user"'
N_FORKED_FROM = b'"forkedFrom":{"'
N_PERMISSION_MODE = b'"permissionMode"'
N_PERMISSION_DECISION = b'"permissionDecision"'
N_DENIAL_KIND = b'"toolDenialKind"'
N_TOOL_USE_ID = b'"tool_use_id"'
N_IS_ERROR_TRUE = re.compile(rb'"is_error"\s*:\s*true')


def listed(directory, hidden):
    """`StoreDepth.listedChildren`: a folder's entries, a symlinked folder followed, hidden names kept only when asked."""
    try:
        names = os.listdir(os.path.realpath(directory))
    except OSError:
        return []
    return [os.path.join(directory, nm) for nm in sorted(names) if hidden or not nm.startswith(".")]


def _mtime(path):
    try:
        return os.stat(path).st_mtime
    except OSError:
        return None


def claude_files(root, cutoff):
    """`transcriptFiles` and `childTranscriptFiles`: [(path, parent session id or None)] modified at or after `cutoff`."""
    top, kids = [], []
    for proj in listed(root, True):
        if not os.path.isdir(proj):
            continue
        for f in listed(proj, False):
            if f.endswith(".jsonl") and os.path.isfile(f):
                m = _mtime(f)
                if m is not None and m >= cutoff:
                    top.append((f, None))
        for session in listed(proj, False):
            sub = os.path.join(session, "subagents")
            if not os.path.isdir(session) or not os.path.isdir(sub):
                continue
            parent = os.path.basename(session)
            folders = [sub]
            workflows = os.path.join(sub, "workflows")
            if os.path.isdir(workflows):
                folders += [run for run in listed(workflows, False) if os.path.isdir(run)]
            for folder in folders:
                for f in listed(folder, False):
                    nm = os.path.basename(f)
                    if nm.endswith(".jsonl") and nm.startswith("agent-") and os.path.isfile(f):
                        m = _mtime(f)
                        if m is not None and m >= cutoff:
                            kids.append((f, parent))
    return top, kids


def fork_tool_use_id(path):
    """`ClaudeTranscripts.childMetadata`: a fork's spawning tool_use id, from its `.meta.json` sidecar."""
    try:
        with open(path[:-len(".jsonl")] + ".meta.json", "rb") as f:
            d = jsonc_object(f.read())
    except OSError:
        return None
    if d is None:
        return None
    if sbool(d, "isFork") is True or is_(sstr(d, "agentType"), "fork"):
        return nonempty(sstr(d, "toolUseId"))
    return None


def fork_spawn_record(path, tool_use_id):
    """`ClaudeTranscripts.forkSpawnRecord`: the line of the assistant record holding the spawning tool_use, or 0."""
    needle = ('"id":"%s"' % tool_use_id).encode("utf-8", "surrogatepass")
    index = 0
    for raw in lines_of(path):
        index += 1
        if needle in raw and N_ASSISTANT in raw:
            return index
    return 0


class Tally:
    """Counts of records outside the app's categories, kept for the plan's R-numbers. Counted on the records the app reads."""

    def __init__(self):
        self.c = C()
        self.sessions = collections.defaultdict(set)

    def add(self, key, rid, k=1):
        self.c[key] += k
        self.sessions[key].add(rid)


def read_claude(path, parent, home, raw, stats):
    """One transcript or spawned run, walked the way `parseWithReadStatus` walks it. None when it holds no line."""
    stem = os.path.basename(path)[:-len(".jsonl")]
    session_id = stem if parent is None else "%s:%s" % (parent, stem)
    fork = fork_tool_use_id(path) if parent is not None else None
    copied_through = fork_spawn_record(path, fork) if fork else 0
    out = Outcomes(home)
    cwd = None
    title = ""
    fork_open = False
    lines = 0
    raw_rows = C()
    try:
        for b in lines_of(path):
            lines += 1
            line = Line(b)
            if lines <= copied_through:   # a fork's copy of its spawner's history
                if cwd is None:
                    d = line.obj()
                    if d is not None:
                        cwd = sstr(d, "cwd")
                continue
            if N_FORKED_FROM in b:        # a `/branch` copy of the conversation it branched from
                if cwd is None:
                    d = line.obj()
                    if d is not None:
                        cwd = sstr(d, "cwd")
                continue
            if N_PERMISSION_MODE in b:
                out.note_permission_mode(line)
            is_a, is_u = N_ASSISTANT in b, N_USER in b
            if is_a and is_u:
                k = line.top_string("type")
                is_a, is_u = is_(k, "assistant"), is_(k, "user")
            if is_u:
                fork_open = False
            if not is_a and not is_u:
                fork_open, title = _claude_other(line, out, fork_open, title, raw_rows)
                continue
            if is_u and N_TOOL_USE_ID in b:
                _claude_results(line, out)
                continue
            d = line.obj()
            if d is None:
                continue
            if cwd is None and sstr(d, "cwd") is not None:
                cwd = d["cwd"]
            message = d.get("message")
            if is_a and fork_open and isinstance(message, dict):
                blocks = dict_list(message.get("content"))
                if blocks is not None and any(is_(sstr(x, "type"), "tool_use") and (is_(sstr(x, "name"), "Agent") or is_(sstr(x, "name"), "Task")) for x in blocks):
                    continue                 # the copy of the turn that spawned this fork
            if parent is None:
                sid = sstr(d, "sessionId")
                if sid is not None and not has_prefix(session_id, "agent-"):
                    session_id = sid
            if not isinstance(message, dict):
                continue
            if is_a:
                if sbool(d, "isApiErrorMessage") is True:
                    out.note_claude_api_error(claude_api_error(d, claude_text(d)))
                elif not is_(sstr(message, "model"), "<synthetic>") and isinstance(message.get("usage"), dict):
                    out.note_claude_reply()
                if isinstance(message.get("usage"), dict):
                    out.wants_deferred = False
                for x in dict_list(message.get("content")) or []:
                    if not is_(sstr(x, "type"), "tool_use"):
                        continue
                    name = sstr(x, "name")
                    if not is_(name, "Bash"):
                        continue
                    command = sstr(sdict(x, "input") or {}, "command")
                    if command is not None:
                        raw_rows["bash calls"] += 1
                        own = sstr(d, "cwd")
                        out.note_command(command, sstr(x, "id"), own if own is not None else cwd, cwd)
            else:
                out.note_claude_input()
                if sbool(d, "isMeta") is True or sbool(d, "isCompactSummary") is True:
                    continue
                content = message.get("content")
                if isinstance(content, str):
                    text = content
                else:
                    blocks = dict_list(content)
                    text = "\n".join(x["text"] for x in blocks if isinstance(x.get("text"), str)) if blocks is not None else ""
                if text == "" or has_prefix(text, "<command-name>"):
                    continue
                e = claude_interruption(text)
                if e is not None:
                    out.endings.append(e)
    except OSError:
        stats["unreadable files"] += 1
    stats["lines"] += lines
    if lines == 0:
        return None
    rid = "claude|" + session_id
    for key, k in raw_rows.items():
        raw.add(key, rid, k)
    return out.record("claude", rid, True)


_RAW_CLAUDE = [(b'"type":"cost-state"', "cost-state records"), (b'"subtype":"turn_duration"', "turn_duration records"),
               (b'"subtype":"away_summary"', "away_summary records"),
               (b'"type":"deferred_tools_record"', "deferred_tools_record attachments"),
               (b'"type":"deferred_tools_delta"', "deferred_tools_delta attachments")]


def _claude_other(line, out, fork_open, title, raw_rows):
    """A record that is neither a user nor an assistant message: the `else if` chain of `parseWithReadStatus`, in order."""
    b = line.b
    for needle, key in _RAW_CLAUDE:            # context counts, by the record's own type words: nothing is parsed for them
        if needle in b:
            raw_rows[key] += 1
    if b'"type":"fork-context-ref"' in b:
        return True, title
    if b'"type":"ai-title"' in b:
        d = line.obj()
        if d is not None and sstr(d, "aiTitle") is not None:
            return fork_open, d["aiTitle"]
    if b'"type":"summary"' in b:
        d = line.obj()
        if d is not None and sstr(d, "summary") is not None and title == "":
            return fork_open, d["summary"]
    if b'"type":"cost-state"' in b:
        d = line.obj()
        if d is not None and sdouble(d, "totalCostUSD") is not None:
            out.note_cost_state(d)
            return fork_open, title
    if b'"compact_boundary"' in b:
        d = line.obj()
        if d is not None and is_(sstr(d, "type"), "system") and is_(sstr(d, "subtype"), "compact_boundary"):
            meta = sdict(d, "compactMetadata") or {}
            ms = sdouble(meta, "durationMs")
            out.compactions.append((nonempty(sstr(meta, "trigger")), ms if ms is not None and math.isfinite(ms) and ms >= 0 else None))
            return fork_open, title
    if b'"informational"' in b:
        d = line.obj()
        if d is not None and is_(sstr(d, "subtype"), "informational"):
            content = sstr(d, "content")
            step = claude_auto_continue(content if content is not None else "")
            if step is not None:
                raw_rows["continue-at-reset " + step] += 1
                out.note_auto_continue(step, content if content is not None else "", claude_date(sstr(d, "timestamp")))
                return fork_open, title
    if b'"deferred_tools_' in b and out.wants_deferred:
        d = line.obj()
        if d is not None:
            out.note_deferred(d)
    return fork_open, title


def _claude_results(line, out):
    """A user record carrying tool results: who allowed the calls, Claude Code's word for a refusal, its denial sentence."""
    b = line.b
    decided, denied, failed = N_PERMISSION_DECISION in b, N_DENIAL_KIND in b, N_IS_ERROR_TRUE.search(b) is not None
    if not (decided or denied or failed):
        return                       # nothing below can count anything
    message = line.top_object("message")
    blocks = dict_list(message.get("content")) if message is not None else None
    if blocks is None:
        return
    if decided:
        src = PermissionSource.read(line.top_object("permissionDecision"))
        if src is not None:
            out.note_decision(src, [x["tool_use_id"] for x in blocks
                                    if is_(sstr(x, "type"), "tool_result") and isinstance(x.get("tool_use_id"), str)])
    if denied:
        out.note_denial_kind(line)
    for x in blocks:
        if not is_(sstr(x, "type"), "tool_result") or sbool(x, "is_error") is not True:
            continue
        content = x.get("content")
        if isinstance(content, str):
            text = content
        else:
            parts = dict_list(content)
            text = "\n".join(p["text"] for p in parts if isinstance(p.get("text"), str)) if parts is not None else ""
        if is_denial(text):
            out.denial_results += 1


# ─── Codex: CodexSessions.indexed ─────────────────────────────────────────────────────────────────────────────────────

REPLAY_WINDOW = 2.0
FULL_READ_BYTES = 60_000_000
FULL_READ_DAYS = 14


def codex_files(codex_root, cutoff):
    """Rollouts modified at or after `cutoff`: [(path, archived)]."""
    out = []
    for folder, archived in (("sessions", False), ("archived_sessions", True)):
        for dirpath, dirnames, filenames in os.walk(os.path.join(codex_root, folder)):
            dirnames.sort()
            for nm in sorted(filenames):
                if nm.endswith(".jsonl") and not nm.startswith("."):
                    p = os.path.join(dirpath, nm)
                    m = _mtime(p)
                    if m is not None and m >= cutoff:
                        out.append((p, archived))
    return out


def read_codex(path, home, raw, stats, now):
    """One rollout, walked the way `CodexSessions.indexed` walks one it reads in full. Returns (record, read in full)."""
    tid = os.path.basename(path)[:-len(".jsonl")][-36:]
    rid = "codex|" + tid
    try:
        st = os.stat(path)
    except OSError:
        return Record("codex", rid), False
    in_full = st.st_size < FULL_READ_BYTES and st.st_mtime > now - FULL_READ_DAYS * 86_400
    parent = forked = meta = None
    head = first_line(path)
    if head is not None:
        d = Line(head).obj()
        p = sdict(d, "payload") if d is not None else None
        if p is not None:
            pid, fid = sstr(p, "parent_thread_id"), sstr(p, "forked_from_id")
            parent = pid if pid is not None and pid != tid else None
            forked = fid if fid is not None and fid != tid else None
            meta = iso_fractional(sstr(p, "timestamp") or "")
    out = Outcomes(home)
    cwd = ""                                   # the database's cwd, which this script does not read; session_meta's replaces it
    in_copied = forked is not None and parent is None and meta is not None
    limit = meta + REPLAY_WINDOW if meta is not None else None
    in_replay = parent is not None and meta is not None
    saw_meta = False
    token_counts = []                          # the last few `token_count` lines that may carry `info`
    index = 0
    raw_rows = C()
    complete = True

    def leaves(d):
        nonlocal in_copied
        if in_copied and limit is not None:
            ts = iso_fractional(sstr(d, "timestamp") or "")
            if ts is not None and ts > limit:
                in_copied = False

    try:
        for b in lines_of(path):
            index += 1
            if in_replay and index > 1:
                if b'"inter_agent_communication_metadata"' in b:
                    in_replay = False
                elif limit is not None:
                    ts = timestamp_in(b)
                    if ts is not None and ts > limit:
                        in_replay = False
            if b'"token_count"' in b:
                if b'"info":{' in b or b'"info": {' in b:
                    token_counts.append(b)
                    del token_counts[:-4]
                    d = Line(b).obj()
                    payload = sdict(d, "payload") if d is not None else None
                    info = payload.get("info") if isinstance(payload, dict) else None
                    if isinstance(info, dict):
                        last = info.get("last_token_usage")
                        out.note_codex_counter(last if isinstance(last, dict) else None)
                if in_copied:
                    d = Line(b).obj()
                    if d is not None and isinstance(sdict(d, "payload"), dict) and isinstance(d["payload"].get("info"), dict):
                        leaves(d)
                continue
            line = Line(b)
            head120 = b[:120]
            if b'"type":"event_msg"' in head120 and (b'"task_complete"' in b or b'"turn_aborted"' in b):
                d = line.obj()
                p = sdict(d, "payload") if d is not None else None
                if p is not None:
                    leaves(d)
                    if not in_copied and not in_replay:
                        at = claude_date(sstr(d, "timestamp"))
                        e = codex_complete(p, at) or codex_aborted(p)
                        if e is not None:
                            e.at = at
                            out.endings.append(e)
                    continue
            if b'"type":"compacted"' in head120:
                d = line.obj()
                p = sdict(d, "payload") if d is not None else None
                if p is not None:
                    leaves(d)
                    if not in_copied and not in_replay:
                        out.note_codex_compaction(p)
                    continue
            if b'"type":"event_msg"' in head120:
                ex = codex_executed_line(b)
                if ex is not None:
                    at = timestamp_in(b)
                    if in_copied and limit is not None and at is not None and at > limit:
                        in_copied = False
                    if not in_copied and not in_replay:
                        raw_rows["CommandExecution items"] += 1
                        out.note_codex_execution(ex[0], ex[1], ex[2], cwd)
                    continue
            if b'"session_meta"' in b:
                d = line.obj()
                p = sdict(d, "payload") if d is not None else None
                if p is not None:
                    if not saw_meta:
                        saw_meta = True
                        c = sstr(p, "cwd")
                        if c:
                            cwd = c
                    continue
            if b'"turn_context"' in b:
                if not in_copied and b'"response_item"' not in b:
                    continue                   # nothing below can count it once the copied prefix is behind
                d = line.obj()
                p = sdict(d, "payload") if d is not None else None
                if p is not None:
                    leaves(d)
                    continue
            if b'"response_item"' in b:
                if not in_copied and b'"type":"function_call"' not in b and b'"type":"custom_tool_call"' not in b:
                    continue                   # only a call can name a command
                d = line.obj()
                p = sdict(d, "payload") if d is not None else None
                if p is not None:
                    leaves(d)
                    if in_copied:
                        continue
                    t = sstr(p, "type")
                    if is_(t, "function_call") or is_(t, "custom_tool_call"):
                        if not in_replay:
                            name = sstr(p, "name")
                            if name is not None and canon(name) in ("exec_command", "shell", "shell_command", "local_shell", "exec", "request_user_input_async"):
                                raw_rows["calls: " + canon(name)] += 1
                            command = codex_command(p)
                            if command is not None:
                                out.note_codex_call(command[0], command[1] if command[1] is not None else cwd, cwd, False)
                            else:
                                for text in codex_named(p) or []:
                                    out.note_codex_call(text, cwd, cwd, True)
                    continue
            if in_copied and (b'"user_message"' in b or b'"UserMessage"' in b):
                d = line.obj()
                p = sdict(d, "payload") if d is not None else None
                if p is not None and b'"user_message"' in b and is_(sstr(p, "type"), "user_message"):
                    leaves(d)
                elif (p is not None and b'"UserMessage"' in b and is_(sstr(d, "type"), "event_msg")
                      and is_(sstr(p, "type"), "item_completed") and is_(sstr(sdict(p, "item") or {}, "type"), "UserMessage")):
                    leaves(d)
                continue
            if b"approval_request" in b and not in_copied and not in_replay:
                d = line.obj()
                p = sdict(d, "payload") if d is not None else None
                t = sstr(p, "type") if p is not None else None
                if t is not None and t.endswith("approval_request"):
                    raw_rows["approval records"] += 1
    except OSError:
        complete = False
        stats["unreadable files"] += 1
    stats["lines"] += index
    for key, k in raw_rows.items():
        raw.add(key, rid, k)
    rec = out.record("codex", rid, complete)
    if complete:
        counter_read = False
        for tb in reversed(token_counts):      # the last `token_count` whose payload carries an `info` object
            d = Line(tb).obj()
            p = sdict(d, "payload") if d is not None else None
            if p is not None and isinstance(p.get("info"), dict):
                counter_read = isinstance(p["info"].get("total_token_usage"), dict)
                break
        if counter_read and any(out.usage):
            rec.compaction_usage = tuple(out.usage)
    return rec, in_full


# ─── Counting records the way the harness does ────────────────────────────────────────────────────────────────────────

# `QuotaTrend.resetTolerance`: two limit records whose resets lie this close are one event.
RESET_TOLERANCE = 300


def limit_events(records):
    """`LimitEvent.build`: per agent and window, resets clustered within `RESET_TOLERANCE` of each cluster's first;
    a limit with no reset instant told apart by its text and the local day it was met."""
    dated, undated = collections.defaultdict(list), set()
    for r in records:
        for e in r.endings or []:
            if e.kind != "limit":
                continue
            group = r.agent + "|" + (e.window or "-")
            if e.resets_at is not None:
                dated[group].append(e.resets_at)
            else:
                day = datetime.fromtimestamp(e.at).replace(hour=0, minute=0, second=0, microsecond=0).timestamp() if e.at is not None else 0
                undated.add(group + "|" + (e.reset_text or "") + "|" + str(int(day)))
    for group in sorted(dated):   # a limit recorded only as a "usage limit" is the named window's event, not one more
        if not group.endswith("|usage"):
            continue
        agent = group[:-len("usage")]
        others = [g for g in sorted(dated) if g != group and g.startswith(agent)]
        kept = []
        for t in dated[group]:
            named = next((g for g in others if any(abs(u - t) <= RESET_TOLERANCE for u in dated[g])), None)
            if named is None:
                kept.append(t)
            else:
                dated[named].append(t)
        dated[group] = kept
    n = len(undated)
    for resets in dated.values():
        anchor = None
        for t in sorted(resets):
            if anchor is None or t - anchor > RESET_TOLERANCE:
                n += 1
                anchor = t
    return n


def aggregate(records):
    """The counts the lead's harness prints for a list of `SessionRecord`s, as a dict of numbers keyed by the app's words."""
    a = {"records": len(records), "records_with_endings": sum(1 for r in records if r.endings is not None)}
    by_kind, by_code, by_sentence, auto = C(), C(), C(), C()
    kind_records = collections.defaultdict(set)
    unresolved = 0
    for r in records:
        for e in r.endings or []:
            by_kind[e.kind] += 1
            kind_records[e.kind].add(r.id)
            by_code[e.code if e.code is not None else "-"] += 1
            by_sentence[e.sentence or "-"] += 1
            if e.kind == "limit" and e.resets_at is None:
                unresolved += 1
            if e.auto is not None:
                auto[e.auto] += 1
    a["endings"] = {"total": sum(by_kind.values()),
                    "records": len({r.id for r in records if r.endings}),
                    "by_kind": {k: {"count": by_kind[k], "records": len(kind_records[k])} for k in ENDING_KINDS if by_kind[k]},
                    "by_code": dict(sorted(by_code.items())), "by_sentence": dict(sorted(by_sentence.items()))}
    a["limit_events"] = limit_events(records)
    a["limit_endings_without_reset"] = unresolved
    a["auto_continue"] = dict(sorted(auto.items()))

    triples, kinds_denied, modes = C(), C(), C()
    approved, refused = C(), C()
    approved_records = refused_records = tally_records = denials = bypass = 0
    for r in records:
        if r.prompts is not None:
            decisions, denial_results, denial_kinds, ap, rf = r.prompts
            tally_records += 1
            denials += denial_results
            triples.update(decisions)
            kinds_denied.update(denial_kinds)
            approved.update(ap)
            refused.update(rf)
            approved_records += bool(ap)
            refused_records += bool(rf)
        for m in r.modes or []:
            modes[m] += 1
        if r.modes is not None and "bypassPermissions" in r.modes:
            bypass += 1
    a["prompts"] = {"records_with_tally": tally_records, "decisions_total": sum(triples.values()),
                    "decisions": dict(triples.most_common()), "denial_results": denials,
                    "denial_kinds": dict(kinds_denied.most_common())}
    a["modes"] = dict(sorted(modes.items()))
    a["bypass_records"] = bypass
    a["prefixes"] = {"approved": {"distinct": len(approved), "approvals": sum(approved.values()), "records": approved_records},
                     "refused": {"distinct": len(refused), "refusals": sum(refused.values()), "records": refused_records}}

    kinds, places, allowers = C(), C(), C()
    kind_records = collections.defaultdict(set)
    notes = named = capped = 0
    for r in records:
        for k, v in (r.counts or {}).items():
            kinds[k] += v
            kind_records[k].add(r.id)
        notes += len(r.notes or [])
        named += sum(1 for n in r.notes or [] if n[3])
        capped += len(r.notes or []) >= NOTE_LIMIT
        for n in r.notes or []:
            for p in n[1]:
                places[p] += 1
            allowers[n[2] or "-"] += 1
    a["commands"] = {"kinds": {k: {"calls": kinds[k], "records": len(kind_records[k])} for k in KINDS if kinds[k]},
                     "calls": sum(kinds.values()), "notes": notes, "named_notes": named, "records_at_cap": capped,
                     "places": {p: places[p] for p in PLACES if places[p]}, "allowers": dict(allowers.most_common())}

    compactions = [c for r in records for c in r.compactions or []]
    durations = sorted(int(c[1] / 1000) for c in compactions if c[1] is not None)
    a["compactions"] = {"count": len(compactions), "records": sum(1 for r in records if r.compactions),
                        "triggers": dict(C(c[0] or "-" for c in compactions)), "durations_s": durations}
    with_api = [r for r in records if r.api_ms is not None]
    retry_ms = sum(max(0.0, r.api_ms - (r.api_clean_ms or 0.0)) for r in with_api)
    a["lost_time"] = {"records_with_api_time": len(with_api), "retry_seconds": int(retry_ms / 1000),
                      "records_with_retries": sum(1 for r in with_api if r.api_clean_ms is not None and r.api_ms - r.api_clean_ms >= 1000)}
    a["cost_state"] = {"lines_added": sum(r.lines_added for r in records if r.lines_added is not None),
                       "lines_removed": sum(r.lines_removed for r in records if r.lines_removed is not None),
                       "web_searches": sum(r.web for r in records if r.web is not None),
                       "records_unknown_cost": sum(1 for r in records if r.unknown_cost is True)}
    deferred = [r.deferred for r in records if r.deferred is not None]
    a["deferred_tools"] = {"records": len(deferred), "sent_names": sum(len(d[0]) for d in deferred),
                           "deferred_names": sum(len(d[1]) for d in deferred)}
    usage = [r.compaction_usage for r in records if r.compaction_usage is not None]
    a["compaction_usage"] = {"records": len(usage), "input": sum(u[0] for u in usage), "cached": sum(u[2] for u in usage),
                             "output": sum(u[1] for u in usage), "reasoning": sum(u[3] for u in usage)}
    return a


# ─── Output ───────────────────────────────────────────────────────────────────────────────────────────────────────────

def _n(v):
    return "{:,}".format(v)


def _items(d, label=None):
    return " · ".join("%s %s" % (label.get(k, k) if label else k, _n(v)) for k, v in d.items()) or "none"


def _report(a, agent):
    p = print
    e = a["endings"]
    p("  Why it stopped — %s ended turns in %s records" % (_n(e["total"]), _n(e["records"])))
    if e["by_kind"]:
        p("    by kind (turns in records): " + " · ".join("%s %s in %s" % (ENDING_LABEL[k], _n(v["count"]), _n(v["records"]))
                                                       for k, v in e["by_kind"].items()))
        p("    by the agent's own word: " + _items(e["by_code"]))
        p("    by sentence: " + _items(e["by_sentence"]))
    p("    limit events (one per window and reset, within 5 min): %s · limit turns without a reset: %s"
      % (_n(a["limit_events"]), _n(a["limit_endings_without_reset"])))
    if agent == "claude":
        p("    continue-at-reset, as kept on the limit before it: " + _items(a["auto_continue"]))
        pr = a["prompts"]
        p("  What it asked — %s decisions in %s records with a tally" % (_n(pr["decisions_total"]), _n(pr["records_with_tally"])))
        if pr["decisions"]:
            p("    decision|source|reasonType: " + _items(pr["decisions"]))
        p("    tool results carrying a denial sentence: %s · Claude Code's denial kinds: %s"
          % (_n(pr["denial_results"]), _items(pr["denial_kinds"])))
        p("    permission modes (records naming each): %s · records with bypassPermissions: %s"
          % (_items(a["modes"]), _n(a["bypass_records"])))
        ap, rf = a["prefixes"]["approved"], a["prefixes"]["refused"]
        p("    prompt prefixes: approved %s distinct, %s approvals in %s records · refused %s distinct, %s refusals in %s records"
          % (_n(ap["distinct"]), _n(ap["approvals"]), _n(ap["records"]), _n(rf["distinct"]), _n(rf["refusals"]), _n(rf["records"])))
    cm = a["commands"]
    p("  What it ran — %s calls of a listed kind" % _n(cm["calls"]))
    if cm["kinds"]:
        p("    kinds (calls in records): " + " · ".join("%s %s in %s" % (KIND_LABEL[k], _n(v["calls"]), _n(v["records"]))
                                                     for k, v in cm["kinds"].items()))
    p("    notes %s (named in a tool input %s) · records at the %d-note cap %s"
      % (_n(cm["notes"]), _n(cm["named_notes"]), NOTE_LIMIT, _n(cm["records_at_cap"])))
    p("    places of targets: " + _items(cm["places"], PLACE_LABEL))
    p("    allowed by (decision|source|reasonType, - for none recorded): " + _items(cm["allowers"]))
    co = a["compactions"]
    d = co["durations_s"]
    span = ""
    if d:
        span = " · durations %s–%s s, median %s s" % (_n(d[0]), _n(d[-1]), _n(d[len(d) // 2]))
    p("  Lost time — %s compactions in %s records%s" % (_n(co["count"]), _n(co["records"]), span))
    if agent == "claude":
        lt, cs, dt = a["lost_time"], a["cost_state"], a["deferred_tools"]
        p("    retries %s s in %s records with API time (%s records with a second or more)"
          % (_n(lt["retry_seconds"]), _n(lt["records_with_api_time"]), _n(lt["records_with_retries"])))
        p("  Also in cost-state: lines +%s / -%s · web searches %s · records Claude Code could not price %s"
          % (_n(cs["lines_added"]), _n(cs["lines_removed"]), _n(cs["web_searches"]), _n(cs["records_unknown_cost"])))
        p("  Tools deferred before the first request: %s records · %s names sent in full · %s deferred"
          % (_n(dt["records"]), _n(dt["sent_names"]), _n(dt["deferred_names"])))
    else:
        u = a["compaction_usage"]
        p("    compaction requests' own usage: %s records · input %s (cached %s) · output %s · reasoning %s"
          % (_n(u["records"]), _n(u["input"]), _n(u["cached"]), _n(u["output"]), _n(u["reasoning"])))


def _raw(t):
    return {k: {"count": v, "records": len(t.sessions[k])} for k, v in sorted(t.c.items())}


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--home", help="read <home>/.claude and <home>/.codex (default: CLAUDE_CONFIG_DIR, CODEX_HOME, ~)")
    ap.add_argument("--days", type=int, default=None, help="window for both agents (default: Claude Code 60, Codex 30)")
    ap.add_argument("--json", action="store_true", help="print the counts as one JSON object")
    ap.add_argument("--targets-home", default=os.path.expanduser("~"),
                    help="the home folder `~` and $HOME stand for when targets are placed (the app uses your own)")
    args = ap.parse_args()
    if args.home:
        claude_root = os.path.join(args.home, ".claude")
        codex_root = os.path.join(args.home, ".codex")
    else:
        claude_root = os.path.expanduser(os.environ.get("CLAUDE_CONFIG_DIR") or "~/.claude")
        codex_root = os.path.expanduser(os.environ.get("CODEX_HOME") or "~/.codex")
    claude_days = max(1, args.days) if args.days is not None else 60
    codex_days = max(1, args.days) if args.days is not None else 30
    now = time.time()
    home = args.targets_home

    stats = C()
    raw = Tally()
    top, kids = claude_files(os.path.join(claude_root, "projects"), now - claude_days * 86_400)
    claude = []
    for path, parent in top + kids:
        r = read_claude(path, parent, home, raw, stats)
        if r is not None:
            claude.append(r)
    claude_out = {"days": claude_days, "transcripts": len(top), "spawned_runs": len(kids), "lines": stats["lines"],
                  "unreadable_files": stats["unreadable files"], "counts": aggregate(claude), "outside_categories": _raw(raw)}

    cstats = C()
    craw = Tally()
    rollouts = codex_files(codex_root, now - codex_days * 86_400)
    every, app = [], []
    for path, _ in rollouts:
        rec, in_full = read_codex(path, home, craw, cstats, now)
        every.append(rec)
        app.append(rec if in_full else Record("codex", rec.id))
    codex_out = {"days": codex_days, "rollouts": len(rollouts), "archived": sum(1 for _, a in rollouts if a),
                 "lines": cstats["lines"], "unreadable_files": cstats["unreadable files"],
                 "read_in_full": sum(1 for r in app if r.endings is not None),
                 "read_in_full_rule": {"under_bytes": FULL_READ_BYTES, "modified_within_days": FULL_READ_DAYS},
                 "every_rollout": aggregate(every), "app": aggregate(app), "outside_categories": _raw(craw)}

    if args.json:
        json.dump({"probe": "tools/record_probe.py", "mirrors": "Herdway readers of 2026-10-09", "claude": claude_out,
                   "codex": codex_out}, sys.stdout, indent=1)
        print()
        return

    print("Claude Code · last %d days · %s transcripts and %s spawned runs · %s lines (%s files unreadable)"
          % (claude_days, _n(len(top)), _n(len(kids)), _n(stats["lines"]), _n(stats["unreadable files"])))
    _report(claude_out["counts"], "claude")
    print("  Outside the app's categories: " + " · ".join("%s %s in %s" % (k, _n(v["count"]), _n(v["records"]))
                                                       for k, v in claude_out["outside_categories"].items()))
    print()
    print("Codex · last %d days · %s rollouts (%s archived) · %s lines (%s files unreadable)"
          % (codex_days, _n(len(rollouts)), _n(codex_out["archived"]), _n(cstats["lines"]), _n(cstats["unreadable files"])))
    print("  Every rollout in the window, each read in full:")
    _report(codex_out["every_rollout"], "codex")
    print("  The app's own counts — the %s rollouts it reads in full (under 60 MB, modified in the last 14 days; the"
          " app asks Codex's database when a thread was updated, this script the file's modification time):"
          % _n(codex_out["read_in_full"]))
    _report(codex_out["app"], "codex")
    print("  Outside the app's categories (every rollout): " + " · ".join(
        "%s %s in %s" % (k, _n(v["count"]), _n(v["records"])) for k, v in codex_out["outside_categories"].items()))


if __name__ == "__main__":
    main()
