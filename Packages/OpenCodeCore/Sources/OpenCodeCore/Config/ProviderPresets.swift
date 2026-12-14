import Foundation

/// Preset provider dựng sẵn để người dùng khỏi gõ tay.
///
/// Chỉ những giá trị **đã đối chiếu được với source upstream** mới được hardcode:
/// - Zen base URL + 3 đường dẫn protocol: `.opencode/agent/translator.md:862-866`
///   (`https://opencode.ai/zen/v1/chat/completions`, `/messages`, `/responses`,
///   `/models/<id>`) → base = `https://opencode.ai/zen/v1`.
/// - Model id mẫu cho Zen: `opencode/gpt-5.1-codex`, `opencode/gpt-5.2-codex`,
///   `opencode/kimi-k2`, `gemini-3-flash`, `gemini-3-pro` (cùng file).
/// - `anthropic-version: 2023-06-01`: `packages/ai/src/protocols/anthropic-messages.ts:1575`.
///
/// Những gì **không** có trong source (ví dụ base URL của "OpenCode Go") thì để trống
/// và bắt người dùng nhập — thà bắt nhập còn hơn bịa ra một URL không tồn tại.
public enum ProviderPresets {

    public static let all: [OpenCodeProviderProfile] = [
        openCodeZen,
        openCodeGo,
        openAI,
        anthropic,
        openAICompatible,
    ]

    // MARK: OpenCode Zen

    public static let openCodeZen = OpenCodeProviderProfile(
        id: "opencode-zen",
        displayName: "OpenCode Zen",
        packageName: "@opencode/ai/providers/openai-compatible",
        baseURL: "https://opencode.ai/zen/v1",
        wire: .openAIChat,
        extraHeaders: [:],
        quirks: .default,
        models: [
            OpenCodeModelProfile(id: "gpt-5.1-codex", supportsReasoning: true),
            OpenCodeModelProfile(id: "gpt-5.2-codex", supportsReasoning: true),
            OpenCodeModelProfile(id: "kimi-k2"),
            OpenCodeModelProfile(id: "gemini-3-flash", supportsVision: true),
            OpenCodeModelProfile(id: "gemini-3-pro", supportsVision: true),
        ],
        defaultModelID: "gpt-5.1-codex",
        isPreset: true
    )

    // MARK: OpenCode Go

    /// Go là gói entitlement riêng; source không chứa base URL của nó, nên preset
    /// để trống `baseURL` và UI bắt nhập (kèm ghi chú "lấy từ trang quản lý gói Go").
    public static let openCodeGo = OpenCodeProviderProfile(
        id: "opencode-go",
        displayName: "OpenCode Go",
        packageName: "@opencode/ai/providers/openai-compatible",
        baseURL: "",
        wire: .openAIChat,
        quirks: .default,
        models: [],
        isPreset: true
    )

    // MARK: OpenAI

    public static let openAI = OpenCodeProviderProfile(
        id: "openai",
        displayName: "OpenAI",
        packageName: "@ai-sdk/openai",
        baseURL: "https://api.openai.com/v1",
        wire: .openAIResponses,
        quirks: .default,
        models: [
            OpenCodeModelProfile(id: "gpt-5.1-codex", supportsReasoning: true),
            OpenCodeModelProfile(id: "gpt-4.1", contextWindow: 1_047_576, supportsVision: true),
        ],
        defaultModelID: "gpt-5.1-codex",
        isPreset: true
    )

    // MARK: Anthropic

    public static let anthropic = OpenCodeProviderProfile(
        id: "anthropic",
        displayName: "Anthropic",
        packageName: "@ai-sdk/anthropic",
        baseURL: "https://api.anthropic.com",
        wire: .anthropicMessages,
        extraHeaders: ["anthropic-version": "2023-06-01"],
        quirks: .default,
        models: [
            OpenCodeModelProfile(id: "claude-sonnet-4-5", contextWindow: 200_000, supportsReasoning: true, supportsVision: true),
            OpenCodeModelProfile(id: "claude-opus-4-1", contextWindow: 200_000, supportsReasoning: true, supportsVision: true),
        ],
        defaultModelID: "claude-sonnet-4-5",
        isPreset: true
    )

    // MARK: OpenAI-compatible tự nhập

    public static let openAICompatible = OpenCodeProviderProfile(
        id: "custom",
        displayName: "OpenAI-compatible (tự nhập)",
        baseURL: "",
        wire: .openAIChat,
        // Bật sẵn cờ strict hay gặp nhất để endpoint khó tính không trả 400.
        quirks: ProviderQuirks(stripPromptCacheKey: true, stripParallelToolCalls: true, stripStore: true),
        models: [],
        isPreset: true
    )

    /// Preset "strict như NVIDIA NIM": endpoint từ chối field lạ.
    public static func strictQuirks() -> ProviderQuirks {
        ProviderQuirks(stripPromptCacheKey: true,
                       stripParallelToolCalls: true,
                       stripStore: true,
                       stripStreamUsage: true,
                       useMaxCompletionTokens: false,
                       sendAffinityHeaders: true,
                       sendProjectHeader: false)
    }
}
