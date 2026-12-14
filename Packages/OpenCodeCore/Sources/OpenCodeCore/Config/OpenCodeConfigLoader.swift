import Foundation

/// Import / export `opencode.json` theo schema hiện hành của `anomalyco/opencode`.
///
/// Những điểm **đã kiểm chứng trong source** (khác với mô tả trong spec, xem
/// `ARCHITECTURE_DIFF.md`):
/// - Khoá cấu hình bây giờ là **`providers`** (số nhiều) — `packages/schema/src/config.ts:120`.
///   Bản cũ dùng `provider` (số ít) với field `npm`; loader đọc được **cả hai**.
/// - Field package bây giờ là **`package`** (`packages/schema/src/provider.ts:126`);
///   `npm` chỉ còn trong config cũ.
/// - `baseURL` / `headers` nằm trong `options` ở config kiểu cũ và ở top-level
///   (`Provider.Overlays`) ở schema mới — loader chấp nhận cả hai vị trí.
/// - `models` có thể là object `{ "<id>": {name, limit:{context,output}} }` hoặc array.
public enum OpenCodeConfigLoader {

    public struct ImportResult: Sendable {
        public var profiles: [OpenCodeProviderProfile]
        public var defaultModel: String?        // "providerID/modelID"
        public var warnings: [String]
    }

    // MARK: - Import

    public static func importJSON(_ data: Data) throws -> ImportResult {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenCodeError.badConfig("opencode.json phải là JSON object")
        }
        var warnings: [String] = []
        var profiles: [OpenCodeProviderProfile] = []

        // `providers` (mới) trước, rồi `provider` (cũ) — cái sau không ghi đè cái trước.
        var blocks: [String: Any] = [:]
        if let modern = root["providers"] as? [String: Any] { blocks.merge(modern) { current, _ in current } }
        if let legacy = root["provider"] as? [String: Any] {
            for (key, value) in legacy where blocks[key] == nil { blocks[key] = value }
        }
        if blocks.isEmpty { warnings.append("Không thấy block `providers`/`provider` nào.") }

        for (id, raw) in blocks.sorted(by: { $0.key < $1.key }) {
            guard let block = raw as? [String: Any] else {
                warnings.append("Provider “\(id)” không phải object — bỏ qua.")
                continue
            }
            let options = block["options"] as? [String: Any] ?? [:]

            // baseURL: top-level (schema mới) hoặc trong options (config cũ).
            let baseURL = (block["baseURL"] as? String)
                ?? (options["baseURL"] as? String)
                ?? ""

            // headers: top-level `headers` hoặc `options.headers`.
            let headers = (block["headers"] as? [String: String])
                ?? (options["headers"] as? [String: String])
                ?? [:]

            let packageName = block["package"] as? String
            let npm = block["npm"] as? String
            let wire = inferWire(packageName: packageName ?? npm, baseURL: baseURL)

            var models: [OpenCodeModelProfile] = []
            if let modelDict = block["models"] as? [String: Any] {
                for (modelID, rawModel) in modelDict.sorted(by: { $0.key < $1.key }) {
                    models.append(parseModel(id: modelID, raw: rawModel))
                }
            } else if let modelArray = block["models"] as? [[String: Any]] {
                for rawModel in modelArray {
                    guard let modelID = rawModel["id"] as? String else { continue }
                    models.append(parseModel(id: modelID, raw: rawModel))
                }
            }

            let displayName = (block["name"] as? String) ?? id
            if baseURL.isEmpty {
                warnings.append("Provider “\(id)” thiếu baseURL — cần nhập trước khi dùng.")
            }
            profiles.append(OpenCodeProviderProfile(
                id: id,
                displayName: displayName,
                packageName: packageName,
                legacyNPM: npm,
                baseURL: baseURL,
                wire: wire,
                extraHeaders: headers,
                models: models
            ))
        }

        // `model` mặc định dạng "provider/model".
        let defaultModel = root["model"] as? String
        if let defaultModel, !defaultModel.contains("/") {
            warnings.append("`model` phải có dạng \"provider/model\", nhận: \(defaultModel)")
        }

