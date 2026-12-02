import Combine
import DriftedKit
import Foundation

/// drifted-host's core: the only thing that talks to the table. Holds the connection, runs jobs one at a time,
/// manages the `show` ring and saved patterns, runs live sessions, and publishes events.
@MainActor
public final class Daemon {
    public struct Config {
        public var port: UInt16 = 8765
        public var stateDir: URL
        public var device: UUID?
        public init(port: UInt16 = 8765, stateDir: URL, device: UUID? = nil) { self.port = port; self.stateDir = stateDir; self.device = device }
    }

    struct Job: Codable {
        enum State: String, Codable { case queued, running, done, failed }
        var id: Int
        var kind: String
        var state: State = .queued
        var progress: Double = 0
        var error: String?
        var result: [String: String]?
    }

    public let table: DriftTable
    public let config: Config
    public let token: String
    var slots: SlotStore
    private(set) var switches: Switches
    private(set) var wantConnected = true
    private var sse: [ObjectIdentifier: SSEClient] = [:]
    private(set) var jobs: [Int: Job] = [:]
    private var nextJob = 1
    private var jobChain: Task<Void, Never> = Task {}
    private(set) var live: LiveSession?
    /// A live session is waiting for the table link (Link.swift keeps the link for it).
    private(set) var liveStarting = false
    /// relay.json, as last loaded or set.
    var relaySettings: RelaySettings
    // Link on demand (Link.swift): the relay holds the table only while there's work or a check-in.
    var linkLingerUntil = Date.distantPast
    var linkNextCheckIn = Date.distantPast
    var linkLastLinked: Date?
    var linkBusySince: Date?
    var linkCheckInRunning = false
    /// The power switch went on for a drawing, and the relay job carrying "power on" hasn't succeeded yet.
    var relayOwesPowerOn = false
    var lastStateAt: Date?
    // How the link is holding up (LinkTelemetry.swift).
    var telemetry: LinkTelemetry
    var telemetryPhase = "down"
    var telemetryPhaseSince = Date()
    var telemetryStatus: DriftTable.Status = .starting
    var telemetryDay = ""
    var telemetryLastSave = Date()
    var telemetryRelayUptime: Int?
    /// The relay's own counts since it started (firmware 0.2), to see what each day added.
    var telemetryRelayCounts: [String: Int] = [:]
    var jobRunning = false
    /// Lamp.swift: lamp commands queued or running; when the last one ended; the state last judged; how often
    /// the lamp has been sent again without the table showing it, and when last.
    var lampPending = 0
    var lampCommandAt = Date.distantPast
    var lampJudgedAt: Date?
    var lampResends = 0
    var lampResentAt = Date.distantPast
    // The night step's power off (Schedule.swift): how often it was sent this night, and when the last one ended.
    var nightSends = 0
    var nightPending = false
    var nightSentAt = Date.distantPast
    private var reportedAlarms: Set<UInt16> = []
    private var lastStateKey = ""
    private var lastProgressEvent = Date.distantPast
    private var bag: Set<AnyCancellable> = []
    var playlist: Playlist
    var playlistIdleSince: Date?
    var playlistLastStart = Date.distantPast
    var playlistJob: Int?
    var schedule: ScheduleConfig
    var scheduleState: ScheduleState
    var scheduleWeatherTask: Task<Void, Never>?
    /// Season mixing: credit toward the next seasonal pick, and the seasonal shuffle order.
    var seasonCredit = 0.0
    var seasonQueue: [UInt16] = []

