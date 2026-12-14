import Foundation

/// Session ổn định suốt conversation: một `ses_<26>` cho mỗi cuộc, giữ nguyên
/// khi app restart (lưu ra file JSON trong Application Support).
public struct OpenCodeSession: Sendable, Codable, Identifiable, Equatable {
    public var id: String                   // ses_…
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var projectID: String
    public var parentID: String?
    public var messages: [StoredMessage]
    public var usage: TokenUsage
    public var providerID: String?
    public var modelID: String?

    public struct StoredMessage: Sendable, Codable, Equatable, Identifiable {
        public var id: String
        public var role: OpenCodeRole
        public var parts: [StoredPart]

        public init(id: String, role: OpenCodeRole, parts: [StoredPart]) {
            self.id = id
            self.role = role
            self.parts = parts
        }
    }

    public enum StoredPart: Sendable, Codable, Equatable {
        case text(String)
        case reasoning(String)
        case toolCall(id: String, name: String, argumentsJSON: String)
        case toolResult(toolCallID: String, content: String, isError: Bool)
        case image(mimeType: String, base64: String)

        private enum CodingKeys: String, CodingKey { case kind, text, id, name, argumentsJSON, toolCallID, content, isError, mimeType, base64 }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .text(let value):
                try container.encode("text", forKey: .kind)
                try container.encode(value, forKey: .text)
            case .reasoning(let value):
                try container.encode("reasoning", forKey: .kind)
                try container.encode(value, forKey: .text)
            case .toolCall(let id, let name, let argumentsJSON):
                try container.encode("toolCall", forKey: .kind)
                try container.encode(id, forKey: .id)
                try container.encode(name, forKey: .name)
                try container.encode(argumentsJSON, forKey: .argumentsJSON)
            case .toolResult(let callID, let content, let isError):
                try container.encode("toolResult", forKey: .kind)
                try container.encode(callID, forKey: .toolCallID)
                try container.encode(content, forKey: .content)
                try container.encode(isError, forKey: .isError)
            case .image(let mimeType, let base64):
                try container.encode("image", forKey: .kind)
                try container.encode(mimeType, forKey: .mimeType)
                try container.encode(base64, forKey: .base64)
            }
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let kind = try container.decode(String.self, forKey: .kind)
            switch kind {
            case "text":
                self = .text(try container.decode(String.self, forKey: .text))
            case "reasoning":
                self = .reasoning(try container.decode(String.self, forKey: .text))
            case "toolCall":
                self = .toolCall(id: try container.decode(String.self, forKey: .id),
                                 name: try container.decode(String.self, forKey: .name),
                                 argumentsJSON: try container.decode(String.self, forKey: .argumentsJSON))
            case "toolResult":
                self = .toolResult(toolCallID: try container.decode(String.self, forKey: .toolCallID),
                                   content: try container.decode(String.self, forKey: .content),
                                   isError: try container.decodeIfPresent(Bool.self, forKey: .isError) ?? false)
            case "image":
                self = .image(mimeType: try container.decode(String.self, forKey: .mimeType),
                              base64: try container.decode(String.self, forKey: .base64))
            default:
                self = .text("")
            }
        }
    }

    public init(id: String = OpenCodeIdentifier.sessionID(),
                title: String = "New session",
                projectID: String = "global",
                parentID: String? = nil,
                providerID: String? = nil,
                modelID: String? = nil) {
        self.id = id
        self.title = title
        self.createdAt = Date()
        self.updatedAt = Date()
        self.projectID = projectID
        self.parentID = parentID
        self.messages = []
        self.usage = TokenUsage()
        self.providerID = providerID
        self.modelID = modelID
    }

    /// Chuyển sang message engine dùng.
    public func engineMessages() -> [OpenCodeMessage] {
        messages.map { stored in
            OpenCodeMessage(id: stored.id, role: stored.role, parts: stored.parts.map { part in
                switch part {
                case .text(let value): return .text(value)
                case .reasoning(let value): return .reasoning(value)
                case .toolCall(let id, let name, let args): return .toolCall(id: id, name: name, argumentsJSON: args)
                case .toolResult(let callID, let content, let isError): return .toolResult(toolCallID: callID, content: content, isError: isError)
                case .image(let mime, let base64): return .imageBase64(mimeType: mime, data: base64)
                }
            })
        }
    }

    public mutating func append(_ message: OpenCodeMessage) {
        let stored = StoredMessage(id: message.id, role: message.role, parts: message.parts.map { part in
            switch part {
            case .text(let value): return .text(value)
            case .reasoning(let value): return .reasoning(value)
            case .toolCall(let id, let name, let args): return .toolCall(id: id, name: name, argumentsJSON: args)
            case .toolResult(let callID, let content, let isError): return .toolResult(toolCallID: callID, content: content, isError: isError)
            case .imageBase64(let mime, let base64): return .image(mimeType: mime, base64: base64)
            }
        })
        messages.append(stored)
        updatedAt = Date()
    }
}

/// Quản lý nhiều session + persistence.
public actor OpenCodeSessionManager {
    private var sessions: [String: OpenCodeSession] = [:]
    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(directory: URL? = nil) {
        let base = directory ?? (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory()))
        let dir = base.appendingPathComponent("OpenCodeMinis", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("sessions.json")

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        if let data = try? Data(contentsOf: fileURL),
           let loaded = try? decoder.decode([String: OpenCodeSession].self, from: data) {
            self.sessions = loaded
        }
    }

    public func create(title: String = "New session",
                       projectID: String = "global",
                       parentID: String? = nil,
                       providerID: String? = nil,
                       modelID: String? = nil) -> OpenCodeSession {
        let session = OpenCodeSession(title: title, projectID: projectID,
                                      parentID: parentID,
                                      providerID: providerID, modelID: modelID)
        sessions[session.id] = session
        persist()
        return session
    }

    public func session(_ id: String) -> OpenCodeSession? { sessions[id] }

    public func allSessions() -> [OpenCodeSession] {
        sessions.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func update(_ session: OpenCodeSession) {
        var copy = session
        copy.updatedAt = Date()
        sessions[copy.id] = copy
        persist()
    }

    public func delete(_ id: String) {
        sessions.removeValue(forKey: id)
        persist()
    }

    private func persist() {
        guard let data = try? encoder.encode(sessions) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
