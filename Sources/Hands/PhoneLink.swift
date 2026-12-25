import AppKit
import CryptoKit

/// Works an iPhone directly through Hands' own UI-test runner (ios/HandsPhone), over the developer tunnel.
/// It reads each app's real controls by name and never uses the Mac's pointer, keyboard or focus.
/// Needs Xcode, and a paired iPhone in Developer Mode that is unlocked. A booted simulator works too.
/// Each device has its own runner, so two agents can work two phones at once.
actor PhoneLink {
    static let shared = PhoneLink()

    private struct Device {
        let id: String, name: String, simulator: Bool
        var link = "simulator", developerModeOff = false
        func matches(_ wanted: String) -> Bool { wanted.caseInsensitiveCompare(name) == .orderedSame || wanted.caseInsensitiveCompare(id) == .orderedSame }
        var title: String { "\"\(name)\" (\(link))" }
    }
    private struct Run { let device: Device, port: UInt16, token: String, process: Process, log: URL; var host: String; var lastUse = Date() }
    private struct Start { let device: Device; var stage: String }
    private struct Team { let id: String, name: String, free: Bool }
    /// The phone went away while a step was on its way, as opposed to never getting started.
    struct Lost: LocalizedError { let errorDescription: String? }

    private var runs: [String: Run] = [:]                         // by device id
    private var starts: [String: Start] = [:]
    private var failures: [String: (text: String, at: Date)] = [:]
    private var lastApp: [String: String] = [:]

    /// Builds and logs. A test server (`Hands --serve`) keeps its own, apart from the real app's.
    private static var cache: URL {
        if let dir = ProcessInfo.processInfo.environment["HANDS_SUPPORT_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("phone-cache", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/hands-phone", isDirectory: true)
    }

    /// Sends one step to the phone, starting the runner first if it isn't up. Starting can take minutes the
    /// first time, so after `patience` seconds this says what it is waiting for instead of holding the call.
    func send(_ step: [String: Any], device wanted: String?, patience: TimeInterval = 45) async throws -> [String: Any] {
        var r = try await ready(wanted, patience: patience)
        let id = r.device.id
        runs[id]?.lastUse = Date()
        var body = step
        body["token"] = r.token
        var (reply, sent) = await Self.exchange(host: r.host, port: r.port, body, timeout: 90)
        if reply == nil, !sent, !r.device.simulator, r.process.isRunning, let h = await Self.tunnel(id), h != r.host {
            // The developer tunnel came back on a new address. Nothing was sent, so it is safe to send it there.
            runs[id]?.host = h
            r.host = h
            (reply, sent) = await Self.exchange(host: h, port: r.port, body, timeout: 90)
        }
        runs[id]?.lastUse = Date()
        guard let reply else {
            let why = Self.reason((try? String(contentsOf: r.log, encoding: .utf8)) ?? "")
            await drop(id, politely: false)
            throw Lost(errorDescription: "Lost \(r.device.name). \(why ?? (r.device.simulator ? "Its runner stopped." : "It may have locked, been unplugged or left the network."))"
                + (sent ? " The last step may or may not have happened, so look before repeating it." : " The last step was not sent.")
                + " The next call starts the runner again\(lastApp[id].map { " and brings \($0) back to the front" } ?? "").")
        }
        if step["type"] as? String == "open", reply["error"] == nil, let app = step["app"] as? String { lastApp[id] = app }
        return reply
    }

    /// Gives back one device, or all of them. Returns the names.
    @discardableResult
    func stop(_ wanted: String? = nil) async -> [String] {
        let mine = runs.values.filter { wanted == nil || $0.device.matches(wanted!) }
        for r in mine { lastApp[r.device.id] = nil; await drop(r.device.id, politely: true) }
        return mine.map(\.device.name)
    }

    /// Remembers which Apple team signs the runner, for a Mac that has several.
    func useTeam(_ said: String) async throws {
        UserDefaults.standard.set(try await Self.team(said).id, forKey: "phoneTeam")
    }

    private func drop(_ id: String, politely: Bool) async {
        guard let r = runs.removeValue(forKey: id) else { return }
        if politely, r.process.isRunning {
            // Asking the runner to finish lets it leave the phone cleanly; killing xcodebuild can leave it behind.
            _ = await Self.exchange(host: r.host, port: r.port, ["type": "quit", "token": r.token], timeout: 3)
            for _ in 0..<20 where r.process.isRunning { try? await Task.sleep(nanoseconds: 150_000_000) }
        }
        if r.process.isRunning { r.process.terminate() }
    }

    private func ready(_ wanted: String?, patience: TimeInterval) async throws -> Run {
        let live = runs.values.filter { $0.process.isRunning }
        if let wanted, let r = live.first(where: { $0.device.matches(wanted) }) { return r }
        if wanted == nil, live.count == 1, starts.isEmpty { return live[0] }
        let device: Device
        if let s = starts.values.first(where: { wanted.map($0.device.matches) ?? (starts.count == 1 && live.isEmpty) }) {
            device = s.device
        } else {
            device = try await Self.pick(wanted)
            if let r = runs[device.id] {
                if r.process.isRunning { return r }
                await drop(device.id, politely: false)
            }
            if starts[device.id] == nil {
                // A start that failed after its caller stopped waiting: say why once, before trying again.
                if let f = failures.removeValue(forKey: device.id), Date().timeIntervalSince(f.at) < 120 { throw HandsError.message(f.text) }
                starts[device.id] = Start(device: device, stage: "starting")
                Task { await self.start(device) }
            }
        }
        let end = Date().addingTimeInterval(patience)
        while starts[device.id] != nil, Date() < end { try await Task.sleep(nanoseconds: 300_000_000) }
        if let s = starts[device.id] {
            throw HandsError.message("Still getting \(device.name) ready: \(s.stage). No step has run yet. Call again to carry on; the first run on an iPhone can take a few minutes.")
        }
        if let f = failures.removeValue(forKey: device.id) { throw HandsError.message(f.text) }
        guard let r = runs[device.id] else { throw HandsError.message("The iPhone runner isn't connected.") }
        return r
    }

    private func start(_ device: Device) async {
        do { try await begin(device) } catch { failures[device.id] = (error.localizedDescription, Date()) }
        starts[device.id] = nil
    }

    private func begin(_ device: Device) async throws {
        var team: Team?
        if !device.simulator {
            // iPhone Mirroring only works a locked iPhone, and hands_phone only an unlocked one. So with Mirroring open,
            // an unlocked iPhone is not the one being mirrored and is free to use; a locked one may be.
            if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.ScreenContinuity").isEmpty, await Self.lockState(device.id) != false {   // locked, or it wouldn't say
                throw HandsError.message("\(device.name) is locked and iPhone Mirroring is open, so Mirroring may be using it, and they can't share an iPhone. Another agent may be working there. Use another iPhone, or ask the user before quitting iPhone Mirroring and unlocking this one.")
            }
            if device.developerModeOff {
                throw HandsError.message("Developer Mode is off on \(device.name). Ask the user to turn it on in Settings > Privacy & Security > Developer Mode (the iPhone restarts, then asks once more), then try again.")
            }
            team = try await Self.team(nil)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: Self.cache, withIntermediateDirectories: true)
        // A build kept from an earlier day may no longer install (a free team's signing lasts 7 days), so that is tried once more, built afresh.
        for attempt in 0..<2 {
            starts[device.id]?.stage = device.simulator ? "building the runner" : "building the runner and signing it with the Apple team \(team?.name ?? "")"
            let (testrun, reused) = try await Self.build(for: device, team: team, fresh: attempt > 0)
            let port = UInt16.random(in: 49_200...60_000)
            let token = SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
            let log = Self.cache.appendingPathComponent("run-\(device.id.prefix(8)).log")
            fm.createFile(atPath: log.path, contents: nil)
            // Xcode keeps a result bundle for every run. Keep them with the build, and only the latest.
            let derived = testrun.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            try? fm.removeItem(at: derived.appendingPathComponent("Logs/Test"))
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcodebuild")
            // No time limit on the test: the runner serves until Hands tells it to stop.
            p.arguments = ["test-without-building", "-xctestrun", testrun.path, "-destination", "id=\(device.id)", "-derivedDataPath", derived.path, "-test-timeouts-enabled", "NO"]
                + (device.simulator ? [] : ["-destination-timeout", "280"])   // the first time, Xcode copies files from the iPhone before it can be used
            // xcodebuild hands TEST_RUNNER_ variables to the runner on the phone. Not arguments, so `ps` never shows the token.
            p.environment = ProcessInfo.processInfo.environment.merging(["TEST_RUNNER_HANDS_TOKEN": token, "TEST_RUNNER_HANDS_PORT": "\(port)"]) { $1 }
            let out = try FileHandle(forWritingTo: log)
            p.standardOutput = out; p.standardError = out
            try p.run()
            try? out.close()
            starts[device.id]?.stage = device.simulator ? "starting the runner" : "installing and starting the runner on the iPhone, which must be unlocked"
            // A real phone may first have to be unlocked, or have its passcode typed to allow UI automation.
            let end = Date().addingTimeInterval(device.simulator ? 120 : 300)
            var host: String? = device.simulator ? "127.0.0.1" : nil
            while Date() < end, p.isRunning {
                try await Task.sleep(nanoseconds: 700_000_000)
                if !device.simulator { host = await Self.tunnel(device.id) ?? host }
                if let host, await Self.exchange(host: host, port: port, ["type": "ping", "token": token], timeout: 3).reply?["text"] != nil {
                    // A runner that had to be started again goes back to the app it was in. This doesn't restart the app.
                    if let app = lastApp[device.id] { _ = await Self.exchange(host: host, port: port, ["type": "open", "app": app, "token": token], timeout: 30) }
                    runs[device.id] = Run(device: device, port: port, token: token, process: p, log: log, host: host)
                    Task { await self.keep(device.id, token) }
                    return
                }
                if !device.simulator, let hint = Self.reason((try? String(contentsOf: log, encoding: .utf8)) ?? "", waiting: true) {
                    starts[device.id]?.stage = "waiting for the iPhone. \(hint)"
                }
            }
            let exited = !p.isRunning
            let locked = device.simulator ? false : await Self.isLocked(device.id)
            if !exited { p.terminate() }
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            if reused, !device.simulator, text.range(of: "provisioning profile|code signature|codesign|0xe80080|certificate", options: [.regularExpression, .caseInsensitive]) != nil { continue }
            // The runner got going but never answered: the trouble is between this Mac and the phone, not on the phone.
            let fallback = text.contains("testServe") ? "The runner started on \(device.name), but this Mac couldn't reach it \(host.map { "at \($0)" } ?? "because Xcode gave no tunnel address for it"). Disconnect and reconnect the iPhone, then try again."
                : exited ? "Check the iPhone is unlocked, awake and connected."
                : "The runner didn't answer in time. Check the iPhone is unlocked and awake, and look at its screen: it may be asking for the passcode to allow UI automation, or to trust the developer."
            throw HandsError.message("Couldn't start on \(device.name). \(locked ? "The iPhone is locked. Ask the user to unlock it and keep it awake, then try again. " : "")\(Self.reason(text) ?? fallback) Details: \(log.path)")
        }
    }

    /// Gives the phone back after 10 quiet minutes. Until then a ping every 25 seconds tells the runner Hands
    /// is still here; a runner that hears nothing for 2 minutes leaves by itself, so none is ever stranded.
    private func keep(_ id: String, _ token: String) async {
        while let r = runs[id], r.token == token {
            if Date().timeIntervalSince(r.lastUse) > 600 || !r.process.isRunning { await drop(id, politely: true); return }
            _ = await Self.exchange(host: r.host, port: r.port, ["type": "ping", "token": token], timeout: 5)
            try? await Task.sleep(nanoseconds: 25_000_000_000)
        }
    }

    // MARK: Devices

    private static func devicectl(_ args: [String]) async -> [String: Any]? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hands-devices-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        _ = await shell("/usr/bin/xcrun", ["devicectl"] + args + ["--json-output", tmp.path], timeout: 60)
        guard let d = try? Data(contentsOf: tmp), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return j["result"] as? [String: Any]
    }

    /// Whether the iPhone wants its passcode now. False when it can't be asked.
    private static func isLocked(_ id: String) async -> Bool { await lockState(id) ?? false }

    /// The same, or nil when the iPhone wouldn't say.
    private static func lockState(_ id: String) async -> Bool? {
        (await devicectl(["device", "info", "lockState", "--device", id]))?["passcodeRequired"] as? Bool
    }

    /// One device's facts from devicectl. It is moving them under "properties"; read that first, then the old places.
    private static func facts(_ x: [String: Any]) -> (hardware: [String: Any], link: [String: Any], name: String, developerModeOff: Bool) {
        let p = x["properties"] as? [String: Any], state = p?["state"] as? [String: Any], old = x["deviceProperties"] as? [String: Any]
        let off = (state?["developerModeStatus"] as? [String: Any])?["disabled"] != nil || state?["developerModeStatus"] as? String == "disabled"
            || old?["developerModeStatus"] as? String == "disabled"
        return ((p?["hardware"] ?? x["hardwareProperties"]) as? [String: Any] ?? [:], (p?["connection"] ?? x["connectionProperties"]) as? [String: Any] ?? [:],
                (state?["name"] ?? old?["name"]) as? String ?? "iPhone", off)
    }

    private static func pick(_ wanted: String?) async throws -> Device {
        var all: [Device] = [], away: [String] = []
        for x in (await devicectl(["list", "devices"]))?["devices"] as? [[String: Any]] ?? [] {
            let f = facts(x)
            guard f.hardware["reality"] as? String == "physical", ["iPhone", "iPad"].contains(f.hardware["deviceType"] as? String ?? ""),
                  let id = f.hardware["udid"] as? String else { continue }
            // devicectl also lists every phone this Mac has ever paired with. Only the ones it can reach now count.
            if f.link["pairingState"] as? String != "paired" { away.append("\(f.name) (not paired: unlock it and tap Trust)"); continue }
            if (f.link["state"] ?? f.link["tunnelState"]) as? String == "unavailable" { away.append("\(f.name) (paired, but not connected now)"); continue }
            let link = ["wired": "iPhone on a cable", "localNetwork": "iPhone on Wi-Fi"][f.link["transportType"] as? String ?? ""] ?? "iPhone"
            all.append(Device(id: id, name: f.name, simulator: false, link: link, developerModeOff: f.developerModeOff))
        }
        let sims = await shell("/usr/bin/xcrun", ["simctl", "list", "devices", "booted", "-j"], timeout: 60)
        if let j = try? JSONSerialization.jsonObject(with: Data(sims.utf8)) as? [String: Any], let by = j["devices"] as? [String: [[String: Any]]] {
            for x in by.values.flatMap({ $0 }) {
                if let id = x["udid"] as? String, let n = x["name"] as? String { all.append(Device(id: id, name: n, simulator: true)) }
            }
        }
        let names = all.map { d in all.filter { $0.name == d.name }.count > 1 ? "\(d.title), device \"\(d.id)\"" : d.title }.joined(separator: ", ")
        let missing = away.isEmpty ? "" : " Not usable now: \(away.joined(separator: ", "))."
        if let wanted {
            let hits = all.filter { $0.matches(wanted) }
            if hits.count == 1 { return hits[0] }
            throw HandsError.message(hits.isEmpty ? "No connected iPhone or booted simulator called \"\(wanted)\". Available: \(names.isEmpty ? "none" : names).\(missing)"
                                     : "More than one device is called \"\(wanted)\". Pass its id as device: \(names).")
        }
        let real = all.filter { !$0.simulator }
        if real.count == 1 { return real[0] }
        if real.isEmpty, all.count == 1 { return all[0] }
        throw HandsError.message(all.isEmpty
            ? "No iPhone is connected.\(missing) Ask the user to plug it in (or join the same Wi-Fi), unlock it, tap Trust, and turn on Developer Mode in Settings > Privacy & Security. It needs iOS 17 or later, and Xcode on this Mac."
            : "Say which device: \(names).")
    }

    /// The phone's address on the developer tunnel. Hands only ever sends its token to a private tunnel address (fd00::/8).
    private static func tunnel(_ id: String) async -> String? {
        func private6(_ s: String?) -> String? {
            var a = in6_addr()
            guard let s, inet_pton(AF_INET6, s, &a) == 1, withUnsafeBytes(of: &a, { $0[0] }) == 0xfd else { return nil }
            return s
        }
        // The list shows a tunnel that is already up, which it is while the runner is being installed and run.
        for x in (await devicectl(["list", "devices"]))?["devices"] as? [[String: Any]] ?? [] {
            let f = facts(x)
            if f.hardware["udid"] as? String == id, let ip = private6((f.link["tunnelIPAddressString"] ?? f.link["tunnelIPAddress"]) as? String) { return ip }
        }
        guard let x = await devicectl(["device", "info", "details", "--device", id]) else { return nil }
        let link = facts(x).link
        return private6((link["tunnelIPAddressString"] ?? link["tunnelIPAddress"]) as? String)
    }

    // MARK: Signing

    /// The Apple teams Xcode is signed in to. A free personal team works.
    private static func xcodeTeams() -> [Team] {
        var out: [String: Team] = [:]
        let d = UserDefaults(suiteName: "com.apple.dt.Xcode")
        for key in ["IDEProvisioningTeamByIdentifier", "IDEProvisioningTeams"] {
            for list in (d?.dictionary(forKey: key) ?? [:]).values {
                for t in list as? [[String: Any]] ?? [] {
                    if let id = t["teamID"] as? String { out[id] = Team(id: id, name: t["teamName"] as? String ?? id, free: t["isFreeProvisioningTeam"] as? Bool ?? false) }
                }
            }
        }
        return out.values.sorted { $0.name < $1.name }
    }

    /// Teams with a development certificate that is valid and has its key on this Mac.
    private static func certificateTeams() async -> Set<String> {
        let valid = await shell("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"], timeout: 30)
        var good = Set<String>()
        for line in valid.split(separator: "\n") where line.contains("Apple Development") || line.contains("iPhone Developer") {
            if let r = line.range(of: "[0-9A-F]{40}", options: .regularExpression) { good.insert(String(line[r])) }
        }
        guard !good.isEmpty else { return [] }
        var teams = Set<String>(), sha = "", pem = ""
        for line in (await shell("/usr/bin/security", ["find-certificate", "-a", "-Z", "-p"], timeout: 30)).split(separator: "\n") {
            if line.hasPrefix("SHA-1 hash: ") { sha = String(line.dropFirst(12)); pem = "" }
            else if line.hasPrefix("-----END") {
                if good.contains(sha), let der = Data(base64Encoded: pem), let team = unit(der) { teams.insert(team) }
            } else if !line.hasPrefix("-----BEGIN"), !line.contains(":") { pem += line }
        }
        return teams
    }

    /// The team in a certificate: its organizational unit (OID 2.5.4.11) that is ten letters and digits.
    private static func unit(_ der: Data) -> String? {
        let b = [UInt8](der), oid: [UInt8] = [0x06, 0x03, 0x55, 0x04, 0x0B]
        var i = 0
        while i + 7 < b.count {
            defer { i += 1 }
            guard Array(b[i..<i + 5]) == oid, b[i + 6] == 10, i + 17 <= b.count else { continue }
            let s = String(decoding: b[i + 7..<i + 17], as: UTF8.self)
            if s.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil { return s }
        }
        return nil
    }

    /// The team Hands itself is signed with, which is the one the user already chose for this Mac.
    private static func ownTeam() -> String? {
        var code: SecCode?, fixed: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecCodeCopyStaticCode(code, [], &fixed) == errSecSuccess, let fixed,
              SecCodeCopySigningInformation(fixed, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Which team signs the runner: the one asked for or remembered, the only one, the one Hands is signed with,
    /// or the only one with a certificate here. Otherwise the user has to say.
    private static func team(_ said: String?) async throws -> Team {
        let certs = await certificateTeams()
        var all = xcodeTeams()
        if all.isEmpty { all = certs.sorted().map { Team(id: $0, name: $0, free: false) } }
        let list = all.map { "\($0.name) (\($0.id)\($0.free ? ", free" : ""))" }.joined(separator: ", ")
        if let want = said ?? UserDefaults.standard.string(forKey: "phoneTeam"), !want.isEmpty {
            if let t = all.first(where: { $0.id.caseInsensitiveCompare(want) == .orderedSame || $0.name.caseInsensitiveCompare(want) == .orderedSame }) { return t }
            if want.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil { return Team(id: want, name: want, free: false) }
            if said != nil { throw HandsError.message("Xcode isn't signed in to an Apple team called \"\(want)\". Teams: \(list.isEmpty ? "none" : list).") }
        }
        if all.isEmpty {
            throw HandsError.message("Xcode on this Mac isn't signed in to an Apple Account, which is needed to put Hands' runner on an iPhone. Ask the user to open Xcode > Settings > Accounts and sign in (a free account works), then try again.")
        }
        if all.count == 1 { return all[0] }
        if let own = ownTeam(), let t = all.first(where: { $0.id == own }) { return t }
        let withCert = all.filter { certs.contains($0.id) }
        if withCert.count == 1 { return withCert[0] }
        throw HandsError.message("This Mac has more than one Apple team: \(list). Ask the user which one should sign Hands' iPhone runner, then pass it once as team. Hands remembers it.")
    }

    // MARK: Building the runner

    /// Builds the runner once per version of its source, and for a real iPhone once per phone and team, signed with
    /// the user's own team. That registers the phone and two app IDs with the team if they aren't there yet.
    private static func build(for device: Device, team: Team?, fresh: Bool) async throws -> (testrun: URL, reused: Bool) {
        let fm = FileManager.default
        guard let src = [Bundle.main.resourceURL?.appendingPathComponent("HandsPhone")].compactMap({ $0 }).first(where: { fm.fileExists(atPath: $0.path) }) else {
            throw HandsError.message("This copy of Hands has no iPhone runner. Rebuild it with scripts/bundle.sh.")
        }
        var hash = SHA256()
        for f in ["App/HandsPhoneApp.swift", "Runner/HandsRunner.swift", "HandsPhone.xcodeproj/project.pbxproj"] {
            hash.update(data: try Data(contentsOf: src.appendingPathComponent(f)))
        }
        if let team { hash.update(data: Data("\(team.id) \(device.id)".utf8)) }
        let version = hash.finalize().map { String(format: "%02x", $0) }.joined().prefix(12)
        let kind = device.simulator ? "sim-" : "device-"
        let base = cache.appendingPathComponent(kind + version, isDirectory: true)
        let products = base.appendingPathComponent("out/Build/Products")
        func found() -> URL? { (try? fm.contentsOfDirectory(at: products, includingPropertiesForKeys: nil))?.first { $0.pathExtension == "xctestrun" } }
        func age(_ u: URL) -> TimeInterval { ((try? fm.attributesOfItem(atPath: u.path))?[.creationDate] as? Date).map { Date().timeIntervalSince($0) } ?? 0 }
        // A free team's signing lasts 7 days, so its build is made again before then.
        if !fresh, let f = found(), !(team?.free == true && age(base) > 6 * 86_400) { return (f, true) }
        let work = base.appendingPathComponent("src")
        try? fm.removeItem(at: base)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try fm.copyItem(at: src, to: work)
        var a = ["build-for-testing", "-project", work.appendingPathComponent("HandsPhone.xcodeproj").path, "-scheme", "HandsPhone",
                 "-destination", "id=\(device.id)", "-derivedDataPath", base.appendingPathComponent("out").path, "-quiet"]
        if let team {
            // Built for this phone, not a generic one, so Xcode puts the phone in the team's device list and in the profile.
            a += ["-destination-timeout", "60", "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
                  "DEVELOPMENT_TEAM=\(team.id)", "HANDS_PHONE_ID=app.hands.phone.\(team.id.lowercased())"]
        } else { a.append("CODE_SIGNING_ALLOWED=NO") }
        let text = await shell("/usr/bin/xcodebuild", a, timeout: 900)
        guard let f = found() else {
            try? fm.removeItem(at: base)
            let err = text.split(separator: "\n").filter { $0.contains("error:") }.prefix(3).joined(separator: "\n")
            throw HandsError.message("Couldn't build the iPhone runner\(team.map { " for the team \($0.name)" } ?? ""). \(reason(text, raw: false) ?? "")\n\(err.isEmpty ? String(text.suffix(400)) : err)")
        }
        // Builds for older versions of the runner are no use to anyone after two weeks.
        for old in (try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
        where old.lastPathComponent.hasPrefix(kind) && old.lastPathComponent != base.lastPathComponent && age(old) > 14 * 86_400 { try? fm.removeItem(at: old) }
        return (f, false)
    }

    /// What Xcode tends to say, and what a person can do about it. The first that matches wins.
    private static let advice: [(pattern: String, waiting: Bool, text: String)] = [
        ("requires xcode|command line tools instance", false, "Xcode isn't installed or selected. Ask the user to install Xcode, open it once, and run: sudo xcode-select -s /Applications/Xcode.app"),
        ("agreed to the xcode license|xcodebuild -license", false, "Xcode's license hasn't been accepted. Ask the user to open Xcode once and accept it."),
        ("developer mode", false, "Developer Mode is off on the iPhone. Ask the user to turn it on in Settings > Privacy & Security > Developer Mode; the iPhone restarts."),
        ("passcode protected|device is locked|is locked|could not be, unlocked|to be unlocked|unlock ", true, "The iPhone is locked. Ask the user to unlock it and keep it awake."),
        ("ui automation|enabling automation mode", true, "The iPhone needs UI automation allowed. Ask the user to have the iPhone in hand and type its passcode when it asks (it waits about a minute), then try again, or to turn on Settings > Developer > Enable UI Automation."),
        ("explicitly trusted|untrusted developer", true, "The iPhone doesn't trust the developer yet. Ask the user to open Settings > General > VPN & Device Management on the iPhone and trust their own Apple Account, then try again."),
        ("session has expired|unable to log in|please log in|no account for team|no accounts|failed to log in", false, "Xcode's Apple Account needs signing in again. Ask the user to open Xcode > Settings > Accounts."),
        ("program license agreement|pla update|agree to the latest", false, "Apple wants a new agreement accepted. Ask the user to sign in at developer.apple.com/account and accept it."),
        ("maximum number of app|maximum app id", false, "A free Apple team can only make 10 app IDs in 7 days, and this one has. Wait, or pass a paid team as team."),
        ("no devices registered|not registered|doesn't include the currently selected device|does not include the currently selected device|device limit", false,
         "The iPhone couldn't be added to the Apple team's devices. Ask the user to open Xcode > Window > Devices and Simulators with the iPhone connected, or to check the team's device list."),
        ("requires a development team|no signing certificate|no profiles for|provisioning profile|code signature|codesign", false,
         "Signing the runner failed. Ask the user to check Xcode > Settings > Accounts shows the team with a development certificate; pass another team as team if this is the wrong one."),
        ("is not installed. to use with xcode|platform is not installed|is not installed.*download", false, "Xcode has no iOS platform that matches the iPhone. Ask the user to install it in Xcode > Settings > Components."),
        ("shared cache symbols|preparing the device|preparing debugger|is busy|error:preparing |xcode will continue when", true,
         "Xcode is still preparing the iPhone, which can take several minutes the first time. Ask the user to keep it unlocked (a cable is much faster than Wi-Fi), then try again."),
        ("trust this computer|not paired|is not trusted", true, "The iPhone hasn't trusted this Mac. Ask the user to unlock it and tap Trust."),
        ("unable to find a destination|timed out waiting for all destinations|not connected|unavailable", false, "Xcode can't reach the iPhone. Ask the user to check it is plugged in or on the same Wi-Fi, unlocked, and trusted."),
        ("started without hands", false, "The runner started on the iPhone but xcodebuild didn't pass it Hands' settings, so it stopped."),
        ("test runner exited|lost connection|testmanagerd|connection interrupted|connection was invalidated", false,
         "The runner was stopped on the iPhone. It may have locked, been unplugged, or had automation stopped with the volume buttons."),
    ]

    /// The part of xcodebuild's output a person can act on, then what Xcode itself said. `waiting` keeps only
    /// what the user can fix on the phone while Hands is still waiting for the runner.
    private static func reason(_ text: String, waiting: Bool = false, raw: Bool = true) -> String? {
        let low = text.lowercased()
        let hit = advice.first { (!waiting || $0.waiting) && low.range(of: $0.pattern, options: .regularExpression) != nil }?.text
        if waiting || !raw { return hit }
        let said = text.split(separator: "\n").last { $0.contains("error:") }.map { String($0.trimmingCharacters(in: .whitespaces).prefix(300)) }
        switch (hit, said) {
        case let (h?, s?): return "\(h) Xcode said: \(s)"
        case let (h?, nil): return h
        case let (nil, s?): return s
        default: return nil
        }
    }

    // MARK: Plumbing

    private static func shell(_ exe: String, _ args: [String], timeout: TimeInterval) async -> String {
        await withCheckedContinuation { c in
            DispatchQueue.global().async {
                let p = Process(), pipe = Pipe()
                p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
                p.standardOutput = pipe; p.standardError = pipe
                guard (try? p.run()) != nil else { c.resume(returning: ""); return }
                let pid = p.processIdentifier
                let stopper = DispatchWorkItem { kill(pid, SIGTERM) }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stopper)
                let d = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                stopper.cancel()
                c.resume(returning: String(decoding: d, as: UTF8.self))
            }
        }
    }

    /// One JSON line out, one back, on a fresh connection. `sent` is false when the phone couldn't be reached at
    /// all, so the step certainly didn't run.
    private static func exchange(host: String, port: UInt16, _ body: [String: Any], timeout: Int) async -> (reply: [String: Any]?, sent: Bool) {
        guard var data = try? JSONSerialization.data(withJSONObject: body) else { return (nil, false) }
        data.append(0x0A)
        let payload = data
        let (reply, sent): (Data?, Bool) = await withCheckedContinuation { c in
            DispatchQueue.global().async {
                var hints = addrinfo(), info: UnsafeMutablePointer<addrinfo>?
                hints.ai_socktype = SOCK_STREAM
                guard getaddrinfo(host, "\(port)", &hints, &info) == 0, let ai = info else { c.resume(returning: (nil, false)); return }
                defer { freeaddrinfo(info) }
                let fd = socket(ai.pointee.ai_family, SOCK_STREAM, 0)
                guard fd >= 0 else { c.resume(returning: (nil, false)); return }
                defer { close(fd) }
                var tv = timeval(tv_sec: timeout, tv_usec: 0), one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                guard connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else { c.resume(returning: (nil, false)); return }
                var off = 0
                while off < payload.count {
                    let n = payload.withUnsafeBytes { write(fd, $0.baseAddress! + off, payload.count - off) }
                    guard n > 0 else { c.resume(returning: (nil, true)); return }
                    off += n
                }
                var got = Data(), buf = [UInt8](repeating: 0, count: 65536)
                while got.last != 0x0A {
                    let n = Darwin.read(fd, &buf, buf.count)
                    if n <= 0 { break }
                    got.append(contentsOf: buf[0..<n])
                }
                c.resume(returning: (got.last == 0x0A ? got : nil, true))
            }
        }
        return (reply.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }, sent)
    }
}