    public init(config: Config) throws {
        self.config = config
        try FileManager.default.createDirectory(at: config.stateDir, withIntermediateDirectories: true)
        relaySettings = RelaySettings.load(config.stateDir)
        table = DriftTable(relay: relaySettings.endpoint)   // Bluetooth unless relay.json says otherwise
        telemetry = LinkTelemetry.load(config.stateDir.appendingPathComponent("link-telemetry.json"))
        token = try Self.loadToken(config.stateDir.appendingPathComponent("token"))
        slots = SlotStore(file: config.stateDir.appendingPathComponent("slots.json"))
        switches = Switches.load(config.stateDir.appendingPathComponent("switches.json"))
        playlist = Playlist.load(config.stateDir.appendingPathComponent("playlist.json"))
        schedule = ScheduleConfig.load(config.stateDir.appendingPathComponent("schedule.json"))
        scheduleState = ScheduleState.load(config.stateDir.appendingPathComponent("schedule-state.json"))
        logFile = config.stateDir == Self.defaultStateDir
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Drifted/drifted-host.log")
            : config.stateDir.appendingPathComponent("drifted-host.log")
        table.logPackets = false
        table.logHandler = { [weak self] in
            self?.log("table: \($0)")
            self?.telemetryTableNote($0)
        }
    }

    // MARK: Log

