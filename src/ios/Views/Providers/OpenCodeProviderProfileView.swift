import SwiftUI
import OpenCodeCore

/// Editor cho một "OpenCode Provider Profile" — thêm vào Settings của OpenMinis.
///
/// Chèn vào `Views/Providers/ProviderInstancesView.swift` bằng một
/// `NavigationLink("OpenCode Provider…") { OpenCodeProviderProfileView(...) }`.
/// Không sửa view nào khác của OpenMinis.
struct OpenCodeProviderProfileView: View {
    @State private var profile: OpenCodeProviderProfile
    @State private var apiKey: String = ""
    @State private var status: Status = .idle
    @State private var importSheet = false
    @State private var newHeaderKey = ""
    @State private var newHeaderValue = ""

    private let keychain = KeychainStore(service: "app.opencodominis.providers")
    private let onSave: (OpenCodeProviderProfile) -> Void

    enum Status: Equatable {
        case idle
        case testing
        case ok(String)
        case failed(String)
    }

    init(profile: OpenCodeProviderProfile,
         onSave: @escaping (OpenCodeProviderProfile) -> Void = { _ in }) {
        _profile = State(initialValue: profile)
        self.onSave = onSave
    }

    var body: some View {
        Form {
            Section("Nhận diện gửi provider") {
                LabeledContent("User-Agent") {
                    Text(profile.effectiveUserAgent)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                TextField("Override User-Agent (để trống = mặc định)",
                          text: Binding(
                            get: { profile.userAgentOverride ?? "" },
                            set: { profile.userAgentOverride = $0.isEmpty ? nil : $0 }))
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                TextField("channel", text: $profile.identity.channel)
                TextField("version", text: $profile.identity.version)
                TextField("client name", text: $profile.identity.name)
            } footer: {
                Text("Header gửi kèm: x-opencode-session-id, x-opencode-session, x-session-affinity, x-opencode-client, x-opencode-project (khớp session/model-request.ts).")
            }

            Section("Kết nối") {
                TextField("Base URL", text: $profile.baseURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("Wire protocol", selection: $profile.wire) {
                    ForEach(WireProtocol.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                SecureField("API key (lưu vào Keychain)", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    Task { await testConnection() }
                } label: {
                    HStack {
                        Text("Test bằng một lượt suy luận thật")
                        Spacer()
                        if status == .testing { ProgressView() }
                    }
                }
                .disabled(status == .testing || profile.baseURL.isEmpty)

                switch status {
                case .ok(let text): Text("OK: \(text)").foregroundStyle(.green).font(.footnote)
                case .failed(let text): Text(text).foregroundStyle(.red).font(.footnote)
                default: EmptyView()
                }
            }

            Section("Header tuỳ chỉnh") {
                ForEach(profile.extraHeaders.keys.sorted(), id: \.self) { key in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(key).font(.system(.footnote, design: .monospaced))
                            Text(profile.extraHeaders[key] ?? "").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            profile.extraHeaders.removeValue(forKey: key)
                        } label: { Image(systemName: "trash") }
                    }
                }
                HStack {
                    TextField("Header", text: $newHeaderKey).textInputAutocapitalization(.never)
                    TextField("Giá trị", text: $newHeaderValue).textInputAutocapitalization(.never)
                    Button {
                        guard !newHeaderKey.isEmpty else { return }
                        profile.extraHeaders[newHeaderKey] = newHeaderValue
                        newHeaderKey = ""; newHeaderValue = ""
                    } label: { Image(systemName: "plus.circle.fill") }
                }
                Text("Dùng được token: {{session_id}} {{request_id}} {{project_id}} {{affinity}}")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Tương thích endpoint") {
                Toggle("Bỏ prompt_cache_key", isOn: $profile.quirks.stripPromptCacheKey)
                Toggle("Bỏ parallel_tool_calls", isOn: $profile.quirks.stripParallelToolCalls)
                Toggle("Bỏ store:false", isOn: $profile.quirks.stripStore)
                Toggle("Không gửi stream_options", isOn: $profile.quirks.stripStreamUsage)
                Toggle("Dùng max_completion_tokens", isOn: $profile.quirks.useMaxCompletionTokens)
                Toggle("Gửi x-session-affinity", isOn: $profile.quirks.sendAffinityHeaders)
                Toggle("Gửi x-opencode-project", isOn: $profile.quirks.sendProjectHeader)
            }

            Section("Model") {
                ForEach(profile.models) { model in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.id).font(.system(.footnote, design: .monospaced))
                        if let context = model.contextWindow {
                            Text("context \(context)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Button("Lấy danh sách model từ /models") {
                    Task { await loadModels() }
                }
            }

            Section {
                Button("Lưu profile") { save() }
                    .disabled(profile.baseURL.isEmpty)
                Button("Import opencode.json") { importSheet = true }
            }
        }
        .navigationTitle(profile.displayName)
        .sheet(isPresented: $importSheet) {
            OpenCodeJSONImportView { imported, defaultModel in
                if let first = imported.first {
                    profile = first
                    if let defaultModel, defaultModel.contains("/") {
                        profile.defaultModelID = defaultModel.split(separator: "/").last.map(String.init)
                    }
                }
                importSheet = false
            }
        }
        .task {
            apiKey = (try? keychain.string(for: profile.apiKeyAccount)) ?? ""
        }
    }

    // MARK: - Actions

    private func save() {
        if !apiKey.isEmpty {
            try? keychain.setString(apiKey, for: profile.apiKeyAccount)
        }
        onSave(profile)
    }

    private func testConnection() async {
        status = .testing
        let context = OpenCodeRequestContext(sessionID: OpenCodeIdentifier.sessionID())
        let transport = OpenCodeTransport(profile: profile, apiKey: apiKey, context: context)
        do {
            let reply = try await transport.testConnection()
            status = .ok(reply.isEmpty ? "(phản hồi rỗng nhưng HTTP 200)" : String(reply.prefix(80)))
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    private func loadModels() async {
        let context = OpenCodeRequestContext(sessionID: OpenCodeIdentifier.sessionID())
        let transport = OpenCodeTransport(profile: profile, apiKey: apiKey, context: context)
        let ids = await transport.listModels()
        guard !ids.isEmpty else { return }
        let existing = Set(profile.models.map(\.id))
        profile.models += ids.filter { !existing.contains($0) }.map { OpenCodeModelProfile(id: $0) }
    }
}

/// Import `opencode.json` dán tay hoặc chọn file.
struct OpenCodeJSONImportView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @State private var warnings: [String] = []
    @State private var error: String?

    let onImport: ([OpenCodeProviderProfile], String?) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Dán nội dung opencode.json") {
                    TextEditor(text: $text)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 200)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                }
                if !warnings.isEmpty {
                    Section("Cảnh báo") {
                        ForEach(warnings, id: \.self) { Text($0).font(.footnote).foregroundStyle(.orange) }
                    }
                }
                Section {
                    Text("API key không nằm trong opencode.json — nhập riêng ở màn hình provider, app lưu vào Keychain.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Import opencode.json")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Huỷ") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { performImport() }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func performImport() {
        do {
            let result = try OpenCodeConfigLoader.importJSON(Data(text.utf8))
            warnings = result.warnings
            error = result.profiles.isEmpty ? "Không có provider nào đọc được." : nil
            if !result.profiles.isEmpty {
                onImport(result.profiles, result.defaultModel)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
