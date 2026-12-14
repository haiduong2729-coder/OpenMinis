import Foundation

/// Audit log cục bộ cho mọi action iCTRL mà agent gọi.
///
/// Spec: "Local exportable audit log of every iCTRL action invoked by the agent,
/// with inline screenshot previews in chat." Log nằm trong app, không gửi đi đâu.
public actor ICTRLAuditLog {
    public static let shared = ICTRLAuditLog()

    public struct Entry: Sendable, Codable, Identifiable, Equatable {
        public enum Kind: String, Sendable, Codable {
            case pair, rpc, disconnect, error
        }
        public var id: UUID = UUID()
        public var kind: Kind
        public var method: String
        public var summary: String
        public var date: Date = Date()
        public var duration: TimeInterval?
        public var success: Bool = true
        /// Đường dẫn file ảnh (JPEG) nếu action trả screenshot, để chat hiện preview.
        public var screenshotPath: String?
    }

    private var entries: [Entry] = []
    private let capacity = 2000
    private let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let dir = base.appendingPathComponent("OpenCodeMinis", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("ictrl-audit.jsonl")
        }
        load()
    }

    public func append(_ entry: Entry) {
        entries.append(entry)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        persist(entry)
    }

    public func all() -> [Entry] { entries }

    public func clear() {
        entries.removeAll()
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Xuất JSONL để người dùng chia sẻ khi cần (không tự upload).
    public func exportJSONL() -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return entries.compactMap { entry in
            guard let data = try? encoder.encode(entry) else { return nil }
            return String(data: data, encoding: .utf8)
        }.joined(separator: "\n")
    }

    private func persist(_ entry: Entry) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entry),
              let line = String(data: data, encoding: .utf8) else { return }
        let text = line + "\n"
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? Data(text.utf8).write(to: fileURL)
        }
    }

    private func load() {
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = raw.split(separator: "\n").compactMap {
            try? decoder.decode(Entry.self, from: Data($0.utf8))
        }
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }
}