    /// ~/Library/Logs/Drifted/drifted-host.log (or drifted-host.log in a custom --state dir).
    let logFile: URL
    private var recentLog: [String] = []
    private static let logStamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f
    }()

    /// Writes a timestamped line to stdout and the log file (kept under about 1 MB, plus one older
    /// file), and keeps the last 500 lines for GET /log.
    func log(_ text: String) {
        let line = "\(Self.logStamp.string(from: Date())) \(text)"
        print(line)
        recentLog.append(line)
        if recentLog.count > 500 { recentLog.removeFirst(recentLog.count - 500) }
        let fm = FileManager.default
        try? fm.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: logFile.path))?[.size] as? Int, size > 1_000_000 {
            let old = logFile.deletingPathExtension().appendingPathExtension("1.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: logFile, to: old)
        }
        if let h = try? FileHandle(forWritingTo: logFile) {
            h.seekToEndOfFile(); h.write(Data((line + "\n").utf8)); try? h.close()
        } else {
            try? Data((line + "\n").utf8).write(to: logFile)
        }
    }

    func logLines(_ count: Int) -> [String] { Array(recentLog.suffix(max(0, count))) }

    // MARK: Lifecycle

    private var server: HTTPServer?

    /// Starts the HTTP API and the table connection; returns once Bluetooth is up.
    public func serve() async throws {
        let server = try HTTPServer(port: config.port, handler: { [unowned self] in await self.handle($0) },
                                    onSSE: { [unowned self] in self.addSSE($0) }, onSSEClose: { [unowned self] in self.removeSSE($0) })
        server.start()
        self.server = server
        log("drifted-host listening on :\(config.port); token in \(config.stateDir.path)/token; log in \(logFile.path)")
        try await start()
    }

    /// Default state directory: ~/Library/Application Support/Drifted
    nonisolated public static var defaultStateDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Drifted")
    }

    public func start() async throws {
        try await table.waitForPoweredOn()
        table.$status.sink { [weak self] s in
            self?.emit("connection", ["status": "\(s)"])
            self?.linkStatusChanged(s)   // Link.swift
            if s == .ready { self?.reassertSwitches() }
        }.store(in: &bag)
        table.$relayStatus.sink { [weak self] s in if let s { self?.telemetryRelay(s) } }.store(in: &bag)
        table.$tableState.sink { [weak self] s in if let s { self?.stateChanged(s) } }.store(in: &bag)
        table.$lastAlarm.sink { [weak self] a in if let a { self?.alarm(a) } }.store(in: &bag)
        Task { await supervise() }
        Task { @MainActor in
            while true {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                self.playlistTick()
                self.lampWatch()
                self.scheduleTick()
                self.telemetryTick()
            }
        }
    }

    /// Keeps the connection up unless a client asked us to let go. Through a relay set to link on demand,
    /// "up" means the relay connection, and the table itself only while something needs it (Link.swift).
    private func supervise() async {
        while true {
            if wantConnected {
                if linkOnDemand {
                    await superviseOnDemand()
                } else {
                    switch table.status {
                    case .ready, .connecting, .handshaking, .scanning: break
                    default: await connectOnce()   // from standby too, after a switch back to always linked
                    }
                }
            }
            try? await Task.sleep(nanoseconds: linkOnDemand ? 500_000_000 : 3_000_000_000)
        }
    }

    private func connectOnce() async {
        if table.viaRelay { return await connectViaRelay() }   // Relay.swift
        var target = config.device ?? savedDevice()
        if target == nil {
            table.startScan()
            let deadline = Date().addingTimeInterval(10)
            while table.discovered.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 200_000_000) }
            table.stopScan()
            target = table.discovered.max(by: { $0.rssi < $1.rssi })?.id
        }
        guard let target else { log("drifted-host: no table found; retrying"); return }
        table.connect(target)
        if await table.waitUntilReady(timeout: 30) {
            try? target.uuidString.write(to: config.stateDir.appendingPathComponent("device"), atomically: true, encoding: .utf8)
            log("drifted-host: connected, \(table.storedPatternIds.count) patterns stored")
        } else {
            // Otherwise a connect that never completes leaves the status at connecting/handshaking,
            // which supervise() treats as in progress, and we'd never try again.
            table.abandonConnection("not ready after 30 s")
        }
    }

    /// Waits for supervise() to (re)connect. False if it hasn't within `timeout`, or a client released the table.
    func waitForConnection(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if table.status == .ready { return true }
            if !wantConnected { return false }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return table.status == .ready
    }

    private func savedDevice() -> UUID? {
        (try? String(contentsOf: config.stateDir.appendingPathComponent("device"))).flatMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    // MARK: Events

    func addSSE(_ c: SSEClient) {
        sse[ObjectIdentifier(c)] = c
        c.send(event: "status", json: Self.data(statusJSON()))
    }
    func removeSSE(_ c: SSEClient) { sse[ObjectIdentifier(c)] = nil }

    func emit(_ event: String, _ payload: [String: Any]) {
        let data = Self.data(payload)
        for c in sse.values { c.send(event: event, json: data) }
    }

    private func stateChanged(_ s: TableState) {
        lastStateAt = Date()
        playlistObserve(s)
        if s.brightness > 0, switches.lamp, abs(switches.lampLevel - Double(s.brightness) / 100) > 0.005 {
            switches.lampLevel = Double(s.brightness) / 100
            switches.save()
        }
        let key = "\(s.patternId)/\(s.status)"
        if key != lastStateKey || Date().timeIntervalSince(lastProgressEvent) >= 1 {
            lastStateKey = key; lastProgressEvent = Date()
            emit("state", stateJSON(s))
        }
    }

    /// Fatal alarms latch until the table reboots and repeat every second, so only new codes are events.
    private func alarm(_ a: TableAlarm) {
        let fresh = a.codes.filter { !reportedAlarms.contains($0) }
        guard !fresh.isEmpty else { return }
        reportedAlarms.formUnion(fresh)
        emit("alarm", ["kind": Int(a.kind), "codes": fresh.map { ["code": Int($0), "name": TableAlarm.codeNames[$0] ?? "?"] }])
    }

    // MARK: Jobs

    /// Queues `work`; jobs run one at a time, in order. A job waits up to 45 s for the table if it's
    /// reconnecting (150 s when the relay first has to take the table: Link.swift), and if the connection
    /// drops while it runs, it runs again once the table is back (up to 3 times). That's safe for every job:
    /// a dropped connection throws before a packet is written, and `show` finds a finished upload in its
    /// slot instead of uploading it again.
    func enqueue(_ kind: String, _ work: @escaping @MainActor (_ progress: @escaping (Double) -> Void) async throws -> [String: String]?) -> Job {
        let id = nextJob; nextJob += 1
        let job = Job(id: id, kind: kind)
        jobs[id] = job
        if jobs.count > 200, let oldest = jobs.keys.min() { jobs[oldest] = nil }
        let previous = jobChain
        jobChain = Task { @MainActor in
            await previous.value
            self.update(id) { $0.state = .running }
            var attempt = 1
            let started = Date()
            var linkWait = 0.0, failure: String?
            while true {
                do {
                    let asked = Date()
                    let connected = await self.waitForLink()
                    linkWait = max(linkWait, Date().timeIntervalSince(asked))
                    guard connected else { throw DriftError.notConnected }
                    self.jobRunning = true
                    defer { self.jobRunning = false }
                    let result = try await work { p in self.update(id) { $0.progress = p } }
                    self.update(id) { $0.state = .done; $0.progress = 1; $0.result = result }
                } catch DriftError.notConnected where attempt < 3 && self.wantConnected {
                    attempt += 1
                    self.log("job \(id) (\(kind)): lost the table; running it again once it reconnects (attempt \(attempt) of 3)")
                    continue
                } catch DriftError.relayJob(let why, retry: true) where attempt < 3 && self.wantConnected {
                    // The relay never got to the table (or we never got to the relay). Give it a moment.
                    attempt += 1
                    self.log("job \(id) (\(kind)): \(why); trying again in 15 s (attempt \(attempt) of 3)")
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    continue
                } catch {
                    failure = error.localizedDescription
                    self.log("job \(id) (\(kind)) failed: \(error.localizedDescription)")
                    self.update(id) { $0.state = .failed; $0.error = error.localizedDescription }
                }
                break
            }
            self.telemetryJob(kind: kind, error: failure, attempts: attempt, linkWait: linkWait, seconds: Date().timeIntervalSince(started))
        }
        emit("job", jobJSON(job))
        return job
    }

    private func update(_ id: Int, _ change: (inout Job) -> Void) {
        guard var j = jobs[id] else { return }
        let before = (j.state, Int(j.progress * 10))
        change(&j); jobs[id] = j
        if before != (j.state, Int(j.progress * 10)) { emit("job", jobJSON(j)) }
    }

    /// What a job needs before it can run: through a relay that runs jobs (RelayJobs.swift) only the relay;
    /// otherwise the table itself, ready.
    private func waitForLink() async -> Bool {
        let deadline = Date().addingTimeInterval(linkOnDemand ? 150 : 45)
        while Date() < deadline {
            if table.status == .ready { return true }
            if !wantConnected { return false }
            // Connected to a relay that runs jobs (its welcome said so): it takes the table itself.
            if relayJobs, table.relayConnected { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return table.status == .ready
    }

    /// Waits for a job (quick commands answer with the finished job).
    func wait(_ job: Job, timeout: TimeInterval = 120) async -> Job {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let j = jobs[job.id], j.state == .done || j.state == .failed { return j }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return jobs[job.id] ?? job
    }

    // MARK: Operations

    /// Shows a drawing using the slot ring: reuse a slot that already holds it, else overwrite the least
    /// recently used one that isn't drawing. Clients never pick ids or delete anything.
    func show(_ drawing: SandPattern, hold: String = "show") throws -> Job {
        try requireNoLive()
        let pattern = oriented(drawing)
        let report = PatternValidator.validate(pattern)
        guard report.ok else { throw HTTPError(400, report.issues.filter { $0.severity == .error }.map(\.message).joined(separator: "; ")) }
        let hash = PatternValidator.contentHash(report.pattern)
        playlistHold(hold)
        return enqueue("show") { progress in
            if self.viaRelayJob {
                return try await self.relayShow(points: report.pattern.wirePoints, hash: hash, name: pattern.name, progress: progress)
            }
            try await self.wakeForDrawing()
            let playing = self.table.tableState.flatMap { $0.status == 1 ? $0.patternId : nil }
            if let id = self.slots.slot(holding: hash), self.table.storedPatternIds.contains(id) {
                try await self.table.play(id)
                self.slots.touch(id)
                return ["id": "\(id)", "uploaded": "false", "hash": hash]
            }
            let first = self.slots.leastRecentlyUsed(excluding: Set([playing].compactMap { $0 }))
            let id = try await self.upload(report.pattern.wirePoints, id: first, progress: { progress($0 * 0.95) },
                                           alternative: { self.slots.leastRecentlyUsed(excluding: $0.union([playing].compactMap { $0 })) })
            // Record the slot before playing, so a retry after a dropped connection just plays it.
            self.slots.assign(id, hash: hash, name: pattern.name)
            try await self.table.play(id)
            return ["id": "\(id)", "uploaded": "true", "hash": hash]
        }
    }

    func save(_ drawing: SandPattern) throws -> Job {
        let pattern = oriented(drawing)
        let report = PatternValidator.validate(pattern)
        guard report.ok else { throw HTTPError(400, report.issues.filter { $0.severity == .error }.map(\.message).joined(separator: "; ")) }
        let hash = PatternValidator.contentHash(report.pattern)
        return enqueue("save") { progress in
            if self.viaRelayJob {
                let id = self.slots.savedId(for: pattern.name, avoiding: self.table.storedPatternIds)
                try await self.relayRun("save", [.init(.upload(points: report.pattern.wirePoints, ids: [id]))], progress: progress)
                self.slots.save(id, name: pattern.name, hash: hash)
                return ["id": "\(id)", "name": pattern.name]
            }
            let id = try await self.upload(report.pattern.wirePoints,
                                           id: self.slots.savedId(for: pattern.name, avoiding: self.table.storedPatternIds),
                                           progress: progress)
            self.slots.save(id, name: pattern.name, hash: hash)
            return ["id": "\(id)", "name": pattern.name]
        }
    }

    /// Uploads, trying up to 3 times (2 s apart) when the table drops the upload or goes quiet rather
    /// than refusing it (`DriftError.isRetryable`). A rejection at Start can mean the id is stuck
    /// "drawing" (failure-modes.md), so `alternative`, given the ids tried so far, can pick another
    /// one for the next try. Returns the id the pattern ended up in.
    private func upload(_ points: [WirePoint], id first: UInt16, progress: @escaping (Double) -> Void,
                        alternative: ((Set<UInt16>) -> UInt16)? = nil) async throws -> UInt16 {
        var id = first, tried: Set<UInt16> = [], attempt = 1
        let started = Date()
        while true {
            do {
                try await table.upload(points, id: id, progress: progress)
                telemetryUpload(ok: true, tries: attempt, seconds: Date().timeIntervalSince(started), points: points.count)
                return id
            } catch let error as DriftError where error.isRetryable && attempt < 3 {
                tried.insert(id)
                if case .rejected(_, "at Start") = error, let alternative { id = alternative(tried) }
                attempt += 1
                log("\(error.localizedDescription); retrying into pattern \(id) in 2 s (attempt \(attempt) of 3)")
                try await Task.sleep(nanoseconds: 2_000_000_000)
                guard table.status == .ready else {
                    telemetryUpload(ok: false, tries: attempt, seconds: Date().timeIntervalSince(started), points: points.count)
                    throw DriftError.notConnected
                }
            } catch {
                telemetryUpload(ok: false, tries: attempt, seconds: Date().timeIntervalSince(started), points: points.count)
                throw error
            }
        }
    }

    func forget(_ id: UInt16, force: Bool) throws -> Job {
        guard force || slots.isSaved(id) else { throw HTTPError(409, "id \(id) is not a saved pattern; pass force=true to delete it anyway") }
        guard table.storedPatternIds.contains(id) else { throw HTTPError(404, "the table doesn't have id \(id)") }
        guard table.tableState?.patternId != id else { throw HTTPError(409, "id \(id) is drawing; the table won't delete it") }
        return enqueue("delete") { _ in
            if self.viaRelayJob {
                try await self.relayRun("delete", [.init(.send(Command.deletePatterns([id])))])
            } else {
                try await self.table.send(Command.deletePatterns([id]))
            }
            self.slots.forget(id)
            return ["id": "\(id)"]
        }
    }

    func command(_ kind: String, _ packets: [Packet]) -> Job {
        enqueue(kind) { _ in
            if self.viaRelayJob {
                try await self.relayRun(kind, packets.map { .init(.send($0)) })
                return nil
            }
            for p in packets { try await self.table.send(p) }
            return nil
        }
    }

    public func setConnected(_ on: Bool) {
        wantConnected = on
        if !on { table.disconnect() }
    }

    // MARK: Switches

    /// Power: off stops the ball where it is (0x14/16 false, a pause). It stays off until turned on or a
    /// drawing is requested. Saved, so a restart overnight doesn't start drawing again.
    func setPower(_ on: Bool) {
        let wasOff = !switches.power
        powerSetBySettings(on)
        // Power on doesn't resume a paused pattern (failure-modes.md); with the playlist on, start the next.
        if on && wasOff && playlist.active && playlist.pausedBy == nil {
            _ = command("power", [Command.power(true)])   // jobs run in order, so this goes before the play
            playlistAdvance("power on")
            return
        }
        guard table.status == .ready else {
            // Always linked: "off" is sent when the table reconnects (reassertSwitches). On demand nothing
            // reconnects by itself, so this takes the table to send it.
            if linkOnDemand, wantConnected { _ = command("power", [Command.power(on)]) }
            return
        }
        Task { try? await self.table.send(Command.power(on)) }
    }

    /// Records the power switch without sending anything (/settings sends its own packet).
    func powerSetBySettings(_ on: Bool) {
        if !on { relayOwesPowerOn = false }
        guard switches.power != on else { return }
        switches.power = on
        switches.save()
        log("power \(on ? "on" : "off")")
        emit("power", ["on": on])
    }

    /// Lamp: on relights it at its last level, off sets the live level to 0 (0x14/7). Independent of power.
    func setLamp(_ on: Bool) {
        switches.lamp = on
        switches.save()
        log("lamp \(on ? "on" : "off")")
        emit("lamp", ["on": on])
        let level = on ? max(0.01, switches.lampLevel) : 0
        guard table.status == .ready else {
            if linkOnDemand, wantConnected { _ = command("lamp", [Command.brightness(level)]) }
            return
        }
        Task { try? await self.table.send(Command.brightness(level)) }
    }

    /// The link drops often at the edge of range, and a command sent just before a drop can be lost, so
    /// "off" is re-sent on every reconnect. "On" isn't: that would undo changes made in the HoMedics app.
    private func reassertSwitches() {
        var packets: [Packet] = []
        if !switches.power { packets.append(Command.power(false)) }
        if !switches.lamp { packets.append(Command.brightness(0)) }
        guard !packets.isEmpty else { return }
        Task { for p in packets { try? await self.table.send(p) } }
    }

    /// Asking for a drawing means "on": un-pause first if the power switch is off.
    func wakeForDrawing() async throws {
        guard !switches.power else { return }
        powerSetBySettings(true)
        try await table.send(Command.power(true))
    }

    /// Which way is up: degrees counter-clockwise added to every drawing (show, save, live). Previews,
    /// validation and saved designs stay as drawn; only what goes to the table turns.
    func setRotation(_ degrees: Double) {
        let d = (degrees.truncatingRemainder(dividingBy: 360) + 540).truncatingRemainder(dividingBy: 360) - 180
        guard switches.rotation != d else { return }
        switches.rotation = d
        switches.save()
        log("rotation \(d)°")
        emit("rotation", ["degrees": d])
    }

    func oriented(_ p: SandPattern) -> SandPattern {
        switches.rotation == 0 ? p : p.rotated(by: switches.rotation * .pi / 180)
    }

    /// Remembers the user's lamp colour and light mode (Lamp.swift).
    /// `owed`: Drifted is putting it on the table and hasn't seen the table show it yet.
    func rememberLamp(_ c: LampColor, owed: Bool = false) {
        switches.lampColor = c
        switches.lampOwed = owed
        switches.save()
    }

    func setLampOwed(_ owed: Bool) {
        guard switches.lampOwed != owed else { return }
        switches.lampOwed = owed
        switches.save()
    }

    /// Keeps `switches.lamp` in step when brightness is set through /settings.
    func lampSetBySettings(brightness: Double) {
        let on = brightness > 0
        if on { switches.lampLevel = brightness }
        if switches.lamp != on { switches.lamp = on; emit("lamp", ["on": on]) }
        switches.save()
    }

    func play(_ id: UInt16) -> Job {
        playlistLastStart = Date()
        return enqueue("play") { _ in
            if self.viaRelayJob {
                try await self.relayRun("play", self.relayWake() + [.init(.play(id))])
                return nil
            }
            try await self.wakeForDrawing()
            try await self.table.play(id)
            return nil
        }
    }

    // MARK: Live

    func liveStart() async throws {
        guard live == nil else { return }
        if table.status != .ready, linkOnDemand {
            liveStarting = true   // has the relay take the table
            defer { liveStarting = false }
            _ = await waitForConnection(timeout: 90)
        }
        guard table.status == .ready else { throw HTTPError(503, "table not connected") }
        let session = LiveSession(table: table)
        session.onEvent = { [weak self] e in self?.emit("live", ["event": "\(e)"]) }
        playlistHold("live")
        // Live owns the table: wait for queued jobs to drain first.
        await jobChain.value
        try await wakeForDrawing()
        try await session.start()
        live = session
    }

    func livePush(_ points: [PolarPoint], interrupt: Bool) throws -> [String: Any] {
        guard let live else { throw HTTPError(409, "no live session; POST /live/start first") }
        let index = live.push(oriented(SandPattern(name: "live", points: points)).points, interrupt: interrupt)
        return ["segment": index, "depth": live.depth]
    }

    func liveStop() async {
        await live?.stop()
        live = nil
    }

    private func requireNoLive() throws {
        if live != nil { throw HTTPError(409, "a live session is running; POST /live/stop first") }
    }
    public var liveRunning: Bool { live != nil }
    var liveDepth: Int { live?.depth ?? 0 }

    // MARK: JSON

    public func statusJSON() -> [String: Any] {
        var out: [String: Any] = [
            "connection": "\(table.status)",
            "device": table.connectedName ?? NSNull(),
            "rssi": table.rssi ?? NSNull(),
            "power": switches.power,
            "lamp": switches.lamp,
            "lampColor": switches.lampColor.map { ["color": $0.color, "name": $0.colorName, "shifting": $0.shifting, "breathing": $0.breathing] as [String: Any] } ?? NSNull(),
            "rotation": switches.rotation,
            "playlist": playlistJSON(),
            "schedule": ["enabled": schedule.enabled, "season": scheduleState.lampSeason ?? NSNull()] as [String: Any],
            "storedPatterns": table.storedPatternIds.count,
            "live": live.map { ["running": true, "depth": $0.depth] as [String: Any] } ?? ["running": false],
            "alarms": reportedAlarms.sorted().map { ["code": Int($0), "name": TableAlarm.codeNames[$0] ?? "?"] },
        ]
        if let s = table.tableState { out["state"] = stateJSON(s) }
        // On demand the state is from the last time the table was linked: say when that was.
        if let t = lastStateAt { out["stateAt"] = ISO8601DateFormatter().string(from: t) }
        out["link"] = linkJSON()   // Relay.swift
        return out
    }

    func stateJSON(_ s: TableState) -> [String: Any] {
        ["patternId": Int(s.patternId), "drawing": s.status == 1, "progress": s.progress, "brightness": Int(s.brightness),
         "color": s.colorName, "rgb": s.color, "shifting": s.shifting, "speedRaw": Int(s.speedRaw), "random": s.randomMode, "loop": s.loopMode,
         "tablePlaylist": s.playlistId,
         "controller": s.controllerVersion ?? NSNull(), "driver": s.driverVersion ?? NSNull()]
    }

    func jobJSON(_ j: Job) -> [String: Any] {
        var out: [String: Any] = ["id": j.id, "kind": j.kind, "state": j.state.rawValue, "progress": j.progress]
        if let e = j.error { out["error"] = e }
        if let r = j.result { out["result"] = r }
        return out
    }

    func job(_ id: Int) -> Job? { jobs[id] }

    static func data(_ v: Any) -> Data { (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys])) ?? Data("{}".utf8) }

    private static func loadToken(_ url: URL) throws -> String {
        if let t = try? String(contentsOf: url).trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        let t = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        try t.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return t
    }
}

