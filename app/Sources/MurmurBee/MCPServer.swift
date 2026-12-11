import Foundation

/// `MurmurBee --mcp`: a read-only Model Context Protocol server on stdin/stdout, for Claude, Codex and other
/// assistants the user connects themselves (docs/superpowers/specs/2026-12-10-mcp-server-design.md). JSON-RPC 2.0,
/// one message per line. It only reads MurmurBee's own history, which needs no macOS permission, so unlike the
/// debug-only test modes it is safe in a release build.
enum MCPServer {
    static let versions = ["2025-06-18", "2025-03-26"]
    static let offMessage = "Reading MurmurBee from an assistant is turned off. Turn it on in MurmurBee > Settings > "
        + "Privacy > Connect an assistant."

    /// The Settings switch, read fresh on every call so turning it off takes effect without reconnecting.
    static var allowed: Bool { UserDefaults.standard.object(forKey: "assistantsCanRead") as? Bool ?? true }

    static func run(library: MCPLibrary = MCPLibrary()) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if let reply = handle(line, library: library) { print(reply) }
        }
        exit(0)
    }

    /// One incoming line to one reply line; nil for notifications, which get no reply.
    static func handle(_ line: String, library: MCPLibrary, allowed: Bool = MCPServer.allowed) -> String? {
        guard let data = line.data(using: .utf8), let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return encode(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]]) }
        guard let id = msg["id"], !(id is NSNull) else { return nil }
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            result = ["protocolVersion": versions.contains(asked) ? asked : versions[0],
                      "capabilities": ["tools": ["listChanged": false]],
                      "serverInfo": ["name": "murmurbee", "title": "MurmurBee",
                                     "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"],
                      "instructions": "Read-only access to the user's MurmurBee meetings (notes, transcripts, action items) "
                          + "and dictation history, kept on their Mac. Use list_meetings or search to find a meeting's id, "
                          + "then get_meeting."]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": tools]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            guard tools.contains(where: { $0["name"] as? String == name }) else {
                return encode(["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Unknown tool: \(name)"]])
            }
            let (text, isError) = allowed ? call(name, args, library) : (offMessage, true)
            result = ["content": [["type": "text", "text": text]], "isError": isError]
        default:
            return encode(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
        return encode(["jsonrpc": "2.0", "id": id, "result": result])
    }

    // MARK: Tools

    private static func call(_ name: String, _ a: [String: Any], _ lib: MCPLibrary) -> (String, Bool) {
        let since = date(a["since"]), until = date(a["until"], endOfDay: true)
        let person = a["person"] as? String
        switch name {
        case "list_meetings":
            return (lib.listMeetings(since: since, until: until, person: person, limit: int(a["limit"]) ?? 20), false)
        case "get_meeting":
            guard let id = int(a["id"]) else { return ("Give a meeting id (from list_meetings or search).", true) }
            guard let text = lib.meeting(id: Int64(id), transcript: a["include_transcript"] as? Bool ?? false)
            else { return ("No meeting with id \(id).", true) }
            return (text, false)
        case "list_action_items":
            return (lib.actionItems(since: since, until: until, person: person), false)
        case "search":
            let scope = a["in"] as? String ?? "all"
            return (lib.search(a["query"] as? String ?? "", scope: ["meetings", "dictations"].contains(scope) ? scope : "all",
                               limit: int(a["limit"]) ?? 20), false)
        default:
            return ("Unknown tool: \(name)", true)
        }
    }

    private static let dateNote = "ISO date, e.g. 2026-12-01"
    nonisolated(unsafe) static let tools: [[String: Any]] = [
        tool("list_meetings", "List meetings",
             "The user's recorded meetings, newest first: id, title, date, length, people and how many action items.",
             ["since": ["type": "string", "description": "Only meetings on or after this date (\(dateNote))"],
              "until": ["type": "string", "description": "Only meetings on or before this date (\(dateNote))"],
              "person": ["type": "string", "description": "Only meetings with this person (a name, or part of one)"],
              "limit": ["type": "integer", "description": "How many, 1 to 100 (default 20)"]]),
        tool("get_meeting", "Read a meeting",
             "One meeting's notes (summary, notes, decisions, action items, and what the user typed), optionally with the full transcript.",
             ["id": ["type": "integer", "description": "The meeting id, from list_meetings or search"],
              "include_transcript": ["type": "boolean", "description": "Add the full transcript (long; default false)"]],
             required: ["id"]),
        tool("list_action_items", "List action items",
             "Action items from the notes of every meeting, grouped by meeting, newest first.",
             ["since": ["type": "string", "description": "Only meetings on or after this date (\(dateNote))"],
              "until": ["type": "string", "description": "Only meetings on or before this date (\(dateNote))"],
              "person": ["type": "string", "description": "Only meetings with this person"]]),
        tool("search", "Search meetings and dictations",
             "Find words in meeting titles, notes and transcripts, and in what the user has dictated.",
             ["query": ["type": "string", "description": "Words to look for"],
              "in": ["type": "string", "enum": ["all", "meetings", "dictations"], "description": "Where to look (default all)"],
              "limit": ["type": "integer", "description": "Most results of each kind, 1 to 100 (default 20)"]],
             required: ["query"]),
    ]

    private static func tool(_ name: String, _ title: String, _ description: String, _ properties: [String: Any],
                             required: [String] = []) -> [String: Any] {
        ["name": name, "title": title, "description": description,
         "inputSchema": ["type": "object", "properties": properties, "required": required] as [String: Any],
         "annotations": ["title": title, "readOnlyHint": true, "openWorldHint": false]]
    }

    // MARK: Helpers

    private static func encode(_ obj: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}"#
        }
        return String(decoding: d, as: UTF8.self)
    }

    private static func int(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    /// A date or a full timestamp; a bare `until` date means the end of that day.
    private static func date(_ v: Any?, endOfDay: Bool = false) -> Date? {
        guard let s = (v as? String)?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if let d = ISO8601DateFormatter().date(from: s) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        guard let day = f.date(from: s) else { return nil }
        return endOfDay ? Calendar.current.date(byAdding: DateComponents(day: 1, second: -1), to: day) : day
    }
}
