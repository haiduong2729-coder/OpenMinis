import XCTest
import CryptoKit
@testable import OpenCodeCore

/// Parity test với `iCTRL/Scripts/ictrl_rpc.py`.
///
/// Mọi giá trị kỳ vọng dưới đây được sinh bằng chính thuật toán Python của repo
/// (`tools/gen_vectors.py`) — không phải số tự nghĩ. Nếu test này đỏ nghĩa là
/// bản port Swift lệch khỏi client tham chiếu, phải sửa Swift chứ không sửa vector.
final class ICTRLCryptoTests: XCTestCase {

    // MARK: - X25519

    func testX25519PublicKeyMatchesPythonLadder() throws {
        let clientPriv = Data(hexString: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")!
        let expected = Data(hexString: "8f40c5adb68f25624ae5b214ea767a6ec94d829d3d7b5e1ad1ba6f3e2138285f")!
        XCTAssertEqual(try ICTRLCrypto.x25519PublicKey(from: clientPriv), expected)
    }

    func testX25519SharedSecretSymmetric() throws {
        let clientPriv = Data(hexString: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")!
        let devicePub = Data(hexString: "358072d6365880d1aeea329adf9121383851ed21a28e3b75e965d0d2cd166254")!
        let expected = Data(hexString: "9663aa1da97e848a914a436d04163dfbb89178f107f1b5b77ed3854203382854")!

        let shared = try ICTRLCrypto.x25519(privateKey: clientPriv, publicKey: devicePub)
        XCTAssertEqual(shared, expected)

        // Chiều ngược lại phải ra cùng giá trị (ECDH đối xứng).
        let devicePriv = Data(hexString: "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f")!
        let clientPub = Data(hexString: "8f40c5adb68f25624ae5b214ea767a6ec94d829d3d7b5e1ad1ba6f3e2138285f")!
        XCTAssertEqual(try ICTRLCrypto.x25519(privateKey: devicePriv, publicKey: clientPub), expected)
    }

    /// Vector chính thức RFC 7748 §6.1 — chứng minh ladder/CryptoKit đúng chuẩn.
    func testRFC7748Vector() throws {
        let scalar = Data(hexString: "a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4")!
        let u = Data(hexString: "e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c")!
        let expected = Data(hexString: "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552")!
        XCTAssertEqual(try ICTRLCrypto.x25519(privateKey: scalar, publicKey: u), expected)
    }

    // MARK: - Pairing unwrap

    func testPairingUnwrapKeyMatchesPython() throws {
        let clientPriv = Data(hexString: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")!
        let clientPub = Data(hexString: "8f40c5adb68f25624ae5b214ea767a6ec94d829d3d7b5e1ad1ba6f3e2138285f")!
        let devicePub = Data(hexString: "358072d6365880d1aeea329adf9121383851ed21a28e3b75e965d0d2cd166254")!
        let tokenCt = Data(hexString: "ddb0db89f4e6b7306d73ce7b3c239e1da07d8c8ba474ebbf106cd9d4ea00dd8d")!

        let result = try ICTRLCrypto.unwrapKey(clientPrivate: clientPriv,
                                               clientPublic: clientPub,
                                               devicePublic: devicePub,
                                               tokenCiphertext: tokenCt)

        XCTAssertEqual(result.key.hexString,
                       "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff")
        // tok = sha256(K)[0..<4]
        XCTAssertEqual(result.tokenID.hexString, "4773d12e")
        // fingerprint = sha256(clientPub)[0..<4] — Python: eedd883d
        XCTAssertEqual(result.fingerprint, "eedd883d")
    }

    // MARK: - Keystream

    func testKeystreamFirstBlockMatchesPython() {
        let key = Data(repeating: 0, count: 32)
        let nonce = Data(repeating: 0, count: 16)
        let data = Data(repeating: 0, count: 32)
        let out = ICTRLCrypto.keystreamXOR(key: key, nonce: nonce, data: data)
        // out == block_0 vì data toàn 0.
        XCTAssertEqual(out.hexString,
                       "600831d3f0503d3909932e04c2f40dbeac86d61b01b11f807da1f21bd5e8903b")
    }

    func testKeystream512BytesHash() {
        let key = Data(repeating: 0, count: 32)
        let nonce = Data(repeating: 0, count: 16)
        let data = Data((0..<512).map { UInt8($0 % 256) })
        let out = ICTRLCrypto.keystreamXOR(key: key, nonce: nonce, data: data)

        // Hash do Python tính cho 512 byte (16 block HMAC liên tiếp).
        let digest = SHA256DigestHex(out)
        XCTAssertEqual(digest, "84534bec06352a079b9915fc6e1481defaf5cbdfeb185242d9be44ad75b5febb")
        XCTAssertEqual(out.suffix(32).hexString,
                       "0672cf9c1dd654b2f18871238bab22625399aafd49d4f7a51ac291e9116f9b50")
    }

    func testKeystreamRoundTrip() {
        let key = ICTRLCrypto.randomBytes(32)
        let nonce = ICTRLCrypto.randomBytes(16)
        let plain = Data("Xin chào, đây là dữ liệu thử — テスト — 🎯".utf8)
        let cipher = ICTRLCrypto.keystreamXOR(key: key, nonce: nonce, data: plain)
        XCTAssertNotEqual(cipher, plain)
        XCTAssertEqual(ICTRLCrypto.keystreamXOR(key: key, nonce: nonce, data: cipher), plain)
    }

    // MARK: - Request envelope

    func testSealedRequestMatchesPython() throws {
        let key = Data(hexString: "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff")!
        let tokenID = Data(hexString: "4773d12e")!
        let nonce = Data(hexString: "000102030405060708090a0b0c0d0e0f")!
        // Python dùng json.dumps(separators=(",",":")) với thứ tự key cố định.
        let body = Data(#"{"jsonrpc":"2.0","method":"device_info","params":{},"id":1}"#.utf8)

        let sealed = try ICTRLCrypto.sealRaw(key: key, tokenID: tokenID, json: body,
                                             rpcID: 1, nonce: nonce, timestamp: 1_765_000_000)

        let envelope = try JSONSerialization.jsonObject(with: sealed.body) as! [String: Any]
        XCTAssertEqual(envelope["v"] as? Int, 1)
        XCTAssertEqual(envelope["tok"] as? String, "4773d12e")
        XCTAssertEqual(envelope["ts"] as? Int64 ?? (envelope["ts"] as? Int).map(Int64.init), 1_765_000_000)
        XCTAssertEqual(envelope["nonce"] as? String, "000102030405060708090a0b0c0d0e0f")
        XCTAssertEqual(envelope["ct"] as? String,
                       "S9tpmj83KmbpgSF6f/g7RF4dqUtjll7PuCXWF5vDQRi2tdQvan4m1Ia0NDFmxIP12bVMEoJ6A2FeACo=")
        XCTAssertEqual(envelope["tag"] as? String,
                       "e9e9e789fa92f2a661a3fc821bf1d215d226cafdc9c60823353ea090331baf93")
    }

    func testSealedRequestCiphertextBytesMatchPython() throws {
        let key = Data(hexString: "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff")!
        let nonce = Data(hexString: "000102030405060708090a0b0c0d0e0f")!
        let body = Data(#"{"jsonrpc":"2.0","method":"device_info","params":{},"id":1}"#.utf8)
        let sealed = try ICTRLCrypto.sealRaw(key: key, tokenID: Data(hexString: "4773d12e")!,
                                             json: body, rpcID: 1, nonce: nonce, timestamp: 1_765_000_000)
        let envelope = try JSONSerialization.jsonObject(with: sealed.body) as! [String: Any]
        let ct = Data(base64Encoded: envelope["ct"] as! String)!
        XCTAssertEqual(ct.hexString,
                       "4bdb699a3f372a66e981217a7ff83b445e1da94b63965ecfb825d6179bc34118"
                       + "b6b5d42f6a7e26d486b4343166c483f5d9b54c12827a03615e002a")
    }

    // MARK: - Response envelope

    func testOpenResponseMatchesPython() throws {
        let key = Data(hexString: "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff")!
        let nonce = Data(hexString: "000102030405060708090a0b0c0d0e0f")!
        let ct = Data(hexString: "efc09b17b43d6dd34e07927cbd3d494de97d64452a68af5cfd4d05eed2fcc45b"
                                + "f84dd5e9152aaccf38cf57d7932b1528efe7e462443d9b92")!
        let tag = Data(hexString: "7d0f739165bb45ededbce6a30344ed6155ae6e119aedc5015af25a256cd6be61")!

        let plain = try ICTRLCrypto.openResponse(key: key, nonce: nonce, ciphertext: ct, tag: tag)
        XCTAssertEqual(String(data: plain, encoding: .utf8),
                       #"{"jsonrpc":"2.0","result":{"model":"iPhone15,2"},"id":1}"#)
    }

    func testOpenResponseRejectsTamperedTag() {
        let key = Data(repeating: 7, count: 32)
        let nonce = Data(repeating: 1, count: 16)
        let ct = Data(repeating: 2, count: 40)
        let tag = Data(repeating: 3, count: 32)
        XCTAssertThrowsError(try ICTRLCrypto.openResponse(key: key, nonce: nonce, ciphertext: ct, tag: tag))
    }

    func testOpenResponseRejectsTamperedCiphertext() throws {
        let key = ICTRLCrypto.randomBytes(32)
        let nonce = ICTRLCrypto.randomBytes(16)
        let plain = Data(#"{"jsonrpc":"2.0","result":{},"id":1}"#.utf8)
        let kEncResp = ICTRLCrypto.hmac(key, ICTRLCrypto.labelEncResp + nonce)
        let ct = ICTRLCrypto.keystreamXOR(key: kEncResp, nonce: nonce, data: plain)
        let kMac = ICTRLCrypto.hmac(key, ICTRLCrypto.labelMAC + nonce)
        let tag = ICTRLCrypto.hmac(kMac, Data("resp".utf8) + nonce + ct)

        XCTAssertEqual(try ICTRLCrypto.openResponse(key: key, nonce: nonce, ciphertext: ct, tag: tag), plain)

        var tampered = ct
        tampered[0] ^= 0xFF
        XCTAssertThrowsError(try ICTRLCrypto.openResponse(key: key, nonce: nonce, ciphertext: tampered, tag: tag))
    }

    // MARK: - Helpers

    private func SHA256DigestHex(_ data: Data) -> String {
        // Dùng chính HMAC-SHA256 của CryptoKit qua khoá rỗng không đúng; gọi thẳng SHA256.
        var digest = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { raw in
            var hasher = SHA256()
            hasher.update(bufferPointer: raw)
            digest = Array(hasher.finalize())
        }
        return Data(digest).hexString
    }
}

