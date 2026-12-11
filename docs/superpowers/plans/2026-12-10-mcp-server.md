# MurmurBee MCP server Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `MurmurBee --mcp`, a read-only stdio MCP server over the user's meetings and dictations.

**Architecture:** A CLI mode at the top of `main.swift` hands stdin/stdout to `MCPServer` (JSON-RPC 2.0, one message
per line). `MCPLibrary` opens `history.sqlite` read-only per call and renders Markdown answers. A Settings switch
(UserDefaults `assistantsCanRead`, default true) gates every tool call. The project has no XCTest target; checks are a
debug-only CLI mode, as with `--probe-test`.

**Tech Stack:** Swift 6, SQLite3 C API, Foundation `JSONSerialization`, SwiftUI for Settings.

**Spec:** `docs/superpowers/specs/2026-12-10-mcp-server-design.md`

## Global Constraints

- Read-only: `sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)`, `sqlite3_busy_timeout(db, 2000)`, a new connection per tool call.
- The `--mcp` branch runs before the single-instance check and `NSApplication`; it never touches the mic, audio, Accessibility, models, Sparkle or hotkeys.
- stdout carries only JSON-RPC lines; diagnostics go to stderr.
- Protocol versions supported: `2025-06-18`, `2025-03-26`; echo the client's if supported, else `2025-06-18`.
- Dictations expose only final text (`COALESCE(NULLIF(cleaned_text,''), asr_text)`), app name and time. Never `before_cursor`, `selected_text`, `window_title`, `url`, `field_after`, `field_later`, `edited_text`.
- Only meetings with status `ready`.
- Every tool has `annotations: {readOnlyHint: true}`.
- Switch off → tool result `isError: true`, text "Reading MurmurBee from an assistant is turned off. Turn it on in MurmurBee > Settings > Privacy > Connect an assistant."

## Review Focus

- Database missing (fresh install): tools answer "No meetings yet." rather than an error.
- App writing while the server reads (WAL): reads still succeed (read-only connection, busy timeout).
- Unknown meeting id or a non-ready meeting: "No meeting with id N." with `isError: true`.
- Malformed JSON line or unknown method: JSON-RPC error `-32700` / `-32601`, and the server keeps running.
- Notes with no "## Action items" section, or a "None" bullet: contributes no items.

---

### Task 1: MCPLibrary (read-only data and rendering)

**Files:** Create `app/Sources/MurmurBee/MCPLibrary.swift`

**Interfaces (produces):**
- `struct MCPLibrary { init(path: String = Store.directory.appendingPathComponent("history.sqlite").path) }`
- `func listMeetings(since: Date?, until: Date?, person: String?, limit: Int) -> String`
- `func meeting(id: Int64, transcript: Bool) -> String?` (nil = not found or not ready)
- `func actionItems(since: Date?, until: Date?, person: String?) -> String`
- `func search(_ query: String, scope: String, limit: Int) -> String` (scope `meetings` | `dictations` | `all`)
- `static func people(in transcript: String) -> [String]` (labels of `[mm:ss] Name:` lines, first-seen order)
- `static func actionItems(in notes: String) -> [String]` (bullets under `## Action items` until the next `## `; drops "None"-like bullets)

### Task 2: MCPServer (protocol) and the `--mcp` mode

**Files:** Create `app/Sources/MurmurBee/MCPServer.swift`; modify `main.swift` (branch after `--train-test`).

**Interfaces (produces):**
- `enum MCPServer { static func run(library: MCPLibrary) -> Never; static func handle(_ line: String, library: MCPLibrary) -> String? }`
- Methods: `initialize`, `ping`, `tools/list`, `tools/call`; notifications (no `id`) get no reply.
- Tools: `list_meetings`, `get_meeting`, `list_action_items`, `search`, input schemas per the spec.

### Task 3: Settings switch and "Connect an assistant" section

**Files:** modify `Settings.swift` (`assistantsCanRead`, default true), `Windows.swift` (PrivacyTab section with the
switch, three copy rows for Claude Code, Codex and the JSON snippet, and the privacy note from the spec).

### Task 4: Checks

**Files:** modify `main.swift` (`#if DEBUG` `--mcp-check <db>`): builds a temp database with two ready meetings, one
recording meeting and two dictations (one with `before_cursor` "SECRET"), then sends initialize, tools/list, each tool,
a bad id, a malformed line and an unknown method through `MCPServer.handle`, and asserts: 4 tools listed; the recording
meeting never appears; "SECRET" never appears; action items parsed (2 items); errors as in Review Focus. Prints PASS/FAIL.
Then a real-data run: pipe initialize + `list_action_items` to `MurmurBee --mcp` and check the output by eye.
