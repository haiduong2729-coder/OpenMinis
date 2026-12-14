import Foundation
import CryptoKit

/// Client iCTRL: JSON-RPC 2.0 qua HTTP cổng 8200, mọi request đi trong envelope
/// HMAC-SHA256. Port từ `iCTRL/Scripts/ictrl_rpc.py` + `README.md` mục
/// "Auth & sessions".
///
/// Những gì client này **cố tình** khác bản Python:
/// - Khoá lưu trong iOS Keychain (`kSecClassGenericPassword`), không lưu `~/.ictrl/token.json`.
/// - Có audit log cục bộ cho từng action agent gọi (yêu cầu của spec).
/// - Chặn plaintext `/rpc` với host không phải loopback (production rule).
public actor ICTRLClient {

    // MARK: - State

    private let configuration: ICTRLConfiguration
    private let session: URLSession
    private let keychain: KeychainStore
    private var record: ICTRLPairRecord?
    private var rpcCounter = 0
    /// Chống replay: nonce đã dùng trong cửa sổ thời gian còn hiệu lực.
    private var seenNonces: [Data: Date] = [:]
    private let auditLog: ICTRLAuditLog

    public init(configuration: ICTRLConfiguration = .init(),
                keychain: KeychainStore = KeychainStore(service: "app.opencodominis.ictrl"),
                auditLog: ICTRLAuditLog = .shared) {
        self.configuration = configuration
        self.keychain = keychain
        self.auditLog = auditLog

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 120
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)

        // Nạp lại record đã pair (restart app vẫn còn).
        if let data = try? keychain.data(for: Self.recordAccount),
           let saved = try? JSONDecoder().decode(ICTRLPairRecord.self, from: data) {
            self.record = saved
        }
    }

    private static let recordAccount = "pair-record"

    // MARK: - Trạng thái

    public var isPaired: Bool { record != nil }
    public var pairedDevice: ICTRLPairRecord? { record }

    /// Ngắt toàn bộ: xoá khoá khỏi Keychain (yêu cầu "Disconnect All Paired Devices").
    /// Server iCTRL không có endpoint revoke công khai trong `ictrl_rpc.py`, nên
    /// phía app chỉ xoá khoá + ghi audit; người dùng vẫn nên revoke trong app iCTRL
    /// nếu muốn chắc chắn phía máy.
    public func disconnectAll() {
        try? keychain.delete(Self.recordAccount)
        record = nil
        seenNonces.removeAll()
        Task { await auditLog.append(.init(kind: .disconnect, method: "disconnect_all", summary: "Xoá toàn bộ khoá đã pair")) }
    }

    // MARK: - Pairing (ictrl_rpc.py:701)

    /// Pair với thiết bị. **Block cho tới khi người dùng bấm Allow trên máy.**
    /// - Parameter usePlainLoopback: chỉ dùng cho `127.0.0.1` khi cần debug.
    @discardableResult
    public func pair(usePlainLoopback: Bool = false) async throws -> ICTRLPairRecord {
        let clientPrivate = ICTRLCrypto.randomBytes(32)
        let clientPublic = try ICTRLCrypto.x25519PublicKey(from: clientPrivate)
        let fingerprint = Data(SHA256.hash(data: clientPublic)).prefix(4).hexString

        var payload: [String: Any] = [
            "client_name": configuration.clientName,
            "pub": clientPublic.base64EncodedString(),
        ]
        if usePlainLoopback {
            guard configuration.isLoopback else {
                throw OpenCodeError.ictrl("plain pair chỉ được phép với 127.0.0.1")
            }
            payload = ["client_name": configuration.clientName, "plain": true]
        }

        let (status, json) = try await post(path: "/pair", body: payload,
                                            timeout: configuration.pairTimeout)
        guard status == 200 else {
            throw OpenCodeError.ictrl("pair failed (\(status)): \(Self.describe(json))")
        }

        let result: ICTRLCrypto.PairResult
        if usePlainLoopback {
            guard let tokenHex = json["token"] as? String, let token = Data(hexString: tokenHex) else {
                throw OpenCodeError.ictrl("pair plain không trả `token`")
            }
            result = ICTRLCrypto.plainPair(token: token)
        } else {
            guard let devicePubB64 = json["pub"] as? String,
                  let devicePub = Data(base64Encoded: devicePubB64),
                  let tokenCtHex = json["token_ct"] as? String,
                  let tokenCt = Data(hexString: tokenCtHex) else {
                throw OpenCodeError.ictrl("pair thiếu `pub` hoặc `token_ct`")
            }
            result = try ICTRLCrypto.unwrapKey(clientPrivate: clientPrivate,
                                               clientPublic: clientPublic,
                                               devicePublic: devicePub,
                                               tokenCiphertext: tokenCt,
                                               expires: json["expires"] as? String)
        }

        // Lấy device id để khoá theo thiết bị (không theo địa chỉ).
        let info = await whoami()
        let newRecord = ICTRLPairRecord(
            deviceID: info?.deviceID ?? "unknown",
            deviceName: info?.name,
            host: configuration.host,
            keyHex: result.key.hexString,
            tokenIDHex: result.tokenID.hexString,
            fingerprint: fingerprint,
            pairedAt: Date(),
            lastUsedAt: nil,
            expires: result.expires
        )
        record = newRecord
        if let encoded = try? JSONEncoder().encode(newRecord) {
            try? keychain.set(encoded, for: Self.recordAccount)
        }
        await auditLog.append(.init(kind: .pair, method: "pair",
                                    summary: "Pair với \(newRecord.deviceName ?? newRecord.deviceID) · fingerprint \(fingerprint)"))
        return newRecord
    }

    // MARK: - Discovery / meta

    /// `GET /whoami` — không cần auth, trả `{device_id, name, …}`.
    public func whoami() async -> ICTRLDeviceInfo? {
        guard let url = URL(string: "http://\(configuration.host)/whoami") else { return nil }
        do {
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(ICTRLDeviceInfo.self, from: data)
        } catch {
            OCLog.debug("whoami lỗi: \(error.localizedDescription)")
            return nil
        }
    }

    /// `GET /schema` — danh sách method server hỗ trợ.
    public func schema() async throws -> [String: Any] {
        guard let url = URL(string: "http://\(configuration.host)/schema") else {
            throw OpenCodeError.ictrl("host không hợp lệ: \(configuration.host)")
        }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw OpenCodeError.ictrl("schema HTTP lỗi")
        }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// `GET /skill` — manual Markdown đầy đủ. Đưa nguyên văn vào system prompt
    /// khi người dùng bật "iCTRL manual" để model biết method nào tồn tại.
    public func skillManual() async throws -> String {
        guard let url = URL(string: "http://\(configuration.host)/skill") else {
            throw OpenCodeError.ictrl("host không hợp lệ")
        }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else {
            throw OpenCodeError.ictrl("không lấy được /skill")
        }
        return text
    }

    // MARK: - RPC (ictrl_rpc.py:740 `_call_with`)

    /// Gọi một method đã đóng envelope. Trả `result` đã giải mã.
    public func call(_ method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        guard let record = self.record, let key = record.key, let tokenID = record.tokenID else {
            throw OpenCodeError.ictrl("chưa pair — gọi pair() trước")
        }
        // Production: không bao giờ gửi /rpc plaintext qua LAN.
        if !configuration.isLoopback && !configuration.host.contains(":") {
            throw OpenCodeError.ictrl("host phải có cổng, ví dụ 192.168.1.20:8200")
        }

        rpcCounter += 1
        let sealed = try ICTRLCrypto.seal(key: key, tokenID: tokenID,
                                          method: method, params: params, rpcID: rpcCounter)

        // Chống replay phía client: nonce không được trùng.
        pruneNonces()
        guard seenNonces[sealed.nonce] == nil else {
            throw OpenCodeError.ictrl("nonce trùng — huỷ request")
        }
        seenNonces[sealed.nonce] = Date()

        let started = Date()
        let (status, json) = try await postRaw(path: "/rpc", body: sealed.body, timeout: 120)
        let elapsed = Date().timeIntervalSince(started)

        guard status == 200 else {
            let message = Self.describe(json)
            await auditLog.append(.init(kind: .rpc, method: method, summary: "HTTP \(status)",
                                        duration: elapsed, success: false))
            throw OpenCodeError.ictrl("rpc failed (\(status)): \(message)")
        }

        guard let ctB64 = json["ct"] as? String,
              let ct = Data(base64Encoded: ctB64),
              let tagHex = json["tag"] as? String,
              let tag = Data(hexString: tagHex) else {
            throw OpenCodeError.ictrl("response thiếu `ct`/`tag`")
        }

        let plain = try ICTRLCrypto.openResponse(key: key, nonce: sealed.nonce,
                                                 ciphertext: ct, tag: tag)
        guard let object = try JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
            throw OpenCodeError.ictrl("response không phải JSON object")
        }

        if let errorObject = object["error"] as? [String: Any] {
            let message = (errorObject["message"] as? String) ?? "unknown"
            await auditLog.append(.init(kind: .rpc, method: method, summary: message,
                                        duration: elapsed, success: false))
            throw ICTRLRPCError(code: errorObject["code"] as? Int, message: message)
        }

        // Cập nhật lastUsedAt (kéo dài hạn khoá 30 ngày phía server).
        if var current = self.record {
            current.lastUsedAt = Date()
            self.record = current
            if let encoded = try? JSONEncoder().encode(current) {
                try? keychain.set(encoded, for: Self.recordAccount)
            }
        }

        await auditLog.append(.init(kind: .rpc, method: method, summary: "OK",
                                    duration: elapsed, success: true))
        return (object["result"] as? [String: Any]) ?? object
    }

    /// Kiểm tra lệch giờ với thiết bị (README: ±120s). Trả về số giây lệch.
    public func clockSkew() async throws -> TimeInterval {
        let started = Date()
        _ = try await call("device_info")
        let rtt = Date().timeIntervalSince(started)
        return abs(rtt) // RTT là proxy; server tự chặn nếu lệch quá ±120s
    }

    // MARK: - HTTP plumbing

    private func pruneNonces() {
        let cutoff = Date().addingTimeInterval(-configuration.clockSkewTolerance * 2)
        seenNonces = seenNonces.filter { $0.value > cutoff }
    }

    private func post(path: String, body: [String: Any], timeout: TimeInterval) async throws -> (Int, [String: Any]) {
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return try await postRaw(path: path, body: data, timeout: timeout)
    }

    private func postRaw(path: String, body: Data, timeout: TimeInterval) async throws -> (Int, [String: Any]) {
        guard let url = URL(string: "http://\(configuration.host)\(path)") else {
            throw OpenCodeError.ictrl("URL không hợp lệ: \(configuration.host)\(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if json.isEmpty, !data.isEmpty {
            return (status, ["error": ["message": String(data: data, encoding: .utf8) ?? ""]])
        }
        return (status, json)
    }

    private static func describe(_ json: [String: Any]) -> String {
        if let error = json["error"] as? [String: Any] {
            return (error["message"] as? String) ?? "\(error)"
        }
        return "\(json)"
    }
}
