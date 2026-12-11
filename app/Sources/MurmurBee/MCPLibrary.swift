import Foundation
import SQLite3

/// What `MurmurBee --mcp` can read (docs/superpowers/specs/2026-12-10-mcp-server-design.md): finished meetings, and
/// the final text of dictations. Opens the history read-only, a fresh connection per call, so it sees the app's latest
/// writes and never holds a lock. It must never read the context MurmurBee keeps from other apps (the text around
/// the cursor, selected text, window titles, page addresses), so those columns are never selected here.
struct MCPLibrary: Sendable {
    let path: String

    init(path: String = Store.directory.appendingPathComponent("history.sqlite").path) { self.path = path }

    // MARK: Tools

    func listMeetings(since: Date?, until: Date?, person: String?, limit: Int) -> String {
        let found = meetings(since: since, until: until, person: person).prefix(max(1, min(limit, 100)))
        guard !found.isEmpty else { return "No meetings found." }
        return found.map { m in
            let people = Self.people(in: m.transcript)
            let items = Self.actionItems(in: m.notes).count
            return "- id \(m.id): \(m.title) (\(Self.when(m.date)), \(Self.length(m.durationS)))"
                + (people.isEmpty ? "" : "; people: \(people.joined(separator: ", "))")
                + "; \(items) action item\(items == 1 ? "" : "s")"
        }.joined(separator: "\n")
    }

    func meeting(id: Int64, transcript: Bool) -> String? {
        guard let m = meetings().first(where: { $0.id == id }) else { return nil }
        var out = "# \(m.title)\n\(Self.when(m.date)), \(Self.length(m.durationS))"
        let people = Self.people(in: m.transcript)
        if !people.isEmpty { out += "\nPeople: \(people.joined(separator: ", "))" }
        out += "\n\n" + (m.fullNotes.isEmpty ? "(No notes.)" : m.fullNotes)
        if transcript { out += "\n\n## Transcript\n" + (m.transcript.isEmpty ? "(No transcript.)" : m.transcript) }
        return out
    }

    func actionItems(since: Date?, until: Date?, person: String?) -> String {
        let blocks = meetings(since: since, until: until, person: person).compactMap { m -> String? in
            let items = Self.actionItems(in: m.notes)
            guard !items.isEmpty else { return nil }
            return "## \(m.title) (id \(m.id), \(Self.when(m.date)))\n" + items.map { "- \($0)" }.joined(separator: "\n")
        }
        return blocks.isEmpty ? "No action items found." : blocks.joined(separator: "\n\n")
    }

    func search(_ query: String, scope: String, limit: Int) -> String {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return "Give some words to search for." }
        let limit = max(1, min(limit, 100))
        var parts: [String] = []
        if scope != "dictations" {
            let hits = meetings().compactMap { m -> String? in
                for text in [m.title, m.fullNotes, m.transcript] {
                    if let s = Self.snippet(text, q) { return "- id \(m.id): \(m.title) (\(Self.when(m.date))): …\(s)…" }
                }
                return nil
            }.prefix(limit)
            parts.append("Meetings:\n" + (hits.isEmpty ? "(none)" : hits.joined(separator: "\n")))
        }
        if scope != "meetings" {
            let hits = dictations(matching: q, limit: limit).map { "- \(Self.when($0.date)), in \($0.app.isEmpty ? "an app" : $0.app): \($0.text)" }
            parts.append("Dictations:\n" + (hits.isEmpty ? "(none)" : hits.joined(separator: "\n")))
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: Parsing (static so the check can test them)

    /// The speaker labels of `[mm:ss] Name:` lines, in the order they first speak. Renaming a speaker rewrites
    /// these labels, so this is what the meeting view shows.
    static func people(in transcript: String) -> [String] {
        var seen: [String] = []
        for line in transcript.split(separator: "\n") {
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let rest = line[line.index(after: close)...].drop(while: { $0 == " " })
            guard let colon = rest.firstIndex(of: ":") else { continue }
            let name = rest[..<colon].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, name.count <= 40, !seen.contains(name) { seen.append(name) }
        }
        return seen
    }

    /// The bullets under "## Action items", up to the next heading. "None" and the like are not items.
    static func actionItems(in notes: String) -> [String] {
        var inside = false, items: [String] = []
        for raw in notes.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                inside = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces).lowercased() == "action items"
                continue
            }
            guard inside, let first = line.first, "-*•".contains(first) else { continue }
            let item = line.dropFirst().trimmingCharacters(in: .whitespaces)
            let bare = item.lowercased().trimmingCharacters(in: .punctuationCharacters)
            if item.isEmpty || ["none", "none noted", "no action items", "n/a"].contains(bare) { continue }
            items.append(item)
        }
        return items
    }

    // MARK: Reading

    private struct Dictation { let date: Date, app: String, text: String }

    /// Ready meetings, newest first, filtered by date and by a person named in the transcript or the title.
    private func meetings(since: Date? = nil, until: Date? = nil, person: String? = nil) -> [Meeting] {
        let who = person?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return read("""
            SELECT id, created_at, title, duration_s, typed, transcript, notes, you FROM meetings
            WHERE status = 'ready' ORDER BY id DESC
            """, bind: { _ in }) { s in
            Meeting(id: sqlite3_column_int64(s, 0), date: Self.iso.date(from: Self.text(s, 1)) ?? .distantPast,
                    title: Self.text(s, 2), durationS: sqlite3_column_double(s, 3), status: .ready,
                    typed: Self.text(s, 4), transcript: Self.text(s, 5), notes: Self.text(s, 6), you: Self.text(s, 7))
        }.filter { m in
            if let since, m.date < since { return false }
            if let until, m.date > until { return false }
            if !who.isEmpty, !m.title.lowercased().contains(who),
               !Self.people(in: m.transcript).contains(where: { $0.lowercased().contains(who) }) { return false }
            return true
        }
    }

    private func dictations(matching q: String, limit: Int) -> [Dictation] {
        read("""
            SELECT created_at, app_name, COALESCE(NULLIF(cleaned_text, ''), asr_text) AS t FROM dictations
            WHERE t LIKE ?1 ORDER BY id DESC LIMIT \(limit)
            """, bind: { s in sqlite3_bind_text(s, 1, "%\(q)%", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }) { s in
            Dictation(date: Self.iso.date(from: Self.text(s, 0)) ?? .distantPast, app: Self.text(s, 1), text: Self.text(s, 2))
        }
    }

    private func read<T>(_ sql: String, bind: (OpaquePointer?) -> Void, row: (OpaquePointer?) -> T) -> [T] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(db, 2000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(row(stmt)) }
        return out
    }

    // MARK: Formatting

    nonisolated(unsafe) private static let iso = ISO8601DateFormatter()
    private static func text(_ s: OpaquePointer?, _ i: Int32) -> String {
        sqlite3_column_text(s, i).map { String(cString: $0) } ?? ""
    }

    static func when(_ d: Date) -> String {
        d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year().hour().minute())
    }

    private static func length(_ s: Double) -> String { s >= 60 ? "\(Int(s / 60)) min" : "\(Int(s)) s" }

    /// About 60 characters either side of the first match, on one line.
    private static func snippet(_ text: String, _ q: String) -> String? {
        guard let r = text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let start = text.index(r.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(r.upperBound, offsetBy: 60, limitedBy: text.endIndex) ?? text.endIndex
        return text[start..<end].replacingOccurrences(of: "\n", with: " ")
    }
}
