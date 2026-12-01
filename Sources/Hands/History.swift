import Foundation
import Combine

/// One line of the shared conversation: what the user asked, what an agent said or did.
struct HistoryEntry: Codable, Identifiable {
    var id = UUID()
    let at: Date
    let agent: Int        // 0 for the user's own words that started no agent
    let role: Role
    let text: String

    enum Role: String, Codable {
        case user, hands, did
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Role(rawValue: raw) ?? .user   // older files used a name for the user
        }
    }
}

/// The memory every agent shares, kept on disk so Hands understands follow-ups
/// ("do the same in the other window", "send it") across agents and launches.
@MainActor
final class History: ObservableObject {
    static let shared = History()

    @Published private(set) var entries: [HistoryEntry] = []
    private let url = Config.supportDir.appendingPathComponent("history.jsonl")
    private let keep = 400

    private init() {
        guard let data = try? String(contentsOf: url, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = data.split(separator: "\n").suffix(keep).compactMap {
            try? decoder.decode(HistoryEntry.self, from: Data($0.utf8))
        }
    }

    func add(_ role: HistoryEntry.Role, _ text: String, agent: Int) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let entry = HistoryEntry(at: Date(), agent: agent, role: role, text: t)
        entries.append(entry)
        if entries.count > keep { entries.removeFirst(entries.count - keep) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let line = try? encoder.encode(entry) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(line + Data("\n".utf8))
            try? h.close()
        } else {
            try? (line + Data("\n".utf8)).write(to: url)
        }
    }

    func clear() {
        entries.removeAll()
        try? FileManager.default.removeItem(at: url)
    }

    /// Recent history as plain lines for the model, newest last.
    func context(limit: Int = 24) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return entries.suffix(limit).map { e in
            let who: String
            switch e.role {
            case .user: who = "User"
            case .hands: who = "Hands #\(e.agent)"
            case .did: who = "Hands #\(e.agent) did"
            }
            return "[\(f.string(from: e.at))] \(who): \(e.text)"
        }.joined(separator: "\n")
    }
}
