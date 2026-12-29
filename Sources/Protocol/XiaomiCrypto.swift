import CommonCrypto
import CryptoKit
import Foundation

enum XiaomiCryptoError: LocalizedError {
    case invalidKeyLength
    case invalidNonceLength
    case invalidTagLength
    case aesFailure(CCCryptorStatus)
    case authenticationFailed

    var errorDescription: String? {
        switch self {
        case .invalidKeyLength:
            return "AuthKey는 정확히 16바이트(32자리 16진수)여야 합니다."
        case .invalidNonceLength:
            return "CCM nonce는 7~13바이트여야 합니다."
        case .invalidTagLength:
            return "CCM tag 길이가 올바르지 않습니다."
        case .aesFailure(let status):
            return "AES-ECB 연산 실패 (CCCryptorStatus: \(status))"
        case .authenticationFailed:
            return "AES-CCM 태그 검증에 실패했습니다."
        }
    }
}

struct XiaomiSessionKeys {
    let decryptionKey: Data
    let encryptionKey: Data
    let decryptionIV: Data
    let encryptionIV: Data
}

enum XiaomiCrypto {
    // MARK: - Hex Helpers

    static func parseHex(_ hex: String) -> Data? {
        let cleaned = hex
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty, cleaned.count.isMultiple(of: 2) else {
            return nil
        }

        var result = Data(capacity: cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let nextIndex = cleaned.index(index, offsetBy: 2)
            let byteString = cleaned[index..<nextIndex]
            guard let byte = UInt8(byteString, radix: 16) else {
                return nil
            }
            result.append(byte)
            index = nextIndex
        }
        return result
    }

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status == errSecSuccess {
            return Data(bytes)
        }
        var generator = SystemRandomNumberGenerator()
        for i in 0..<count {
            bytes[i] = UInt8.random(in: 0...UInt8.max, using: &generator)
        }
        return Data(bytes)
    }

    // MARK: - CRC32 (IEEE 802.3)

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB88320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            return c
        }
    }()

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let index = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32Table[index] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    // MARK: - CRC16-ARC (BLE V2 Frame Checksum)

    static func crc16ARC(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : (crc >> 1)
            }
        }
        return crc
    }

    // MARK: - AES-128-CTR (BLE V2 Command Channel Cipher)

    /// AES-128-CTR with the key reused as the initial big-endian counter block (restarts per message).
    static func aes128CTR(key: Data, input: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 else { throw XiaomiCryptoError.invalidKeyLength }
        if input.isEmpty { return Data() }

        var cryptor: CCCryptorRef?
        let created = key.withUnsafeBytes { keyPtr in
            CCCryptorCreateWithMode(
                CCOperation(kCCEncrypt),
                CCMode(kCCModeCTR),
                CCAlgorithm(kCCAlgorithmAES),
                CCPadding(ccNoPadding),
                keyPtr.baseAddress,
                keyPtr.baseAddress,
                key.count,
                nil,
                0,
                0,
                CCModeOptions(kCCModeOptionCTR_BE),
                &cryptor
            )
        }
        guard created == kCCSuccess, let cryptorRef = cryptor else {
            throw XiaomiCryptoError.aesFailure(created)
        }
        defer { CCCryptorRelease(cryptorRef) }

        var out = [UInt8](repeating: 0, count: input.count)
        var moved: size_t = 0
        let status = input.withUnsafeBytes { inPtr in
            CCCryptorUpdate(cryptorRef, inPtr.baseAddress, input.count, &out, out.count, &moved)
        }
        guard status == kCCSuccess else {
            throw XiaomiCryptoError.aesFailure(status)
        }
        return Data(out[0..<moved])
    }

    // MARK: - HMAC-SHA256 & HKDF

    static func hmacSHA256(key: Data, data: Data) -> Data {
        let symmetricKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: symmetricKey)
        return Data(mac)
    }

    static func deriveSessionKeys(
        authKey: Data,
        phoneNonce: Data,
        watchNonce: Data
    ) -> XiaomiSessionKeys {
        let inputKey = SymmetricKey(data: authKey)
        var salt = Data()
        salt.append(phoneNonce)
        salt.append(watchNonce)
        let info = Data("miwear-auth".utf8)

        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: salt,
            info: info,
            outputByteCount: 64
        )
        let bytes = derived.withUnsafeBytes { Data($0) }

        return XiaomiSessionKeys(
            decryptionKey: bytes.subdata(in: 0..<16),
            encryptionKey: bytes.subdata(in: 16..<32),
            decryptionIV: bytes.subdata(in: 32..<36),
            encryptionIV: bytes.subdata(in: 36..<40)
        )
    }

    // MARK: - AES-128-CCM (RFC 3610)

    static func aes128CCMEncrypt(
        key: Data,
        nonce: Data,
        plaintext: Data,
        aad: Data = Data(),
        tagLength: Int = 4
    ) throws -> Data {
        guard key.count == kCCKeySizeAES128 else { throw XiaomiCryptoError.invalidKeyLength }
        guard (7...13).contains(nonce.count) else { throw XiaomiCryptoError.invalidNonceLength }
        guard [4, 6, 8, 10, 12, 14, 16].contains(tagLength) else { throw XiaomiCryptoError.invalidTagLength }

        let l = 15 - nonce.count
        let mac = try computeCBCMAC(key: key, nonce: nonce, payload: plaintext, aad: aad, tagLength: tagLength, l: l)

        // CTR keystream for S0 (tag mask) and message blocks
        let s0 = try aes128ECBEncryptBlock(key: key, block: makeCounterBlock(nonce: nonce, counter: 0, l: l))

        var ciphertext = Data(count: plaintext.count)
        let blockCount = (plaintext.count + 15) / 16
        for i in 0..<blockCount {
            let counter = UInt64(i + 1)
            let si = try aes128ECBEncryptBlock(key: key, block: makeCounterBlock(nonce: nonce, counter: counter, l: l))
            let start = i * 16
            let end = min(start + 16, plaintext.count)
            for j in start..<end {
                ciphertext[j] = plaintext[plaintext.index(plaintext.startIndex, offsetBy: j)] ^ si[j - start]
            }
        }

        var tag = Data(count: tagLength)
        for i in 0..<tagLength {
            tag[i] = mac[i] ^ s0[i]
        }

        ciphertext.append(tag)
        return ciphertext
    }

    static func aes128CCMDecrypt(
        key: Data,
        nonce: Data,
        ciphertextAndTag: Data,
        aad: Data = Data(),
        tagLength: Int = 4
    ) throws -> Data {
        guard key.count == kCCKeySizeAES128 else { throw XiaomiCryptoError.invalidKeyLength }
        guard (7...13).contains(nonce.count) else { throw XiaomiCryptoError.invalidNonceLength }
        guard [4, 6, 8, 10, 12, 14, 16].contains(tagLength) else { throw XiaomiCryptoError.invalidTagLength }
        guard ciphertextAndTag.count >= tagLength else { throw XiaomiCryptoError.authenticationFailed }

        let l = 15 - nonce.count
        let cipherLength = ciphertextAndTag.count - tagLength
        let ciphertext = ciphertextAndTag.prefix(cipherLength)
        let receivedTag = ciphertextAndTag.suffix(tagLength)

        let s0 = try aes128ECBEncryptBlock(key: key, block: makeCounterBlock(nonce: nonce, counter: 0, l: l))

        var plaintext = Data(count: cipherLength)
        let blockCount = (cipherLength + 15) / 16
        for i in 0..<blockCount {
            let counter = UInt64(i + 1)
            let si = try aes128ECBEncryptBlock(key: key, block: makeCounterBlock(nonce: nonce, counter: counter, l: l))
            let start = i * 16
            let end = min(start + 16, cipherLength)
            for j in start..<end {
                plaintext[j] = ciphertext[ciphertext.index(ciphertext.startIndex, offsetBy: j)] ^ si[j - start]
            }
        }

        let computedMAC = try computeCBCMAC(key: key, nonce: nonce, payload: plaintext, aad: aad, tagLength: tagLength, l: l)
        var expectedTag = Data(count: tagLength)
        for i in 0..<tagLength {
            expectedTag[i] = computedMAC[i] ^ s0[i]
        }

        guard constantTimeEqual(Data(receivedTag), expectedTag) else {
            throw XiaomiCryptoError.authenticationFailed
        }

        return plaintext
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[lhs.index(lhs.startIndex, offsetBy: i)] ^ rhs[rhs.index(rhs.startIndex, offsetBy: i)]
        }
        return diff == 0
    }

    private static func makeCounterBlock(nonce: Data, counter: UInt64, l: Int) -> Data {
        var block = Data(count: 16)
        block[0] = UInt8(l - 1)
        for i in 0..<nonce.count {
            block[1 + i] = nonce[nonce.index(nonce.startIndex, offsetBy: i)]
        }
        var value = counter
        for i in 0..<l {
            block[15 - i] = UInt8(value & 0xFF)
            value >>= 8
        }
        return block
    }

    private static func computeCBCMAC(
        key: Data,
        nonce: Data,
        payload: Data,
        aad: Data,
        tagLength: Int,
        l: Int
    ) throws -> Data {
        // B0
        var b0 = Data(count: 16)
        let aadFlag: UInt8 = aad.isEmpty ? 0 : 0x40
        let mField: UInt8 = UInt8(((tagLength - 2) / 2) << 3)
        let lField: UInt8 = UInt8(l - 1)
        b0[0] = aadFlag | mField | lField
        for i in 0..<nonce.count {
            b0[1 + i] = nonce[nonce.index(nonce.startIndex, offsetBy: i)]
        }
        var payloadLen = UInt64(payload.count)
        for i in 0..<l {
            b0[15 - i] = UInt8(payloadLen & 0xFF)
            payloadLen >>= 8
        }

        var x = try aes128ECBEncryptBlock(key: key, block: b0)

        // Associated Data
        if !aad.isEmpty {
            var encodedAAD = Data()
            if aad.count < 0xFF00 {
                let len = UInt16(aad.count)
                encodedAAD.append(UInt8((len >> 8) & 0xFF))
                encodedAAD.append(UInt8(len & 0xFF))
            } else {
                encodedAAD.append(contentsOf: [0xFF, 0xFE])
                let len = UInt32(aad.count)
                encodedAAD.append(UInt8((len >> 24) & 0xFF))
                encodedAAD.append(UInt8((len >> 16) & 0xFF))
                encodedAAD.append(UInt8((len >> 8) & 0xFF))
                encodedAAD.append(UInt8(len & 0xFF))
            }
            encodedAAD.append(aad)
            let rem = encodedAAD.count % 16
            if rem != 0 {
                encodedAAD.append(Data(count: 16 - rem))
            }
            for offset in stride(from: 0, to: encodedAAD.count, by: 16) {
                var block = Data(count: 16)
                for i in 0..<16 {
                    block[i] = x[i] ^ encodedAAD[offset + i]
                }
                x = try aes128ECBEncryptBlock(key: key, block: block)
            }
        }

        // Payload
        if !payload.isEmpty {
            var padded = payload
            let rem = padded.count % 16
            if rem != 0 {
                padded.append(Data(count: 16 - rem))
            }
            for offset in stride(from: 0, to: padded.count, by: 16) {
                var block = Data(count: 16)
                for i in 0..<16 {
                    block[i] = x[i] ^ padded[padded.index(padded.startIndex, offsetBy: offset + i)]
                }
                x = try aes128ECBEncryptBlock(key: key, block: block)
            }
        }

        return x.prefix(tagLength)
    }

    private static func aes128ECBEncryptBlock(key: Data, block: Data) throws -> Data {
        var outBytes = [UInt8](repeating: 0, count: 16)
        var outLength: size_t = 0
        let status = key.withUnsafeBytes { keyPtr in
            block.withUnsafeBytes { blockPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES128),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress,
                    kCCKeySizeAES128,
                    nil,
                    blockPtr.baseAddress,
                    16,
                    &outBytes,
                    16,
                    &outLength
                )
            }
        }
        guard status == kCCSuccess else {
            throw XiaomiCryptoError.aesFailure(status)
        }
        return Data(outBytes)
    }
}