/// Saved iPhone steps, replayed without a model. Each `expect` or `set` in a flow is a check: the first one
/// that fails stops the flow and hands back the screen, so the agent only thinks when something is off.
enum PhoneFlow {
    static func url(_ name: String, dir kind: String = "flows") throws -> URL {
        guard name.range(of: "^[A-Za-z0-9_-]{1,60}$", options: .regularExpression) != nil else {
            throw HandsError.message("A flow name is letters, numbers, - and _ only.")
        }
        let dir = Config.supportDir.appendingPathComponent(kind, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name + ".json")
    }

    /// A go-ahead for Share or Send belongs to one run, so it is never saved.
    static func save(_ steps: [[String: Any]], as name: String, dir: String = "flows") throws {
        let clean = steps.map { $0.filter { $0.key != "confirmed" } }
        try JSONSerialization.data(withJSONObject: clean, options: [.prettyPrinted, .sortedKeys]).write(to: url(name, dir: dir), options: .atomic)
    }

    static func load(_ name: String, vars: [String: Any], dir: String = "flows") throws -> [[String: Any]] {
        guard let d = try? Data(contentsOf: url(name, dir: dir)), let steps = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else {
            throw HandsError.message("No saved flow called \"\(name)\".")
        }
        return try fill(steps.map { $0.filter { $0.key != "confirmed" } }, vars: vars)
    }

    /// Puts the values into {{name}} placeholders. Recording and replaying both go through here.
    static func fill(_ steps: [[String: Any]], vars: [String: Any]) throws -> [[String: Any]] {
        try steps.map { step in
            try step.mapValues { v in
                guard var s = v as? String else { return v }
                for (k, x) in vars { s = s.replacingOccurrences(of: "{{\(k)}}", with: "\(x)") }
                if s.range(of: "\\{\\{[A-Za-z0-9_]+\\}\\}", options: .regularExpression) != nil {
                    throw HandsError.message("No value for \(s). Pass it in vars.")
                }
                return s
            }
        }
    }
}
