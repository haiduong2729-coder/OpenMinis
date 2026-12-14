import SwiftUI
import UIKit
import OpenCodeCore

/// Tab "Devices": pair iCTRL, xem fingerprint, ngắt toàn bộ, xem audit log.
///
/// Cảnh báo bắt buộc theo spec (Security & Compliance):
/// "Use iCTRL only on devices you own. iCTRL grants full device control to any
///  holder of a paired key."
struct ICTRLDevicesView: View {
    @StateObject private var model = ICTRLDevicesModel()

    var body: some View {
        Form {
            Section {
                Text("Chỉ dùng iCTRL trên thiết bị của bạn. iCTRL cho phép bất kỳ ai giữ khoá đã pair điều khiển toàn bộ thiết bị.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            Section("Kết nối") {
                TextField("Host:port", text: $model.host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                HStack {
                    Text("Trạng thái")
                    Spacer()
                    Text(model.statusText).foregroundStyle(model.isPaired ? .green : .secondary)
                }
                if let fingerprint = model.fingerprint, !fingerprint.isEmpty {
                    HStack {
                        Text("Fingerprint")
                        Spacer()
                        Text(fingerprint)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Text("So khớp 8 ký tự này với thông báo pair hiện trên máy trước khi bấm Allow.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    Task { await model.pair() }
                } label: {
                    HStack {
                        Text(model.isPaired ? "Pair lại" : "Pair thiết bị")
                        Spacer()
                        if model.busy { ProgressView() }
                    }
                }
                .disabled(model.busy)
            }

            Section("Thiết bị đã pair") {
                if let device = model.device {
                    LabeledContent("Tên", value: device.deviceName ?? "—")
                    LabeledContent("Device ID", value: device.deviceID)
                    if let version = device.serverVersion {
                        LabeledContent("iCTRL", value: version)
                    }
                    if !device.capabilities.isEmpty {
                        Text(device.capabilities.joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Chưa pair thiết bị nào.").foregroundStyle(.secondary)
                }
                Button("Ngắt toàn bộ thiết bị đã pair", role: .destructive) {
                    Task { await model.disconnectAll() }
                }
                .disabled(!model.isPaired)
            }

            Section("Audit log") {
                NavigationLink("Xem \(model.auditEntries.count) hành động") {
                    ICTRLAuditLogView(entries: model.auditEntries)
                }
                Button("Xuất JSONL") { model.exportAudit() }
                if !model.exportedAudit.isEmpty {
                    ShareLink(item: model.exportedAudit) { Text("Chia sẻ file log") }
                }
                Button("Xoá log", role: .destructive) { Task { await model.clearAudit() } }
            }

            if let message = model.errorMessage {
                Section { Text(message).foregroundStyle(.red).font(.footnote) }
            }
        }
        .navigationTitle("Devices")
        .task { await model.refresh() }
    }
}

@MainActor
final class ICTRLDevicesModel: ObservableObject {
    @Published var host: String = "127.0.0.1:8200"
    @Published var isPaired = false
    @Published var fingerprint: String?
    @Published var device: ICTRLDeviceInfo?
    @Published var busy = false
    @Published var errorMessage: String?
    @Published var auditEntries: [ICTRLAuditLog.Entry] = []
    @Published var exportedAudit: String = ""

    private var client: ICTRLClient?
    private let audit = ICTRLAuditLog.shared

    var statusText: String {
        if busy { return "Đang kết nối…" }
        return isPaired ? "Đã pair" : "Chưa pair"
    }

    func refresh() async {
        client = ICTRLClient(configuration: ICTRLConfiguration(host: host))
        isPaired = await client?.isPaired ?? false
        fingerprint = await client?.pairedDevice?.fingerprint
        if isPaired { device = await client?.whoami() }
        auditEntries = await audit.all().reversed()
    }

    func pair() async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        let client = ICTRLClient(configuration: ICTRLConfiguration(host: host))
        self.client = client
        do {
            let record = try await client.pair()
            fingerprint = record.fingerprint
            isPaired = true
            device = await client.whoami()
        } catch {
            errorMessage = error.localizedDescription
        }
        auditEntries = await audit.all().reversed()
    }

    func disconnectAll() async {
        await client?.disconnectAll()
        isPaired = false
        fingerprint = nil
        device = nil
        auditEntries = await audit.all().reversed()
    }

    func clearAudit() async {
        await audit.clear()
        auditEntries = []
    }

    func exportAudit() {
        Task { exportedAudit = await audit.exportJSONL() }
    }
}

/// Danh sách audit, có preview ảnh chụp nếu action trả screenshot.
struct ICTRLAuditLogView: View {
    let entries: [ICTRLAuditLog.Entry]

    var body: some View {
        List(entries) { entry in
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: icon(for: entry))
                        .foregroundStyle(entry.success ? .green : .red)
                    Text(entry.method).font(.system(.footnote, design: .monospaced)).bold()
                    Spacer()
                    Text(entry.date, format: .dateTime.hour().minute().second())
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text(entry.summary).font(.caption).foregroundStyle(.secondary)
                if let duration = entry.duration {
                    Text(String(format: "%.2fs", duration)).font(.caption2).foregroundStyle(.tertiary)
                }
                if let path = entry.screenshotPath, let image = UIImage(contentsOfFile: path) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .navigationTitle("iCTRL audit")
    }

    private func icon(for entry: ICTRLAuditLog.Entry) -> String {
        switch entry.kind {
        case .pair: return "link"
        case .rpc: return "arrow.left.arrow.right"
        case .disconnect: return "xmark.circle"
        case .error: return "exclamationmark.triangle"
        }
    }
}