/// The power and lamp switches (for Apple Home through Homebridge, or anything else), saved across restarts.
struct Switches: Codable {
    var power = true
    var lamp = true
    /// Last non-zero lamp level (0-1), used to relight it.
    var lampLevel = 0.5
    /// The user's lamp colour and light mode, to put back when the table loses it or a season ends (Lamp.swift).
    var lampColor: LampColor?
    /// Drifted sent `lampColor` to the table (after a season, after the table lost it, or from /settings) and
    /// hasn't seen the table show it yet. Until it does, what the table shows isn't taken for the user's choice.
    var lampOwed = false
    /// Degrees (counter-clockwise) added to every drawing sent to the table, so pictures stand upright from
    /// where people usually look at it. The table's own theta zero points wherever its motor homed.
    var rotation = 0.0
    var file: URL?

    enum CodingKeys: String, CodingKey { case power, lamp, lampLevel, lampColor, lampOwed, rotation }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        power = try c.decodeIfPresent(Bool.self, forKey: .power) ?? true
        lamp = try c.decodeIfPresent(Bool.self, forKey: .lamp) ?? true
        lampLevel = try c.decodeIfPresent(Double.self, forKey: .lampLevel) ?? 0.5
        lampColor = try? c.decodeIfPresent(LampColor.self, forKey: .lampColor)
        lampOwed = (try? c.decodeIfPresent(Bool.self, forKey: .lampOwed)) ?? false
        rotation = try c.decodeIfPresent(Double.self, forKey: .rotation) ?? 0
    }

    static func load(_ file: URL) -> Switches {
        var s = (try? JSONDecoder().decode(Switches.self, from: Data(contentsOf: file))) ?? Switches()
        s.file = file
        return s
    }

    func save() {
        guard let file else { return }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: file, options: .atomic)
    }
}

