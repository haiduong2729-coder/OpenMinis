import Foundation
import CryptoKit
import Security

/// Port 1:1 phần crypto của `iCTRL/Scripts/ictrl_rpc.py`.
///
/// Nguyên tắc: **không tự nghĩ ra crypto nào**. Mọi hằng số, thứ tự nối byte,
/// nhãn HMAC đều copy từ file Python tham chiếu; số dòng ghi kèm để đối soát.
/// Test vector trong `Tests/OpenCodeCoreTests/ICTRLCryptoTests.swift` được sinh
/// bằng chính thuật toán Python đó (`tools/gen_vectors.py`).
public enum ICTRLCrypto {

    // MARK: - Nhãn (ictrl_rpc.py:58-62)

    static let labelMAC     = Data("ictrl-v1|mac".utf8)        // LABEL_MAC
    static let labelEncReq  = Data("ictrl-v1|enc-req".utf8)    // LABEL_ENC_REQ
    static let labelEncResp = Data("ictrl-v1|enc-resp".utf8)   // LABEL_ENC_RESP
    static let labelPair    = Data("ictrl-pair".utf8)          // LABEL_PAIR
    static let labelWrap    = Data("ictrl-wrap".utf8)          // LABEL_WRAP

    // MARK: - HMAC-SHA256 (ictrl_rpc.py:65 `_hmac`)

    /// `hmac.new(key, data, sha256).digest()`
    public static func hmac(_ key: Data, _ data: Data) -> Data {
        let symmetric = SymmetricKey(data: key)
        return Data(HMAC<SHA256>.authenticationCode(for: data, using: symmetric))
    }

    // MARK: - PRF-CTR keystream (ictrl_rpc.py:69 `_keystream_xor`)

