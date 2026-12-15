# MurmurBee MCP server (read-only), design

10 Dec 2026. Status: approved by Kai (on by default).

## Why

People want to ask Claude, Codex or another assistant about their past meetings ("what did I agree with Robin last
week?") and pull out action items, without copying notes by hand. MurmurBee already has everything on the Mac; this
lets an assistant the user chooses read it.

## Goals

- An assistant connected over MCP can list, search and read meetings, and list action items across meetings.
- It can search past dictations by what was said.
- Setting it up takes one copied command (Claude Code, Codex) or one pasted snippet (Claude Desktop).

## Non-goals (for now)

- Changing anything: no renaming, grouping, deleting or editing notes. Groups are a separate app feature, later.
- Controlling recording or dictation.
- A network server (HTTP/SSE), or anything that runs when no assistant is connected.

## Anti-goals (a failure even if it works)

- Sending an assistant text from other apps that MurmurBee keeps for its own use: the text around the cursor, selected
  text, window titles, page addresses, the field before and after a dictation.
- Any path from this mode to the microphone, system audio, Accessibility or the models.
- Corrupting or locking the database while the app is writing to it.
- Users connecting it without knowing that what the assistant reads goes to that assistant's company.

## Approaches

1. **Hidden mode of the app executable, `MurmurBee --mcp`, protocol written by hand in Swift. Chosen.** Nothing extra
   to install, updates with the app through Sparkle, never out of step with the database. The MCP surface needed is
   small (initialize, ping, tools/list, tools/call), so no new package.
2. A separate small helper executable in the bundle: starts faster and holds no mic code, but needs the database code
   moved into a shared module and a second executable in the build and signing scripts. More work for no visible gain.
3. A Python or Node script: needs a runtime most users don't have and breaks when the schema changes. Ruled out.

## Design

### The mode

- `MurmurBee --mcp` is handled at the top of `main.swift`, next to `--train-personal`, before the single-instance
  check, `NSApplication`, hotkeys, Sparkle or any model code. It is in release builds. That is safe because it reads
  only MurmurBee's own database, which needs no macOS permission (unlike the debug-only test modes, which use the
  mic and Accessibility).
- Newline-delimited JSON-RPC 2.0 on stdin/stdout. stdout carries protocol messages only; anything else goes to stderr.
  Exits when stdin closes.
- Opens `history.sqlite` read-only (`SQLITE_OPEN_READONLY`) with a busy timeout, a fresh connection per tool call,
  so it sees the app's latest writes and never holds a lock.
- Protocol version: answers with the client's requested version if supported (2025-06-18, 2025-03-26), else the
  newest it supports. Declares the `tools` capability only. Every tool is marked `readOnlyHint: true`.

### On by default, with a switch to turn it off (Kai's call)

A switch in Settings, "Let assistants read my meetings and dictations", on by default. Nothing is read until the user
connects an assistant themselves, which already takes a deliberate step. When the switch is off, `--mcp` still
starts, but every tool call returns a plain error saying it's turned off in MurmurBee's Settings.

### Tools

| Tool | Input | Returns |
|---|---|---|
| `list_meetings` | `since`, `until` (ISO dates, optional), `person` (optional), `limit` (default 20, max 100) | id, title, date, length, people (speaker names in the transcript, plus "you"), how many action items; newest first |
| `get_meeting` | `id`, `include_transcript` (default false) | title, date, length, people, the full notes (the model's notes, then what the user typed), and the transcript when asked |
| `list_action_items` | `since`, `until`, `person` (all optional) | each item from the notes' "## Action items" section, with its meeting's id, title and date; newest meeting first |
| `search` | `query`, `in` (`meetings`, `dictations` or `all`; default `all`), `limit` (default 20) | matching meetings (id, title, date, a short snippet around the match) and dictations (text, app name, time) |

- Only meetings whose status is `ready` are listed; one still recording or being processed is left out.
- From a dictation, only the final text (edited, else cleaned, else raw), the app name and the time are exposed.
- Results are plain text (Markdown) that reads well to a model, with ids so it can follow up.

### Setup in Settings

A "Connect an assistant" section with the switch, then:

- Claude Code: `claude mcp add murmurbee -- "<path>" --mcp`, with a Copy button.
- Codex: `codex mcp add murmurbee -- "<path>" --mcp`, with a Copy button.
- Claude Desktop, Cursor and others: the JSON snippet to paste into their MCP settings, with a Copy button.
- `<path>` is the running app's own executable, so it works from `~/Applications` too.
- The note, near the switch: "Whatever the assistant reads from MurmurBee is sent to the company that runs it.
  MurmurBee itself still sends nothing."

### Checks

- A debug-only check (`--mcp-check`) that starts the server on a pipe, sends initialize, tools/list and each tool,
  and checks the answers on a copy of the database.
- Action items are parsed from the meetings in the real database, and the count compared with the notes by eye.
- Connected for real to Claude Code (with Kai's OK, since it changes his Claude config), asking "what are my open
  action items from this week?".

## Left to the builder

Snippet length and search ranking (plain `LIKE` matching is fine to start), exact wording in Settings within the note
above, and whether `people` comes from transcript labels or the renamed speaker names (use whatever the meeting view
shows).