/// drifted-host's other persistent state: which drawing each ring slot holds, and saved patterns.
/// Losing the file costs at most one extra upload per slot.
struct SlotStore {
    struct Entry: Codable { var id: UInt16; var hash: String; var name: String; var lastUsed: Date }
    struct State: Codable { var ring: [Entry] = []; var saved: [Entry] = [] }

    let file: URL
    /// Three is enough: one drawing, one just shown, one being uploaded. Table storage is tight (big drawings
    /// are hundreds of KB), and ids 50003-50007 from older versions are no longer used.
    static let ringIds = Array(UInt16(50000)...UInt16(50002))
    static let savedStart: UInt16 = 50100
    private(set) var state: State

    init(file: URL) {
        self.file = file
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        state = (try? dec.decode(State.self, from: Data(contentsOf: file))) ?? State()
        state.ring.removeAll { !Self.ringIds.contains($0.id) }
    }

    func slot(holding hash: String) -> UInt16? { state.ring.first { $0.hash == hash }?.id }

    func leastRecentlyUsed(excluding skip: Set<UInt16>) -> UInt16 {
        let candidates = Self.ringIds.filter { !skip.contains($0) }
        if let empty = candidates.first(where: { id in !state.ring.contains { $0.id == id } }) { return empty }
        return state.ring.filter { !skip.contains($0.id) }.min { $0.lastUsed < $1.lastUsed }?.id ?? Self.ringIds[0]
    }