    /// `keystream_i = HMAC(key, nonce || be32(i))`, XOR với data.
    ///
    /// Python viết tối ưu bằng cách tính sẵn inner/outer pad; ở Swift chỉ cần
    /// gọi HMAC chuẩn là ra **đúng cùng** kết quả (HMAC đã xử lý key > 64 byte
    /// bằng cách băm key xuống 32 byte, giống hệt đoạn `key.ljust(64)`).
    /// Không có counter khởi tạo khác 0, không có domain separator nào thêm.
    public static func keystreamXOR(key: Data, nonce: Data, data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        let symmetric = SymmetricKey(data: key)
        var output = Data()
        output.reserveCapacity(data.count)
        var counter: UInt32 = 0

        // nonce || be32(counter) — 20 byte, dựng lại mỗi block.
        var input = Data(capacity: nonce.count + 4)
        while output.count < data.count {
            input.removeAll(keepingCapacity: true)
            input.append(nonce)
            input.append(contentsOf: withUnsafeBytes(of: counter.bigEndian) { Array($0) })
            let block = Data(HMAC<SHA256>.authenticationCode(for: input, using: symmetric))
            output.append(block)
            counter &+= 1
        }

        let stream = output.prefix(data.count)
        var result = Data(count: data.count)
        result.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { src in
                stream.withUnsafeBytes { ks in
                    for i in 0..<data.count {
                        out[i] = src[i] ^ ks[i]
                    }
                }
            }
        }
        return result
    }

    // MARK: - X25519 (ictrl_rpc.py:659 `_x25519`)

    /// `X25519(scalar, u)`. Base point = 9 (little-endian 32 byte), xem `_X25519_BASE`.
    public static func x25519(privateKey raw: Data, publicKey: Data) throws -> Data {
        guard raw.count == 32 else { throw OpenCodeError.ictrl("X25519 private key phải 32 byte, nhận \(raw.count)") }
        guard publicKey.count == 32 else { throw OpenCodeError.ictrl("X25519 public key phải 32 byte, nhận \(publicKey.count)") }
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
        let shared = try priv.sharedSecretFromKeyAgreement(with: pub)
        return shared.withUnsafeBytes { Data($0) }
    }

    /// `_x25519(priv, _X25519_BASE)` — lấy public key từ private key.
    public static func x25519PublicKey(from raw: Data) throws -> Data {
        guard raw.count == 32 else { throw OpenCodeError.ictrl("X25519 private key phải 32 byte") }
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        return priv.publicKey.rawRepresentation
    }

    // MARK: - Pairing: mở khoá K (ictrl_rpc.py:701 `pair`)

    /// Kết quả một lần pair.
    public struct PairResult: Sendable, Equatable {
        public let key: Data          // K — 32 byte, khoá gốc dùng cho mọi envelope
        public let tokenID: Data      // 4 byte = sha256(K)[0..<4]
        public let clientPublic: Data
        public let devicePublic: Data
        public let fingerprint: String  // 8 hex đầu của sha256(clientPub) — để người dùng so với prompt trên máy
        public let expires: String?
    }

    /// Công thức trong README iCTRL + ictrl_rpc.py:730-733:
    /// ```
    /// shared = X25519(c_priv, d_pub)
    /// k_wrap = HMAC(shared, "ictrl-pair" || c_pub || d_pub)
    /// pad    = HMAC(k_wrap, "ictrl-wrap")
    /// K      = token_ct XOR pad
    /// ```
    public static func unwrapKey(clientPrivate: Data,
                                 clientPublic: Data,
                                 devicePublic: Data,
                                 tokenCiphertext: Data,
                                 expires: String? = nil) throws -> PairResult {
        let shared = try x25519(privateKey: clientPrivate, publicKey: devicePublic)
        var pairInput = Data()
        pairInput.append(labelPair)
        pairInput.append(clientPublic)
        pairInput.append(devicePublic)
        let kWrap = hmac(shared, pairInput)
        let pad = hmac(kWrap, labelWrap)

        guard tokenCiphertext.count == pad.count else {
            throw OpenCodeError.ictrl("token_ct dài \(tokenCiphertext.count) byte, cần \(pad.count)")
        }
        let key = Data(zip(tokenCiphertext, pad).map { $0 ^ $1 })
        let tokenID = Data(SHA256.hash(data: key)).prefix(4)
        let fingerprint = Data(SHA256.hash(data: clientPublic)).prefix(4).hexString

        return PairResult(key: key,
                          tokenID: Data(tokenID),
                          clientPublic: clientPublic,
                          devicePublic: devicePublic,
                          fingerprint: fingerprint,
                          expires: expires)
    }

    /// Nhánh plain của `/pair` (chỉ server chấp nhận từ 127.0.0.1 — ictrl_rpc.py:707).
    /// `token` trả về là hex của K.
    public static func plainPair(token: Data) -> PairResult {
        PairResult(key: token,
                   tokenID: Data(SHA256.hash(data: token)).prefix(4),
                   clientPublic: Data(),
                   devicePublic: Data(),
                   fingerprint: "",
                   expires: nil)
    }

    // MARK: - Request envelope (ictrl_rpc.py:740 `_call_with`)

    public struct SealedRequest: Sendable, Equatable {
        public let body: Data          // JSON gửi lên POST /rpc
        public let nonce: Data         // 16 byte
        public let timestamp: Int64
        public let requestID: Int
    }

    /// Đóng gói một JSON-RPC call.
    ///
    /// ```python
    /// body    = json({"jsonrpc":"2.0","method":…,"params":…,"id":…})
    /// nonce   = 16 byte ngẫu nhiên
    /// k_enc   = HMAC(K, "ictrl-v1|enc-req" || nonce)
    /// k_mac   = HMAC(K, "ictrl-v1|mac"     || nonce)
    /// ct      = keystream_xor(k_enc, nonce, body)
    /// signed  = "v1" || tok(4) || be64(ts) || nonce || ct
    /// tag     = HMAC(k_mac, signed)
    /// POST {"v":1,"tok":tok.hex,"ts":ts,"nonce":nonce.hex,"ct":b64(ct),"tag":tag.hex}
    /// ```
    public static func seal(key: Data,
                            tokenID: Data,
                            method: String,
                            params: [String: Any] = [:],
                            rpcID: Int,
                            nonce: Data? = nil,
                            timestamp: Int64? = nil) throws -> SealedRequest {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
            "id": rpcID,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return try sealRaw(key: key, tokenID: tokenID, json: body,
                           rpcID: rpcID, nonce: nonce, timestamp: timestamp)
    }

    /// Như `seal` nhưng nhận JSON đã dựng sẵn (giữ nguyên byte để test vector khớp).
    public static func sealRaw(key: Data,
                               tokenID: Data,
                               json body: Data,
                               rpcID: Int,
                               nonce: Data? = nil,
                               timestamp: Int64? = nil) throws -> SealedRequest {
        let n = nonce ?? randomBytes(16)
        guard n.count == 16 else { throw OpenCodeError.ictrl("nonce phải 16 byte") }
        guard tokenID.count == 4 else { throw OpenCodeError.ictrl("tok phải 4 byte") }
        let ts = timestamp ?? Int64(Date().timeIntervalSince1970)

        let kEnc = hmac(key, labelEncReq + n)
        let kMac = hmac(key, labelMAC + n)
        let ct = keystreamXOR(key: kEnc, nonce: n, data: body)

        var signed = Data("v1".utf8)
        signed.append(tokenID)
        signed.append(contentsOf: withUnsafeBytes(of: UInt64(bitPattern: ts).bigEndian) { Array($0) })
        signed.append(n)
        signed.append(ct)
        let tag = hmac(kMac, signed)

        let envelope: [String: Any] = [
            "v": 1,
            "tok": tokenID.hexString,
            "ts": ts,
            "nonce": n.hexString,
            "ct": ct.base64EncodedString(),
            "tag": tag.hexString,
        ]
        let encoded = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        return SealedRequest(body: encoded, nonce: n, timestamp: ts, requestID: rpcID)
    }

    /// Giải envelope response (ictrl_rpc.py:762-772).
    ///
    /// ```python
    /// expect = HMAC(k_mac, "resp" || nonce || ct)
    /// assert compare_digest(expect, tag)          # sai MAC => bỏ, không parse
    /// plain  = keystream_xor(HMAC(K, "ictrl-v1|enc-resp" || nonce), nonce, ct)
    /// ```
    public static func openResponse(key: Data, nonce: Data, ciphertext: Data, tag: Data) throws -> Data {
        let kMac = hmac(key, labelMAC + nonce)
        var expectedInput = Data("resp".utf8)
        expectedInput.append(nonce)
        expectedInput.append(ciphertext)
        let expected = hmac(kMac, expectedInput)

        // So sánh hằng thời gian (tương đương hmac.compare_digest).
        guard constantTimeEquals(expected, tag) else {
            throw OpenCodeError.ictrl("response MAC mismatch — discarding")
        }
        let kEncResp = hmac(key, labelEncResp + nonce)
        return keystreamXOR(key: kEncResp, nonce: nonce, data: ciphertext)
    }

    // MARK: - Helpers

    public static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        if status != errSecSuccess {
            // Fallback: SystemRandomNumberGenerator (vẫn là CSPRNG của hệ điều hành).
            var generator = SystemRandomNumberGenerator()
            return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
        }
        return data
    }

    static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

// MARK: - Data helpers

public extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    /// `bytes.fromhex` của Python: chấp nhận cả chuỗi lẻ? Không — Python yêu cầu chẵn.
    init?(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count % 2 == 0 else { return nil }
        var data = Data(capacity: cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}
