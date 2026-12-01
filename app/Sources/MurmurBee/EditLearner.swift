import AppKit

/// Learns from what the user changes after a paste: finds the inserted span in the field's later contents,
/// diffs it word by word, and turns name corrections ("Priyanca" → "Priyanka") into dictionary entries.
/// Swift port of scripts/learn.py, run live so corrections take effect on the next dictation.
enum EditLearner {
    /// The inserted text as it reads now, located by the unchanged text around it right after pasting.
    static func editedSpan(inserted: String, after: String, later: String) -> String? {
        guard let r = after.range(of: inserted) else { return nil }
        let prefix = String(after[..<r.lowerBound].suffix(40))
        let suffix = String(after[r.upperBound...].prefix(40))
        var start = later.startIndex
        if !prefix.isEmpty {
            guard let p = later.range(of: prefix) else { return nil }
            start = p.upperBound
        }
        var end = later.endIndex
        if !suffix.isEmpty {
            guard let s = later.range(of: suffix, range: start..<later.endIndex) else { return nil }
            end = s.lowerBound
        }
        let span = String(later[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return resembles(inserted, span) ? span : nil
    }

    /// An edit keeps most of the dictated words. Without this, a chat box that's emptied by sending (where the
    /// dictation was the whole field, so there's no surrounding text to anchor on) reads as "edited to nothing".
    static func resembles(_ inserted: String, _ span: String) -> Bool {
        let x = inserted.split(whereSeparator: \.isWhitespace), y = span.split(whereSeparator: \.isWhitespace)
        guard !x.isEmpty, !y.isEmpty, x.count < 400, y.count < 400 else { return false }
        var dp = Array(repeating: Array(repeating: 0, count: y.count + 1), count: x.count + 1)
        for i in stride(from: x.count - 1, through: 0, by: -1) {
            for j in stride(from: y.count - 1, through: 0, by: -1) {
                dp[i][j] = x[i] == y[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        let kept = Double(dp[0][0])
        if x.count <= 3 { return kept >= Double(x.count - 1) && y.count <= x.count + 2 }
        return kept / Double(x.count) >= 0.5 && kept / Double(y.count) >= 0.5
    }

    /// Word-level replacements of one or two words, via a small LCS alignment.
    static func replacements(_ a: String, _ b: String) -> [(String, String)] {
        let x = a.split(whereSeparator: \.isWhitespace).map(String.init)
        let y = b.split(whereSeparator: \.isWhitespace).map(String.init)
        guard x.count < 400, y.count < 400 else { return [] }
        var dp = Array(repeating: Array(repeating: 0, count: y.count + 1), count: x.count + 1)
        for i in stride(from: x.count - 1, through: 0, by: -1) {
            for j in stride(from: y.count - 1, through: 0, by: -1) {
                dp[i][j] = x[i] == y[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var out: [(String, String)] = []
        var i = 0, j = 0
        while i < x.count || j < y.count {
            if i < x.count, j < y.count, x[i] == y[j] { i += 1; j += 1; continue }
            let (si, sj) = (i, j)
            while i < x.count || j < y.count {
                if i < x.count, j < y.count, x[i] == y[j] { break }
                if j < y.count, i == x.count || dp[i][j + 1] >= dp[i + 1][j] { j += 1 } else { i += 1 }
            }
            if i - si >= 1, i - si <= 2, j - sj >= 1, j - sj <= 2 {
                out.append((x[si..<i].joined(separator: " "), y[sj..<j].joined(separator: " ")))
            }
        }
        return out
    }

    /// Terms worth remembering: the replacement differs from the original, sounds alike, and is a name or other
    /// unusual word (capitalised, or not in the system dictionary, like "kubectl"). Ordinary words are skipped so
    /// grammar fixes ("their" → "there") don't fill the dictionary.
    @MainActor
    static func learnedTerms(inserted: String, edited: String, known: Set<String>) -> [String] {
        let strip = CharacterSet.punctuationCharacters.union(.whitespaces)
        var terms: [String] = []
        for (old, new) in replacements(inserted, edited) {
            let o = old.trimmingCharacters(in: strip), n = new.trimmingCharacters(in: strip)
            guard let first = n.first, first.isUppercase || unusual(n), n.count >= 3, o.lowercased() != n.lowercased(),
                  !known.contains(n), !terms.contains(n),
                  Vocabulary.similarity(o.lowercased(), n.lowercased()) >= 0.5 else { continue }
            terms.append(n)
        }
        return terms
    }

    @MainActor
    static func unusual(_ word: String) -> Bool {
        if word.contains(where: { $0.isNumber || $0.isUppercase }) { return true }
        return NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: "en",
                                                   wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location != NSNotFound
    }

    /// Watch a field for a minute after pasting (four times a second). Corrected names are learned the moment the
    /// caret leaves the edit (see `finished`), when the field is sent, or after 4 s still. It used to wait for 6 s
    /// of stillness every time, which felt like nothing happened. Returns the edited field and span once the edit settles or
    /// the field is sent or cleared, or nil if the dictation wasn't changed.
    @MainActor
    static func watch(_ field: AXUIElement, inserted: String, after: String,
                      learned: @MainActor ([String]) -> Void) async -> (later: String, span: String)? {
        await watch(read: { (Inserter.value(field), caret(field)) }, inserted: inserted, after: after, learned: learned)
    }

    /// The same, reading the field's text and caret through `read` (so it can be replayed in a check).
    @MainActor
    static func watch(read: @MainActor () -> (text: String?, caret: Int?), inserted: String, after: String,
                      learned: @MainActor ([String]) -> Void) async -> (later: String, span: String)? {
        var known = Set(Vocabulary.dictionary())
        func learn(from text: String, caret: Int?, still: TimeInterval) {
            guard let span = editedSpan(inserted: inserted, after: after, later: text) else { return }
            guard finished(after: after, now: text, caret: caret) || still >= 4 else { return }
            let terms = learnedTerms(inserted: inserted, edited: span, known: known)
            guard !terms.isEmpty else { return }
            known.formUnion(terms)
            learned(terms)
        }
        var latest: String?
        var lastChange = Date()
        for _ in 0..<240 {
            try? await Task.sleep(for: .milliseconds(250))  // often enough to catch a fix made just before Enter
            let (text, caret) = read()
            guard let now = text else { break }
            guard editedSpan(inserted: inserted, after: after, later: now) != nil else { break }  // sent or cleared
            if now != (latest ?? after) { latest = now; lastChange = Date() }
            let still = Date().timeIntervalSince(lastChange)
            if let latest { learn(from: latest, caret: caret, still: still) }
            if latest != nil && still > 6 { break }  // edits have settled
        }
        guard let later = latest, let span = editedSpan(inserted: inserted, after: after, later: later),
              span != inserted else { return nil }
        learn(from: later, caret: nil, still: .infinity)  // sent or settled: anything still waiting is done
        return (later, span)
    }

    /// The caret's position in a field, in UTF-16 units, or nil when the app doesn't report it.
    static func caret(_ el: AXUIElement) -> Int? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &v) == .success,
              let value = v, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        return AXValueGetValue(value as! AXValue, .cfRange, &range) && range.length == 0 ? range.location : nil
    }

    /// The edit is finished once the caret has left everything changed since the paste (a click elsewhere, End,
    /// Enter). A typed space doesn't count: it only grows the changed stretch, so a two-word fix ("Priyanka
    /// Sharma") is learned whole and a half-typed "Priyan" isn't learned on the way to "Priyanka".
    /// Unknown caret: not finished (the caller waits).
    static func finished(after: String, now: String, caret: Int?) -> Bool {
        guard let caret else { return false }
        let a = Array(after.utf16), b = Array(now.utf16)
        var p = 0
        while p < a.count, p < b.count, a[p] == b[p] { p += 1 }
        var q = 0
        while q < a.count - p, q < b.count - p, a[a.count - 1 - q] == b[b.count - 1 - q] { q += 1 }
        return caret < p || caret > b.count - q + 1
    }

    /// Append auto-learned terms to the dictionary file, tagged so the Dictionary tab can show them.
    static func addToDictionary(_ terms: [String]) {
        guard !terms.isEmpty else { return }
        let existing = (try? String(contentsOf: Vocabulary.file, encoding: .utf8)) ?? ""
        let text = existing + (existing.hasSuffix("\n") || existing.isEmpty ? "" : "\n")
            + terms.map { "\($0)  # auto" }.joined(separator: "\n") + "\n"
        try? text.write(to: Vocabulary.file, atomically: true, encoding: .utf8)
    }
}