        return ImportResult(profiles: profiles, defaultModel: defaultModel, warnings: warnings)
    }

    private static func parseModel(id: String, raw: Any) -> OpenCodeModelProfile {
        guard let dict = raw as? [String: Any] else { return OpenCodeModelProfile(id: id) }
        let limit = dict["limit"] as? [String: Any] ?? [:]
        return OpenCodeModelProfile(
            id: id,
            displayName: (dict["name"] as? String) ?? id,
            contextWindow: limit["context"] as? Int,
            outputLimit: limit["output"] as? Int,
            supportsTools: (dict["tool_call"] as? Bool) ?? true,
            supportsReasoning: (dict["reasoning"] as? Bool) ?? false,
            supportsVision: ((dict["attachment"] as? Bool) ?? false) || ((dict["vision"] as? Bool) ?? false)
        )
    }

    /// Suy ra wire protocol từ tên package `@ai-sdk/*`; người dùng luôn đổi lại được trong UI.
    static func inferWire(packageName: String?, baseURL: String) -> WireProtocol {
        let name = (packageName ?? "").lowercased()
        if name.contains("anthropic") { return .anthropicMessages }
        if name.contains("openai-compatible") || name.contains("openrouter") { return .openAIChat }
        if name.contains("google") || name.contains("gemini") { return .openAIChat }
        if name.contains("openai") { return .openAIResponses }
        if baseURL.contains("/zen/v1") { return .openAIChat }
        return .openAIChat
    }

    // MARK: - Export

    /// Xuất lại `opencode.json` **không kèm key** (key chỉ nằm trong Keychain).
    public static func export(profiles: [OpenCodeProviderProfile], defaultModel: String?) throws -> Data {
        var providers: [String: Any] = [:]
        for profile in profiles {
            var block: [String: Any] = [
                "name": profile.displayName,
                "baseURL": profile.baseURL,
            ]
            if let packageName = profile.packageName { block["package"] = packageName }
            if let npm = profile.legacyNPM { block["npm"] = npm }
            if !profile.extraHeaders.isEmpty { block["headers"] = profile.extraHeaders }
            if !profile.models.isEmpty {
                var models: [String: Any] = [:]
                for model in profile.models {
                    var entry: [String: Any] = ["name": model.displayName]
                    var limit: [String: Any] = [:]
                    if let context = model.contextWindow { limit["context"] = context }
                    if let output = model.outputLimit { limit["output"] = output }
                    if !limit.isEmpty { entry["limit"] = limit }
                    models[model.id] = entry
                }
                block["models"] = models
            }
            providers[profile.id] = block
        }
        var root: [String: Any] = ["$schema": "https://opencode.ai/config.json", "providers": providers]
        if let defaultModel { root["model"] = defaultModel }
        return try JSONSerialization.data(withJSONObject: root,
                                          options: [.prettyPrinted, .sortedKeys])
    }
}

// MARK: - Header templating

/// Render `extraHeaders` với token động.
///
/// Token hỗ trợ (spec §1): `{{session_id}}`, `{{request_id}}`, `{{project_id}}`, `{{affinity}}`.
/// Không có token nào khác được thay — chuỗi lạ giữ nguyên để người dùng thấy mình gõ sai.
public enum HeaderTemplate {
    public static func render(_ template: String,
                              sessionID: String,
                              requestID: String,
                              projectID: String,
                              affinity: String) -> String {
        var output = template
        let map = [
            "{{session_id}}": sessionID,
            "{{request_id}}": requestID,
            "{{project_id}}": projectID,
            "{{affinity}}": affinity,
        ]
        for (token, value) in map {
            output = output.replacingOccurrences(of: token, with: value)
        }
        return output
    }

    public static func render(_ headers: [String: String],
                              sessionID: String,
                              requestID: String,
                              projectID: String,
                              affinity: String) -> [String: String] {
        headers.mapValues {
            render($0, sessionID: sessionID, requestID: requestID,
                   projectID: projectID, affinity: affinity)
        }
    }
}
