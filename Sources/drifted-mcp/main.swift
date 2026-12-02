import Foundation

// drifted-mcp — MCP server (stdio, JSON-RPC 2.0, one message per line) exposing drifted-host to agents.
// It holds no table state: every tool is a call to drifted-host's HTTP API.
// Env: DRIFTED_URL (default http://localhost:8765), DRIFTED_TOKEN or DRIFTED_TOKEN_FILE
//      (default ~/Library/Application Support/Drifted/token).

setvbuf(stdout, nil, _IOLBF, 0)
let env = ProcessInfo.processInfo.environment
let base = URL(string: env["DRIFTED_URL"] ?? "http://localhost:8765")!
let tokenFile = env["DRIFTED_TOKEN_FILE"]
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Drifted/token").path

func token() -> String {
    env["DRIFTED_TOKEN"] ?? ((try? String(contentsOfFile: tokenFile)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

struct ToolError: Error { var message: String }

/// Calls drifted-host; returns (status, body).
func call(_ method: String, _ path: String, json: Any? = nil) async throws -> (Int, Data) {
    var req = URLRequest(url: URL(string: path, relativeTo: base)!)
    req.httpMethod = method
    req.setValue("Bearer \(token())", forHTTPHeaderField: "Authorization")
    if let json { req.httpBody = try JSONSerialization.data(withJSONObject: json) }
    req.timeoutInterval = 180
    do {
        let (data, resp) = try await URLSession.shared.data(for: req)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    } catch {
        throw ToolError(message: "drifted-host isn't reachable at \(base.absoluteString) (\(error.localizedDescription)). Is it running?")
    }
}

// MARK: Tools

let drawingSchema: [String: Any] = [
    "name": ["type": "string", "description": "Short name for the drawing"],
    "xy": ["type": "array", "items": ["type": "array", "items": ["type": "number"], "minItems": 2, "maxItems": 2],
           "description": "The path as [x, y] points in table radii: the table is the unit disc, centre (0,0), +x right, +y up. The ball never lifts, so the whole path is drawn, including moves between shapes."],
    "points": ["type": "array", "items": ["type": "array", "items": ["type": "number"], "minItems": 2, "maxItems": 2],
               "description": "Alternative to xy: [theta, rho] polar points, theta in radians, rho 0 (centre) to 1 (rim)."],
    "thr": ["type": "string", "description": "Alternative: Sisyphus .thr text (\"theta rho\" per line)."],
]

func schema(_ props: [String: Any], required: [String] = []) -> [String: Any] {
    ["type": "object", "properties": props, "required": required]
}

let tools: [[String: Any]] = [
    ["name": "get_status", "description": "Connection, what the table is drawing, progress (0-1), light and mode settings, and any latched table alarms (fatal alarms stay listed until the table reboots). connection \"standby\" (a relay linking on demand) is fine: the relay takes the table when you send something, and the state shown is as of stateAt.",
     "inputSchema": schema([:])],
    ["name": "list_patterns", "description": "Pattern ids stored on the table, with names for ones drifted-host manages.", "inputSchema": schema([:])],
    ["name": "validate_pattern", "description": "Digital twin, no table needed: check a drawing without sending it. Returns issues (errors block sending; 'fixed' were repaired) and stats (points, length, estimated seconds to draw).",
     "inputSchema": schema(drawingSchema.merging(["clear": ["type": "string", "enum": ["none", "area", "full"]]]) { $1 })],
    ["name": "preview_pattern", "description": "Digital twin, no table needed: shows the drawing before anything moves. Returns two images: the sand as it should look afterwards (grooves as wide as the ball, so lines closer than about 0.07 merge, as on the table) and a route diagram (green start, red end; every connecting move is drawn too). Always look at both before show_pattern, and iterate until it reads well.",
     "inputSchema": schema(drawingSchema.merging(["clear": ["type": "string", "enum": ["none", "area", "full"]]]) { $1 })],
    ["name": "animate_pattern", "description": "Digital twin, no table needed: saves an animated GIF of the ball drawing it (a few seconds long), for showing the user before committing minutes of drawing time. Returns the file path and the real drawing time.",
     "inputSchema": schema(drawingSchema.merging([
        "clear": ["type": "string", "enum": ["none", "area", "full"]],
        "save_to": ["type": "string", "description": "File path for the .gif (default: ~/Downloads/<name>.gif)"],
        "seconds": ["type": "number", "description": "Animation length, default 6"],
     ]) { $1 })],
    ["name": "show_pattern", "description": "Draw something now. drifted-host validates, stores it in a managed slot (reusing one if it already holds the drawing) and starts it. clear='area' sweeps the sand under the drawing first so it reads cleanly (a few minutes); 'full' sweeps the whole table (~10 min).",
     "inputSchema": schema(drawingSchema.merging(["clear": ["type": "string", "enum": ["none", "area", "full"], "default": "none"]]) { $1 })],
    ["name": "save_pattern", "description": "Store a drawing permanently under a name (for playlists). Most callers want show_pattern instead.",
     "inputSchema": schema(drawingSchema, required: ["name"])],
    ["name": "delete_pattern", "description": "Delete a saved pattern by id.", "inputSchema": schema(["id": ["type": "integer"]], required: ["id"])],
    ["name": "playback", "description": "Play a stored pattern id, or pause/next/previous. With the playlist on, next plays the playlist's next pattern.",
     "inputSchema": schema(["action": ["type": "string", "enum": ["play", "pause", "next", "previous"]], "id": ["type": "integer", "description": "Pattern id (play only)"]], required: ["action"])],
    ["name": "playlist", "description": "Drifted's playlist keeps the table going: when a pattern finishes, Drifted starts the next stored one (shuffled unless shuffle=false). ids limits it to those pattern ids; an empty list means every stored pattern. show_pattern and live sessions put it on hold so the drawing stays on the sand; playback next or active=true carries on. With onTable (recommended), each advance writes the next picks (at most 20) to the table as its own playlist with loop on, so the table keeps going even when Drifted is out of range; table shows what the table holds. Saved across restarts. Call with no arguments to read it.",
     "inputSchema": schema(["active": ["type": "boolean"], "shuffle": ["type": "boolean"],
                            "ids": ["type": "array", "items": ["type": "integer"], "description": "Pattern ids to play (see list_patterns); [] for all stored patterns"],
                            "onTable": ["type": "boolean", "description": "Keep the shuffle on the table itself (its own playlist, loop on)"]])],
    ["name": "schedule", "description": "Drifted's daily routine (docs/schedule.md). At weatherAt (local HH:mm, e.g. 04:15) it fetches today's forecast (WeatherKit, else Open-Meteo) and draws the weather picture: that turns the table on, and the playlist holds so the picture stays. At playlistAt (e.g. 09:00) the playlist carries on. Seasons mix their pattern ids into the playlist and put their colours on the lamp from start to end (the user's own lamp colour comes back after). At nightAt (e.g. 23:30) the table is turned off (the power switch: the ball stops where it is, the lamp stays as it is) until the morning's first step turns it back on. Call with no arguments to read it and today's status; pass fields to change them (seasons replaces the list); run does a step now (dryRun with weather fetches the forecast and builds the picture without drawing).",
     "inputSchema": schema([
        "enabled": ["type": "boolean"],
        "weatherAt": ["type": ["string", "null"], "description": "Local time HH:mm for the weather picture; null skips it"],
        "playlistAt": ["type": ["string", "null"], "description": "Local time HH:mm the playlist carries on; null skips it"],
        "nightAt": ["type": ["string", "null"], "description": "Local time HH:mm the table is turned off for the night (power switch off: the ball stops at once; the lamp isn't touched) until the morning's weather or playlist step; null lets the table run through the night"],
        "location": ["type": "object", "properties": ["latitude": ["type": "number"], "longitude": ["type": "number"]],
                     "description": "Where the forecast is for. Fixed coordinates; no Location Services"],
        "units": ["type": "string", "enum": ["fahrenheit", "celsius"]],
        "seasons": ["type": "array", "description": "Replaces the list. With the playlist's ids empty, ids a season lists play only in season",
                    "items": ["type": "object", "required": ["name", "start", "end"], "properties": [
                        "name": ["type": "string"],
                        "start": ["type": "string", "description": "MM-DD (every year) or YYYY-MM-DD, inclusive"],
                        "end": ["type": "string", "description": "Same form as start, inclusive; MM-DD may wrap the new year"],
                        "ids": ["type": "array", "items": ["type": "integer"], "description": "Stored pattern ids to mix in"],
                        "weight": ["type": "number", "description": "Share of picks from ids: 0.5 every other pattern (default), 1 only these"],
                        "colors": ["type": "array", "items": ["type": "string"], "description": "#rrggbb; with several, the lamp moves to the next with each pattern"],
                        "playlistAt": ["type": "string", "description": "HH:mm: on the season's days the playlist step runs at this time instead (e.g. 06:00)"],
                        "weather": ["type": "boolean", "description": "false skips the morning weather picture on the season's days (default true)"],
                    ]]],
        "run": ["type": "string", "enum": ["weather", "playlist", "night"], "description": "Do this step now"],
        "dryRun": ["type": "boolean", "description": "With run=weather: fetch and build, don't draw"],
     ])],
    ["name": "settings", "description": "Lights and modes. color '#rrggbb' sets a fixed colour; brightness and speed are 0-1; shifting cycles the palette; random plays random stored patterns when idle; rotation (degrees counter-clockwise, saved) turns every drawing so pictures stand upright for the viewer.",
     "inputSchema": schema(["color": ["type": "string"], "brightness": ["type": "number"], "speed": ["type": "number"], "shifting": ["type": "boolean"],
                            "breathing": ["type": "boolean"], "random": ["type": "boolean"], "loop": ["type": "boolean"],
                            "rotation": ["type": "number", "description": "Degrees counter-clockwise added to every drawing sent to the table, so up in your drawing is up for whoever looks at it. Saved by Drifted; get_status shows it."]])],
    ["name": "live_start", "description": "Start a live session: you then push short segments (each ideally 10-30 s of drawing) and the table draws them back to back. Exclusive until live_stop.", "inputSchema": schema([:])],
    ["name": "live_push", "description": "Queue a live segment. interrupt=true cuts in as soon as it's uploaded (about 1-2 s). Keep about two segments queued.",
     "inputSchema": schema(drawingSchema.merging(["interrupt": ["type": "boolean"]]) { $1 })],
    ["name": "live_stop", "description": "End the live session and restore random/loop settings.", "inputSchema": schema([:])],
    ["name": "power", "description": "The table's on/off switch (the same one Apple Home uses). on=false stops the ball where it is; it stays stopped until turned on or a drawing is shown. Omit 'on' to read it.",
     "inputSchema": schema(["on": ["type": "boolean"]])],
    ["name": "lamp", "description": "The table's lamp switch, separate from power. on=true relights it at its last brightness; use settings for colour and brightness. Omit 'on' to read it.",
     "inputSchema": schema(["on": ["type": "boolean"]])],
    ["name": "connection", "description": "connect or disconnect drifted-host from the table (disconnect lets the official app connect).",
     "inputSchema": schema(["action": ["type": "string", "enum": ["connect", "disconnect"]]], required: ["action"])],
    ["name": "relay", "description": "A Drifted relay (relay/README.md) is a small Wi-Fi board next to the table that holds its Bluetooth link, for a table out of this Mac's Bluetooth range. get (default): the relay setting and the relay's status (link, its signal to the table, Wi-Fi signal). set: save host/port (or Bonjour name) and token, and enabled=true to reach the table through it (false: this Mac's Bluetooth); the link restarts. discover: relays on the network. command: send the relay scan, select ADDRESS|NAME (which table it uses), forget, hold on|off, status, reboot or ota URL. telemetry: how the link is holding up day by day, in any mode (time reachable, connections lost and why, how long the relay takes to reach the table, job and upload retries). set link=onDemand has the relay hold the table only while there's work and stand by in between (get_status then says standby; sending anything takes the table), because a relay's Wi-Fi stalls while it holds the table. With relay firmware 0.2 or later the relay then does each piece of work by itself (a job), so nothing depends on the network while it has the table; telemetry counts these as relayJobs.",
     "inputSchema": schema([
        "action": ["type": "string", "enum": ["get", "set", "discover", "command", "telemetry"]],
        "enabled": ["type": "boolean"],
        "host": ["type": ["string", "null"], "description": "Relay IP address or host name; null to find it by Bonjour"],
        "port": ["type": "integer", "description": "Default 8766"],
        "name": ["type": ["string", "null"], "description": "Bonjour name, e.g. drifted-relay-1a2b3c (see discover)"],
        "token": ["type": "string", "description": "The relay's token (relay/setup.py printed it)"],
        "command": ["type": "string", "description": "For action=command"],
        "link": ["type": "string", "enum": ["always", "onDemand"], "description": "For action=set: hold the table all the time, or only while there's work"],
        "checkInMinutes": ["type": "number", "description": "For action=set with link=onDemand: how often to link briefly for fresh status (default 30)"],
        "lingerSeconds": ["type": "number", "description": "For action=set with link=onDemand: how long to keep the table after a job (default 60)"],
        "jobs": ["type": "boolean", "description": "For action=set with link=onDemand: false stops handing work to the relay as jobs and drives the table live through it (default true)"],
        "days": ["type": "integer", "description": "For action=telemetry: how many days (default 14)"],
     ])],
]

func drawingBody(_ a: [String: Any]) -> [String: Any] {
    a.filter { ["name", "xy", "points", "thr", "clear", "interrupt"].contains($0.key) }
}

/// Runs a tool; returns MCP content blocks.
func run(_ name: String, _ a: [String: Any]) async throws -> [[String: Any]] {
    func text(_ r: (Int, Data)) throws -> [[String: Any]] {
        let (status, data) = r
        let body = String(decoding: data, as: UTF8.self)
        if status >= 400 { throw ToolError(message: "drifted-host \(status): \(body)") }
        return [["type": "text", "text": body]]
    }
    switch name {
    case "get_status": return try text(try await call("GET", "/status"))
    case "list_patterns": return try text(try await call("GET", "/patterns"))
    case "validate_pattern": return try text(try await call("POST", "/patterns/validate", json: drawingBody(a)))
    case "preview_pattern":
        var out: [[String: Any]] = []
        for style in ["sand", "path"] {
            let (status, data) = try await call("POST", "/patterns/preview?size=512&style=\(style)", json: drawingBody(a))
            if status >= 400 { return try text((status, data)) }
            out.append(["type": "image", "data": data.base64EncodedString(), "mimeType": "image/png"])
        }
        let stats = try await call("POST", "/patterns/validate", json: drawingBody(a))
        return [["type": "text", "text": "1: sand after drawing. 2: route (green start, red end). Validation: " + String(decoding: stats.1, as: UTF8.self)]] + out
    case "animate_pattern":
        let seconds = (a["seconds"] as? Double) ?? 6
        let (status, data) = try await call("POST", "/patterns/preview?format=gif&size=384&seconds=\(seconds)", json: drawingBody(a))
        if status >= 400 { return try text((status, data)) }
        let name = ((a["name"] as? String) ?? "drawing").replacingOccurrences(of: "/", with: "-")
        let path = ((a["save_to"] as? String) ?? "~/Downloads/\(name).gif") as NSString
        let url = URL(fileURLWithPath: path.expandingTildeInPath)
        try data.write(to: url)
        let (_, v) = try await call("POST", "/patterns/validate", json: drawingBody(a))
        let secs = ((try? JSONSerialization.jsonObject(with: v)) as? [String: Any])
            .flatMap { ($0["stats"] as? [String: Any])?["estimatedSeconds"] as? Double } ?? 0
        return [["type": "text", "text": "Saved the animation to \(url.path). On the table it takes about \(Int(secs / 60)) min \(Int(secs) % 60) s (plus the move to the start)."]]
    case "show_pattern": return try text(try await call("POST", "/show?wait=true", json: drawingBody(a)))
    case "save_pattern": return try text(try await call("POST", "/patterns?wait=true", json: drawingBody(a)))
    case "delete_pattern":
        guard let id = a["id"] as? Int else { throw ToolError(message: "id is required") }
        return try text(try await call("DELETE", "/patterns/\(id)?wait=true"))
    case "playback":
        let action = a["action"] as? String ?? ""
        if action == "play" {
            guard let id = a["id"] as? Int else { throw ToolError(message: "play needs an id") }
            return try text(try await call("POST", "/play", json: ["id": id]))
        }
        guard ["pause", "next", "previous"].contains(action) else { throw ToolError(message: "unknown action \(action)") }
        return try text(try await call("POST", "/\(action)"))
    case "playlist":
        if a.isEmpty { return try text(try await call("GET", "/playlist")) }
        return try text(try await call("PUT", "/playlist", json: a))
    case "schedule":
        if let step = a["run"] as? String {
            return try text(try await call("POST", "/schedule/run", json: ["step": step, "dryRun": a["dryRun"] as? Bool ?? false]))
        }
        let body = a.filter { ["enabled", "weatherAt", "playlistAt", "nightAt", "location", "units", "seasons"].contains($0.key) }
        if body.isEmpty { return try text(try await call("GET", "/schedule")) }
        return try text(try await call("PUT", "/schedule", json: body))
    case "settings": return try text(try await call("PUT", "/settings", json: a))
    case "live_start": return try text(try await call("POST", "/live/start"))
    case "live_push": return try text(try await call("POST", "/live/segments", json: drawingBody(a)))
    case "live_stop": return try text(try await call("POST", "/live/stop"))
    case "power", "lamp":
        guard let on = a["on"] as? Bool else { return try text(try await call("GET", "/\(name)")) }
        return try text(try await call("POST", "/\(name)", json: ["on": on]))
    case "connection":
        let action = a["action"] as? String ?? ""
        guard ["connect", "disconnect"].contains(action) else { throw ToolError(message: "action must be connect or disconnect") }
        return try text(try await call("POST", "/\(action)"))
    case "relay":
        switch a["action"] as? String ?? "get" {
        case "set": return try text(try await call("PUT", "/relay", json: a.filter { ["enabled", "host", "port", "name", "token", "link", "checkInMinutes", "lingerSeconds", "jobs"].contains($0.key) }))
        case "telemetry": return try text(try await call("GET", "/link?days=\(a["days"] as? Int ?? 14)&events=30"))
        case "discover": return try text(try await call("GET", "/relay/discover"))
        case "command": return try text(try await call("POST", "/relay/command", json: ["command": a["command"] as? String ?? ""]))
        default: return try text(try await call("GET", "/relay"))
        }
    default: throw ToolError(message: "unknown tool \(name)")
    }
}

// MARK: JSON-RPC over stdio

func send(_ message: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

func respond(_ id: Any, result: Any) { send(["jsonrpc": "2.0", "id": id, "result": result]) }
func respond(_ id: Any, error code: Int, _ message: String) {
    send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
}

func handle(_ msg: [String: Any]) async {
    let method = msg["method"] as? String ?? ""
    guard let id = msg["id"] else { return }   // notifications (e.g. notifications/initialized) need no reply
    switch method {
    case "initialize":
        let requested = (msg["params"] as? [String: Any])?["protocolVersion"] as? String
        respond(id, result: [
            "protocolVersion": requested ?? "2025-06-18",
            "capabilities": ["tools": [:]],
            "serverInfo": ["name": "drifted-mcp", "version": "0.1"],
            "instructions": "Controls a HoMedics Drift sand table through drifted-host. Preview drawings before showing them; the ball never lifts, so every move is drawn.",
        ])
    case "ping": respond(id, result: [:] as [String: Any])
    case "tools/list": respond(id, result: ["tools": tools])
    case "tools/call":
        let p = msg["params"] as? [String: Any] ?? [:]
        let name = p["name"] as? String ?? ""
        do {
            let content = try await run(name, p["arguments"] as? [String: Any] ?? [:])
            respond(id, result: ["content": content, "isError": false])
        } catch let e as ToolError {
            respond(id, result: ["content": [["type": "text", "text": e.message]], "isError": true])
        } catch {
            respond(id, result: ["content": [["type": "text", "text": "\(error)"]], "isError": true])
        }
    default: respond(id, error: -32601, "method not found: \(method)")
    }
}

Task {
    while let line = readLine(strippingNewline: true) {
        guard let data = line.data(using: .utf8), !line.isEmpty,
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
        await handle(msg)
    }
    exit(0)
}
RunLoop.main.run()