    mutating func assign(_ id: UInt16, hash: String, name: String) {
        state.ring.removeAll { $0.id == id }
        state.ring.append(Entry(id: id, hash: hash, name: name, lastUsed: Date()))
        persist()
    }

    mutating func touch(_ id: UInt16) {
        if let i = state.ring.firstIndex(where: { $0.id == id }) { state.ring[i].lastUsed = Date(); persist() }
    }

    func isSaved(_ id: UInt16) -> Bool { state.saved.contains { $0.id == id } }

    func savedId(for name: String, avoiding stored: Set<UInt16>) -> UInt16 {
        if let e = state.saved.first(where: { $0.name == name }) { return e.id }   // re-saving a name overwrites it
        var id = Self.savedStart
        while stored.contains(id) || isSaved(id) { id += 1 }
        return id
    }

    mutating func save(_ id: UInt16, name: String, hash: String) {
        state.saved.removeAll { $0.id == id }
        state.saved.append(Entry(id: id, hash: hash, name: name, lastUsed: Date()))
        persist()
    }

    mutating func forget(_ id: UInt16) {
        state.saved.removeAll { $0.id == id }; state.ring.removeAll { $0.id == id }
        persist()
    }

    func name(of id: UInt16) -> String? { (state.ring + state.saved).first { $0.id == id }?.name }

    private func persist() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        try? enc.encode(state).write(to: file, options: .atomic)
    }
}
