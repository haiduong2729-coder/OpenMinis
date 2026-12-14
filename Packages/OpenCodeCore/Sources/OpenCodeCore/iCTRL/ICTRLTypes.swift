import Foundation

/// Thông tin thiết bị từ `GET /whoami` / `device_info`.
/// `capabilities` được feature-detect thay vì so version (README iCTRL — "Version negotiation").
public struct ICTRLDeviceInfo: Sendable, Codable, Equatable, Identifiable {
    public let deviceID: String
    public let name: String?
    public let serverVersion: String?
    public let protocolVersion: Int?
    public let build: String?
    public let capabilities: [String]

    public var id: String { deviceID }

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case name
        case serverVersion = "server_version"
        case protocolVersion = "protocol_version"
        case build
        case capabilities
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try c.decode(String.self, forKey: .deviceID)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        serverVersion = try c.decodeIfPresent(String.self, forKey: .serverVersion)
        protocolVersion = try c.decodeIfPresent(Int.self, forKey: .protocolVersion)
        build = try c.decodeIfPresent(String.self, forKey: .build)
        capabilities = (try? c.decodeIfPresent([String].self, forKey: .capabilities)) ?? []
    }

    public init(deviceID: String, name: String? = nil, serverVersion: String? = nil,
                protocolVersion: Int? = nil, build: String? = nil, capabilities: [String] = []) {
        self.deviceID = deviceID
        self.name = name
        self.serverVersion = serverVersion
        self.protocolVersion = protocolVersion
        self.build = build
        self.capabilities = capabilities
    }
}

/// Bản ghi một lần pair, lưu trong Keychain (không lưu file như client Python).
public struct ICTRLPairRecord: Sendable, Codable, Equatable {
    public var deviceID: String
    public var deviceName: String?
    public var host: String              // "127.0.0.1:8200" hoặc "<LAN_IP>:8200"
    public var keyHex: String            // K
    public var tokenIDHex: String        // 4 byte
    public var fingerprint: String       // 8 hex — để người dùng so với prompt
    public var pairedAt: Date
    public var lastUsedAt: Date?
    public var expires: String?

    public var key: Data? { Data(hexString: keyHex) }
    public var tokenID: Data? { Data(hexString: tokenIDHex) }
}

/// Lỗi trả về từ server (JSON-RPC error object).
public struct ICTRLRPCError: Sendable, Codable, Error, LocalizedError {
    public let code: Int?
    public let message: String
    public var errorDescription: String? { message }
}

/// Cấu hình kết nối iCTRL.
public struct ICTRLConfiguration: Sendable, Equatable {
    /// Mặc định cùng máy: runner chạy trong app iCTRL trên chính iPhone này.
    public var host: String
    public var clientName: String
    /// Cho phép plaintext /rpc — CHỈ dùng khi host là loopback (dev). Production chặn.
    public var allowPlaintextLoopback: Bool
    /// Dung sai lệch giờ, mặc định ±120s theo README.
    public var clockSkewTolerance: TimeInterval
    /// Timeout chờ người dùng bấm Allow trên máy (server cắt sau 60s).
    public var pairTimeout: TimeInterval

    public init(host: String = "127.0.0.1:8200",
                clientName: String = "OpenCodeMinis",
                allowPlaintextLoopback: Bool = false,
                clockSkewTolerance: TimeInterval = 120,
                pairTimeout: TimeInterval = 90) {
        self.host = host
        self.clientName = clientName
        self.allowPlaintextLoopback = allowPlaintextLoopback
        self.clockSkewTolerance = clockSkewTolerance
        self.pairTimeout = pairTimeout
    }

    /// Host có phải loopback không (127.0.0.1 / ::1 / localhost).
    public var isLoopback: Bool {
        let h = host.split(separator: ":").first.map(String.init) ?? host
        return h == "127.0.0.1" || h == "::1" || h == "localhost" || h == "[::1]"
    }
}
