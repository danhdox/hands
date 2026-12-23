import AppKit
import CryptoKit

/// Works an iPhone directly through Hands' own UI-test runner (ios/HandsPhone), over the developer tunnel.
/// It reads each app's real controls by name and never uses the Mac's pointer, keyboard or focus.
/// Needs Xcode, and a paired iPhone in Developer Mode that is unlocked. A booted simulator works too.
actor PhoneLink {
    static let shared = PhoneLink()

    private struct Device { let id: String, name: String, simulator: Bool }
    private struct Run { let device: Device, port: UInt16, token: String, process: Process, log: URL; var host: String? }
    private var run: Run?
    private var starting: Task<Void, Error>?
    private var lastUse = Date()

    private static let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/hands-phone", isDirectory: true)

    /// Sends one step to the phone, starting the runner first if it isn't up.
    func send(_ step: [String: Any], device: String?) async throws -> [String: Any] {
        try await ensure(device)
        lastUse = Date()
        guard let run, let host = run.host else { throw HandsError.message("The iPhone runner isn't connected.") }
        var body = step
        body["token"] = run.token
        let res = await Self.exchange(host: host, port: run.port, body, timeout: 90)
        lastUse = Date()
        guard let res else {
            let why = Self.reason(run.log)
            stop()
            throw HandsError.message("Lost the iPhone. \(why ?? "It may have been locked or unplugged.") Nothing more was sent; look again before repeating the last step.")
        }
        return res
    }

    func stop() {
        guard let r = run else { return }
        run = nil
        if r.process.isRunning { r.process.terminate() }
    }

    private func ensure(_ wanted: String?) async throws {
        if let starting { try await starting.value }
        if let r = run {
            let same = wanted == nil || wanted!.caseInsensitiveCompare(r.device.name) == .orderedSame || wanted!.caseInsensitiveCompare(r.device.id) == .orderedSame
            if same, r.process.isRunning { return }
            stop()
        }
        let t = Task { try await self.begin(wanted) }
        starting = t
        defer { starting = nil }
        try await t.value
    }

    private func begin(_ wanted: String?) async throws {
        let device = try await Self.pick(wanted)
        if !device.simulator, !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.ScreenContinuity").isEmpty {
            throw HandsError.message("iPhone Mirroring is open, and it can't share the phone with hands_phone. Another agent may be using it. Ask the user before quitting iPhone Mirroring, then try again.")
        }
        let testrun = try await Self.build(for: device)
        let port = UInt16.random(in: 49_200...60_000)
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        let log = Self.cache.appendingPathComponent("run.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcodebuild")
        p.arguments = ["test-without-building", "-xctestrun", testrun.path, "-destination", "id=\(device.id)"]
        // xcodebuild hands TEST_RUNNER_ variables to the runner on the phone. Not arguments, so `ps` never shows the token.
        p.environment = ProcessInfo.processInfo.environment.merging(["TEST_RUNNER_HANDS_TOKEN": token, "TEST_RUNNER_HANDS_PORT": "\(port)"]) { $1 }
        let out = try FileHandle(forWritingTo: log)
        p.standardOutput = out; p.standardError = out
        try p.run()
        run = Run(device: device, port: port, token: token, process: p, log: log, host: device.simulator ? "127.0.0.1" : nil)
        let end = Date().addingTimeInterval(120)
        while Date() < end {
            try await Task.sleep(nanoseconds: 700_000_000)
            guard p.isRunning else { break }
            let host = device.simulator ? "127.0.0.1" : await Self.tunnel(device.id)
            if let host, await Self.exchange(host: host, port: port, ["type": "ping", "token": token], timeout: 3)?["text"] != nil {
                run?.host = host
                lastUse = Date()
                Task { await self.watchIdle(token) }
                return
            }
        }
        let why = Self.reason(log)
        stop()
        throw HandsError.message("Couldn't start on \(device.name). \(why ?? "Check the iPhone is unlocked, awake and connected.") Details: \(log.path)")
    }

    /// Gives the phone back after 10 quiet minutes.
    private func watchIdle(_ token: String) async {
        while let r = run, r.token == token {
            if Date().timeIntervalSince(lastUse) > 600 { stop(); return }
            try? await Task.sleep(nanoseconds: 30_000_000_000)
        }
    }

    // MARK: Devices

    private static func pick(_ wanted: String?) async throws -> Device {
        var all: [Device] = []
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hands-devices-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        _ = await shell("/usr/bin/xcrun", ["devicectl", "list", "devices", "--json-output", tmp.path])
        if let d = try? Data(contentsOf: tmp), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let list = (j["result"] as? [String: Any])?["devices"] as? [[String: Any]] {
            for x in list {
                let hw = x["hardwareProperties"] as? [String: Any], link = x["connectionProperties"] as? [String: Any]
                guard hw?["reality"] as? String == "physical", ["iPhone", "iPad"].contains(hw?["deviceType"] as? String ?? ""),
                      link?["pairingState"] as? String == "paired", let id = hw?["udid"] as? String else { continue }
                all.append(Device(id: id, name: (x["deviceProperties"] as? [String: Any])?["name"] as? String ?? "iPhone", simulator: false))
            }
        }
        let sims = await shell("/usr/bin/xcrun", ["simctl", "list", "devices", "booted", "-j"])
        if let j = try? JSONSerialization.jsonObject(with: Data(sims.utf8)) as? [String: Any], let by = j["devices"] as? [String: [[String: Any]]] {
            for x in by.values.flatMap({ $0 }) {
                if let id = x["udid"] as? String, let n = x["name"] as? String { all.append(Device(id: id, name: n, simulator: true)) }
            }
        }
        if let wanted {
            guard let d = all.first(where: { $0.name.caseInsensitiveCompare(wanted) == .orderedSame || $0.id.caseInsensitiveCompare(wanted) == .orderedSame }) else {
                throw HandsError.message("No paired iPhone or booted simulator called \"\(wanted)\". Available: \(all.map(\.name).joined(separator: ", ")).")
            }
            return d
        }
        let real = all.filter { !$0.simulator }
        if real.count == 1 { return real[0] }
        if real.isEmpty, all.count == 1 { return all[0] }
        throw HandsError.message(all.isEmpty ? "No paired iPhone found. Pair it in Xcode and turn on Developer Mode." : "Say which device: \(all.map(\.name).joined(separator: ", ")).")
    }

    private static func tunnel(_ id: String) async -> String? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hands-tunnel-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        _ = await shell("/usr/bin/xcrun", ["devicectl", "device", "info", "details", "--device", id, "--json-output", tmp.path])
        guard let d = try? Data(contentsOf: tmp), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return ((j["result"] as? [String: Any])?["connectionProperties"] as? [String: Any])?["tunnelIPAddress"] as? String
    }

    // MARK: Building the runner

    /// Builds the runner once per version of its source, signed with the user's own team for a real iPhone.
    private static func build(for device: Device) async throws -> URL {
        let fm = FileManager.default
        guard let src = [Bundle.main.resourceURL?.appendingPathComponent("HandsPhone")].compactMap({ $0 }).first(where: { fm.fileExists(atPath: $0.path) }) else {
            throw HandsError.message("This copy of Hands has no iPhone runner. Rebuild it with scripts/bundle.sh.")
        }
        var hash = SHA256()
        for f in ["App/HandsPhoneApp.swift", "Runner/HandsRunner.swift", "HandsPhone.xcodeproj/project.pbxproj"] {
            hash.update(data: try Data(contentsOf: src.appendingPathComponent(f)))
        }
        let version = hash.finalize().map { String(format: "%02x", $0) }.joined().prefix(12)
        let base = cache.appendingPathComponent("\(device.simulator ? "sim" : "device")-\(version)", isDirectory: true)
        let products = base.appendingPathComponent("out/Build/Products")
        func found() -> URL? { (try? fm.contentsOfDirectory(at: products, includingPropertiesForKeys: nil))?.first { $0.pathExtension == "xctestrun" } }
        if let f = found() { return f }
        let work = base.appendingPathComponent("src")
        try? fm.removeItem(at: base)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try fm.copyItem(at: src, to: work)
        var a = ["build-for-testing", "-project", work.appendingPathComponent("HandsPhone.xcodeproj").path, "-scheme", "HandsPhone",
                 "-destination", device.simulator ? "id=\(device.id)" : "generic/platform=iOS", "-derivedDataPath", base.appendingPathComponent("out").path, "-quiet"]
        if device.simulator { a.append("CODE_SIGNING_ALLOWED=NO") } else {
            let cert = await shell("/bin/sh", ["-c", "security find-certificate -c 'Apple Development' -p | openssl x509 -noout -subject"])
            guard let r = cert.range(of: "OU ?= ?[A-Z0-9]{10}", options: .regularExpression) else {
                throw HandsError.message("No Apple Development certificate on this Mac. Sign in to Xcode with an Apple ID first.")
            }
            let team = String(cert[r].suffix(10))
            a += ["-allowProvisioningUpdates", "DEVELOPMENT_TEAM=\(team)", "HANDS_PHONE_ID=app.hands.phone.\(team.lowercased())"]
        }
        let text = await shell("/usr/bin/xcodebuild", a)
        guard let f = found() else {
            let err = text.split(separator: "\n").filter { $0.contains("error:") }.prefix(3).joined(separator: "\n")
            throw HandsError.message("Couldn't build the iPhone runner.\n\(err.isEmpty ? String(text.suffix(400)) : err)")
        }
        return f
    }

    /// The part of xcodebuild's log a person can act on.
    private static func reason(_ log: URL) -> String? {
        guard let t = try? String(contentsOf: log, encoding: .utf8) else { return nil }
        let low = t.lowercased()
        if low.contains("passcode protected") || low.contains("device is locked") || low.contains("to be unlocked") || low.contains("unlock ") { return "The iPhone is locked. Ask the user to unlock it." }
        if low.contains("ui automation") && low.contains("enable") { return "Turn on Settings > Developer > Enable UI Automation on the iPhone." }
        if low.contains("developer mode") { return "Turn on Developer Mode on the iPhone." }
        if low.contains("not been explicitly trusted") { return "On the iPhone, trust the developer in Settings > General > VPN & Device Management." }
        return t.split(separator: "\n").last { $0.contains("error:") }.map(String.init)
    }

    // MARK: Plumbing

    private static func shell(_ exe: String, _ args: [String]) async -> String {
        await withCheckedContinuation { c in
            DispatchQueue.global().async {
                let p = Process(), pipe = Pipe()
                p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
                p.standardOutput = pipe; p.standardError = pipe
                guard (try? p.run()) != nil else { c.resume(returning: ""); return }
                let d = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                c.resume(returning: String(decoding: d, as: UTF8.self))
            }
        }
    }

    /// One JSON line out, one back, on a fresh connection.
    private static func exchange(host: String, port: UInt16, _ body: [String: Any], timeout: Int) async -> [String: Any]? {
        guard var data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        data.append(0x0A)
        let payload = data
        let reply: Data? = await withCheckedContinuation { c in
            DispatchQueue.global().async {
                var hints = addrinfo(), info: UnsafeMutablePointer<addrinfo>?
                hints.ai_socktype = SOCK_STREAM
                guard getaddrinfo(host, "\(port)", &hints, &info) == 0, let ai = info else { c.resume(returning: nil); return }
                defer { freeaddrinfo(info) }
                let fd = socket(ai.pointee.ai_family, SOCK_STREAM, 0)
                guard fd >= 0 else { c.resume(returning: nil); return }
                defer { close(fd) }
                var tv = timeval(tv_sec: timeout, tv_usec: 0), one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                guard connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else { c.resume(returning: nil); return }
                var off = 0
                while off < payload.count {
                    let n = payload.withUnsafeBytes { write(fd, $0.baseAddress! + off, payload.count - off) }
                    guard n > 0 else { c.resume(returning: nil); return }
                    off += n
                }
                var got = Data(), buf = [UInt8](repeating: 0, count: 65536)
                while got.last != 0x0A {
                    let n = Darwin.read(fd, &buf, buf.count)
                    if n <= 0 { break }
                    got.append(contentsOf: buf[0..<n])
                }
                c.resume(returning: got.last == 0x0A ? got : nil)
            }
        }
        return reply.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }
}

/// Saved iPhone steps, replayed without a model. Each `expect` or `set` in a flow is a check: the first one
/// that fails stops the flow and hands back the screen, so the agent only thinks when something is off.
enum PhoneFlow {
    static func url(_ name: String) throws -> URL {
        guard name.range(of: "^[A-Za-z0-9_-]{1,60}$", options: .regularExpression) != nil else {
            throw HandsError.message("A flow name is letters, numbers, - and _ only.")
        }
        let dir = Config.supportDir.appendingPathComponent("flows", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name + ".json")
    }

    /// A go-ahead for Share or Send belongs to one run, so it is never saved.
    static func save(_ steps: [[String: Any]], as name: String) throws {
        let clean = steps.map { $0.filter { $0.key != "confirmed" } }
        try JSONSerialization.data(withJSONObject: clean, options: [.prettyPrinted, .sortedKeys]).write(to: url(name), options: .atomic)
    }

    static func load(_ name: String, vars: [String: Any]) throws -> [[String: Any]] {
        guard let d = try? Data(contentsOf: url(name)), let steps = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else {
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
