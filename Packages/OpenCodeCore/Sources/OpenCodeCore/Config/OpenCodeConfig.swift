import Foundation

// MARK: - Wire protocol

/// Ba wire protocol mà `anomalyco/opencode` nói được, cộng preset OpenCode Go/Zen
/// (Go/Zen chỉ là provider dùng một trong ba protocol trên với base URL + entitlement riêng).
public enum WireProtocol: String, Codable, Sendable, CaseIterable {
    case openAIChat          = "openai-chat"          // POST /chat/completions (SSE)
    case openAIResponses     = "openai-responses"     // POST /responses (SSE)
    case anthropicMessages   = "anthropic-messages"   // POST /v1/messages (SSE)

    public var displayName: String {
        switch self {
        case .openAIChat:        return "OpenAI Chat Completions"
        case .openAIResponses:   return "OpenAI Responses"
        case .anthropicMessages: return "Anthropic Messages"
        }
    }
}

// MARK: - Identity (User-Agent + x-opencode-client)

/// Danh tính OpenCode gửi lên provider.
///
/// Đối chiếu `packages/core/src/app.ts`:
/// ```ts
/// export function useragent(app) { return `opencode/${app.channel}/${app.version}/${app.name}` }
/// ```
/// và `session/model-request.ts`: `"x-opencode-client": app.name`.
///
/// Lưu ý: bản CLI build ra binary dùng `--user-agent=opencode/${channel}/${version}/cli`
/// (`packages/cli/script/build.ts:235`) tức `name = "cli"`. Vì vậy mặc định ở đây
/// là `channel = "cli"`, `name = "cli"`; người dùng đổi được (desktop, v.v.).
public struct OpenCodeIdentity: Codable, Sendable, Equatable {
    public var channel: String
    public var version: String
    public var name: String

    public init(channel: String = "cli", version: String = OpenCodeIdentity.defaultVersion, name: String = "cli") {
        self.channel = channel
        self.version = version
        self.name = name
    }

    /// Version upstream mà app đang giả lập. Cập nhật khi OpenCode ra bản mới —
    /// đây là giá trị *cấu hình*, không phải hằng số bí mật.
    public static let defaultVersion = "1.18.0"

    /// `opencode/<channel>/<version>/<name>`
    public var userAgent: String { "opencode/\(channel)/\(version)/\(name)" }
}

// MARK: - Quirk flags

/// Cờ "khó tính" theo từng provider. Mặc định tắt hết; bật khi endpoint strict
/// trả 400 vì field lạ (ví dụ NVIDIA NIM không nhận `prompt_cache_key`).
public struct ProviderQuirks: Codable, Sendable, Equatable {
    /// Bỏ `prompt_cache_key` khỏi body (OpenAI-compatible strict như NVIDIA NIM).
    public var stripPromptCacheKey: Bool
    /// Bỏ `parallel_tool_calls` khi không có tool.
    public var stripParallelToolCalls: Bool
    /// Bỏ `store: false` (một số endpoint không nhận).
    public var stripStore: Bool
    /// Không gửi `stream_options.include_usage`.
    public var stripStreamUsage: Bool
    /// Tên field max tokens: `max_tokens` (mặc định) hoặc `max_completion_tokens`.
    public var useMaxCompletionTokens: Bool
    /// Gửi `x-session-affinity` / `x-opencode-session` (mặc định bật, upstream luôn gửi).
    public var sendAffinityHeaders: Bool
    /// Gửi `x-opencode-project` (upstream luôn gửi; một số gateway lạ chặn header lạ).
    public var sendProjectHeader: Bool

    public init(stripPromptCacheKey: Bool = false,
                stripParallelToolCalls: Bool = false,
                stripStore: Bool = false,
                stripStreamUsage: Bool = false,
                useMaxCompletionTokens: Bool = false,
                sendAffinityHeaders: Bool = true,
                sendProjectHeader: Bool = true) {
        self.stripPromptCacheKey = stripPromptCacheKey
        self.stripParallelToolCalls = stripParallelToolCalls
        self.stripStore = stripStore
        self.stripStreamUsage = stripStreamUsage
        self.useMaxCompletionTokens = useMaxCompletionTokens
        self.sendAffinityHeaders = sendAffinityHeaders
        self.sendProjectHeader = sendProjectHeader
    }

    public static let `default` = ProviderQuirks()
}

// MARK: - Model

public struct OpenCodeModelProfile: Codable, Sendable, Equatable, Identifiable {
    public var id: String                 // gửi lên provider làm `model`
    public var displayName: String
    public var contextWindow: Int?
    public var outputLimit: Int?
    public var supportsTools: Bool
    public var supportsReasoning: Bool
    public var supportsVision: Bool

    public init(id: String, displayName: String? = nil, contextWindow: Int? = nil,
                outputLimit: Int? = nil, supportsTools: Bool = true,
                supportsReasoning: Bool = false, supportsVision: Bool = false) {
        self.id = id
        self.displayName = displayName ?? id
        self.contextWindow = contextWindow
        self.outputLimit = outputLimit
        self.supportsTools = supportsTools
        self.supportsReasoning = supportsReasoning
        self.supportsVision = supportsVision
    }
}

// MARK: - Provider profile

/// Một provider đã cấu hình trên iPhone. **Không chứa API key** — chỉ chứa
/// account name trong Keychain (`apiKeyAccount`).
public struct OpenCodeProviderProfile: Codable, Sendable, Equatable, Identifiable {
    public var id: String                       // "opencode", "anthropic", "nvidia"…
    public var displayName: String
    /// Field `package` (schema hiện hành) — giữ `npm` cũ để import config cũ.
    public var packageName: String?
    public var legacyNPM: String?
    public var baseURL: String
    public var wire: WireProtocol
    /// Header tĩnh + template (`{{session_id}}`, `{{request_id}}`, `{{project_id}}`, `{{affinity}}`).
    public var extraHeaders: [String: String]
    /// Override User-Agent riêng cho provider này (không bao giờ bị ghi đè âm thầm —
    /// đây là fix cho bug upstream #24594 mà spec nhắc).
    public var userAgentOverride: String?
    public var identity: OpenCodeIdentity
    public var quirks: ProviderQuirks
    public var models: [OpenCodeModelProfile]
    public var defaultModelID: String?
    public var apiKeyAccount: String            // Keychain account
    public var isPreset: Bool

    public init(id: String,
                displayName: String,
                packageName: String? = nil,
                legacyNPM: String? = nil,
                baseURL: String,
                wire: WireProtocol,
                extraHeaders: [String: String] = [:],
                userAgentOverride: String? = nil,
                identity: OpenCodeIdentity = .init(),
                quirks: ProviderQuirks = .default,
                models: [OpenCodeModelProfile] = [],
                defaultModelID: String? = nil,
                apiKeyAccount: String? = nil,
                isPreset: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.packageName = packageName
        self.legacyNPM = legacyNPM
        self.baseURL = baseURL
        self.wire = wire
        self.extraHeaders = extraHeaders
        self.userAgentOverride = userAgentOverride
        self.identity = identity
        self.quirks = quirks
        self.models = models
        self.defaultModelID = defaultModelID
        self.apiKeyAccount = apiKeyAccount ?? KeychainAccount.providerAPIKey(id)
        self.isPreset = isPreset
    }

    /// User-Agent thực gửi đi: override > identity.
    public var effectiveUserAgent: String { userAgentOverride ?? identity.userAgent }

    public var effectiveDefaultModel: OpenCodeModelProfile? {
        if let defaultModelID, let match = models.first(where: { $0.id == defaultModelID }) { return match }
        return models.first
    }
}
