#if DEBUG
import Foundation
import SQLite3

/// `MurmurBee --mcp-check`: runs the MCP server over a made-up history and checks what it says and never says.
enum MCPCheck {
    static func run() -> Bool {
        let path = NSTemporaryDirectory() + "mcp-check-\(getpid()).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        make(path)
        let lib = MCPLibrary(path: path)
        var failed = 0
        func expect(_ ok: Bool, _ what: String) { print(ok ? "ok    " : "FAIL  ", what); if !ok { failed += 1 } }
        func send(_ line: String, allowed: Bool = true) -> String { MCPServer.handle(line, library: lib, allowed: allowed) ?? "" }
        func call(_ tool: String, _ args: String = "{}", allowed: Bool = true) -> String {
            send(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(args)}}"#, allowed: allowed)
        }

        let ini = send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#)
        expect(ini.contains(#""protocolVersion":"2025-03-26""#) && ini.contains(#""tools""#), "initialize echoes a supported version")
        let newer = send(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2099-01-01"}}"#)
        expect(newer.contains(#""protocolVersion":"2025-06-18""#), "initialize offers its newest for an unknown version")
        expect(MCPServer.handle(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, library: lib) == nil, "notifications get no reply")
        expect(send(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#).contains(#""result":{}"#), "ping")
        let list = send(#"{"jsonrpc":"2.0","id":4,"method":"tools/list"}"#)
        expect(["list_meetings", "get_meeting", "list_action_items", "search"].allSatisfy { list.contains(#""name":"\#($0)""#) }
               && list.contains(#""readOnlyHint":true"#), "four read-only tools")

        let meetings = call("list_meetings")
        expect(meetings.contains("Launch plan") && meetings.contains("Pricing call"), "lists ready meetings")
        expect(!meetings.contains("Still recording"), "leaves out a meeting that is still recording")
        expect(meetings.contains("Robin") && meetings.contains("2 action items"), "people and action-item count")
        expect(call("list_meetings", #"{"person":"robin"}"#).contains("Launch plan") && !call("list_meetings", #"{"person":"robin"}"#).contains("Pricing call"), "filters by person")
        expect(call("list_meetings", #"{"since":"2026-12-05"}"#).contains("Pricing call") && !call("list_meetings", #"{"since":"2026-12-05"}"#).contains("Launch plan"), "filters by date")

        let one = call("get_meeting", #"{"id":1}"#)
        expect(one.contains("## Summary") && one.contains("Your notes") && !one.contains("## Transcript"), "get_meeting: notes, typed notes, no transcript by default")
        expect(call("get_meeting", #"{"id":1,"include_transcript":true}"#).contains("## Transcript"), "get_meeting: transcript when asked")
        expect(call("get_meeting", #"{"id":3}"#).contains(#""isError":true"#), "a recording meeting can't be read")
        expect(call("get_meeting", #"{"id":99}"#).contains("No meeting with id 99"), "unknown id")

        let items = call("list_action_items")
        expect(items.contains("Send the deck to Robin") && items.contains("Book the venue") && !items.contains("None"), "action items, without \"None\"")

        let found = call("search", #"{"query":"venue"}"#)
        expect(found.contains("Launch plan") && found.contains("Book the venue for Friday"), "search finds meetings and dictations")
        let all = [meetings, one, items, found, call("search", #"{"query":"Friday","in":"dictations"}"#),
                   call("get_meeting", #"{"id":1,"include_transcript":true}"#)].joined()
        expect(!all.contains("SECRET") && !all.contains("Private window") && !all.contains("example.com"),
               "never shows text, window titles or addresses from other apps")

        expect(call("list_meetings", allowed: false).contains("turned off"), "switched off: says where to turn it on")
        expect(send("{not json").contains("-32700"), "malformed line: parse error")
        expect(send(#"{"jsonrpc":"2.0","id":5,"method":"resources/list"}"#).contains("-32601"), "unknown method")
        expect(call("delete_meeting").contains("-32602"), "unknown tool")
        expect(MCPLibrary(path: "/nonexistent/x.sqlite").listMeetings(since: nil, until: nil, person: nil, limit: 20) == "No meetings found.",
               "no history yet")

        print(failed == 0 ? "PASS" : "FAIL (\(failed))")
        return failed == 0
    }

    private static func make(_ path: String) {
        var db: OpaquePointer?
        sqlite3_open(path, &db)
        defer { sqlite3_close(db) }
        let notes = "## Summary\nPlanning the launch.\n\n## Decisions\n- Launch on Friday\n\n## Action items\n- Send the deck to Robin\n- Book the venue\n"
        let notes2 = "## Summary\nPricing.\n\n## Action items\n- None\n"
        let transcript = "[00:01] Kai: Shall we book the venue?\n[00:04] Robin: Yes, and send me the deck."
        sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE meetings (id INTEGER PRIMARY KEY, created_at TEXT, title TEXT, duration_s REAL, status TEXT, typed TEXT,
              transcript TEXT, notes TEXT, problem TEXT, you TEXT, vocab TEXT);
            CREATE TABLE dictations (id INTEGER PRIMARY KEY, created_at TEXT, app_name TEXT, window_title TEXT, before_cursor TEXT,
              selected_text TEXT, url TEXT, asr_text TEXT, cleaned_text TEXT, edited_text TEXT, field_after TEXT, field_later TEXT);
            INSERT INTO meetings VALUES (1, '2026-12-01T10:00:00Z', 'Launch plan', 1800, 'ready', 'remember snacks',
              '\(transcript)', '\(notes)', '', 'Kai', '');
            INSERT INTO meetings VALUES (2, '2026-12-08T10:00:00Z', 'Pricing call', 600, 'ready', '', '[00:01] Kai: Hi.', '\(notes2)', '', 'Kai', '');
            INSERT INTO meetings VALUES (3, '2026-12-09T10:00:00Z', 'Still recording', 0, 'recording', '', '', '', '', '', '');
            INSERT INTO dictations VALUES (1, '2026-12-02T09:00:00Z', 'Slack', 'Private window', 'SECRET before', 'SECRET selected',
              'https://example.com', 'book the venue for friday', 'Book the venue for Friday.', 'SECRET edit', 'SECRET after', 'SECRET later');
            """, nil, nil, nil)
    }
}
#endif
