import Foundation

// MARK: - Xiaomi BLE V2 Frame Transport (FE95 / RX 005E / TX 005F)

enum MiFrame {
    static let kindNack: UInt8 = 0
    static let kindAck: UInt8 = 1
    static let kindSessionConfig: UInt8 = 2
    static let kindData: UInt8 = 3

    struct Packet {
        let kind: UInt8
        let seq: UInt8
        let payload: Data
    }

    /// START_SESSION_REQUEST: opcode 1, TLVs version 01.00.00, max frame 0xFC00,
    /// TX window 32, send timeout 10000 ms.
    static let startSessionPayload = Data([
        0x01,
        0x01, 0x03, 0x00, 0x01, 0x00, 0x00,
        0x02, 0x02, 0x00, 0x00, 0xFC,
        0x03, 0x02, 0x00, 0x20, 0x00,
        0x04, 0x02, 0x00, 0x10, 0x27
    ])

    static let txWindow: UInt8 = 32

    static func resendSeqs(next: UInt8, nack: UInt8) -> [UInt8] {
        let pending = next &- nack
        guard pending > 0, pending <= txWindow else { return [] }
        return (0..<pending).map { nack &+ $0 }
    }

    /// a5 a5 | kind | seq | len (u16 LE) | crc16-ARC (u16 LE) | payload
    static func encode(kind: UInt8, seq: UInt8, payload: Data) -> Data {
        let len = UInt16(payload.count)
        let crc = XiaomiCrypto.crc16ARC(payload)
        var out = Data([0xA5, 0xA5, kind & 0x0F, seq])
        out.append(contentsOf: [
            UInt8(len & 0xFF), UInt8(len >> 8),
            UInt8(crc & 0xFF), UInt8(crc >> 8)
        ])
        out.append(payload)
        return out
    }

    /// Removes every complete frame from the front of `buffer`.
    static func drain(_ buffer: inout [UInt8]) -> [Packet] {
        var packets: [Packet] = []
        while buffer.count >= 2 {
            guard buffer[0] == 0xA5, buffer[1] == 0xA5 else {
                if let next = buffer.dropFirst().firstIndex(of: 0xA5) {
                    buffer.removeFirst(next)
                } else {
                    buffer.removeAll()
                }
                continue
            }
            guard buffer.count >= 3 else { break }
            guard (buffer[2] & 0x0F) <= kindData else {
                buffer.removeFirst()
                continue
            }
            guard buffer.count >= 8 else { break }
            let len = Int(buffer[4]) | (Int(buffer[5]) << 8)
            guard buffer.count >= 8 + len else { break }
            let crc = UInt16(buffer[6]) | (UInt16(buffer[7]) << 8)
            let payload = Data(buffer[8..<(8 + len)])
            let kind = buffer[2] & 0x0F
            let seq = buffer[3]
            buffer.removeFirst(8 + len)
            if XiaomiCrypto.crc16ARC(payload) == crc {
                packets.append(Packet(kind: kind, seq: seq, payload: payload))
            }
        }
        return packets
    }
}

// MARK: - Minimal Pure-Swift Protobuf Encoder / Decoder

struct ProtobufWriter {
    private(set) var data = Data()

    mutating func writeVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        data.append(UInt8(v))
    }

    mutating func writeTag(fieldNumber: Int, wireType: UInt64) {
        writeVarint(UInt64(fieldNumber << 3) | wireType)
    }

    mutating func writeVarintField(_ fieldNumber: Int, _ value: UInt64) {
        writeTag(fieldNumber: fieldNumber, wireType: 0)
        writeVarint(value)
    }

    mutating func writeUInt32(fieldNumber: Int, value: UInt32) {
        writeVarintField(fieldNumber, UInt64(value))
    }

    mutating func writeBytes(fieldNumber: Int, value: Data) {
        writeTag(fieldNumber: fieldNumber, wireType: 2)
        writeVarint(UInt64(value.count))
        data.append(value)
    }

    mutating func writeString(fieldNumber: Int, value: String) {
        writeBytes(fieldNumber: fieldNumber, value: Data(value.utf8))
    }

    mutating func writeMessage(fieldNumber: Int, build: (inout ProtobufWriter) -> Void) {
        var nested = ProtobufWriter()
        build(&nested)
        writeBytes(fieldNumber: fieldNumber, value: nested.data)
    }
}

struct PBMessage {
    private(set) var varints: [Int: UInt64] = [:]
    private(set) var blobs: [Int: Data] = [:]

    init?(_ data: Data) {
        let b = [UInt8](data)
        var i = 0

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while i < b.count, shift < 64 {
                let x = b[i]
                i += 1
                result |= UInt64(x & 0x7F) << shift
                if (x & 0x80) == 0 { return result }
                shift += 7
            }
            return nil
        }

        while i < b.count {
            guard let key = readVarint() else { return nil }
            let field = Int(key >> 3)
            guard field > 0 else { return nil }
            switch key & 7 {
            case 0:
                guard let v = readVarint() else { return nil }
                varints[field] = v
            case 1:
                guard b.count - i >= 8 else { return nil }
                i += 8
            case 2:
                guard let n = readVarint(), n <= UInt64(b.count - i) else { return nil }
                blobs[field] = Data(b[i..<(i + Int(n))])
                i += Int(n)
            case 5:
                guard b.count - i >= 4 else { return nil }
                i += 4
            default:
                return nil
            }
        }
    }

    func message(_ field: Int) -> PBMessage? {
        blobs[field].flatMap(PBMessage.init)
    }

    static func repeatedBlobs(in data: Data, fieldNumber targetField: Int) -> [Data] {
        let b = [UInt8](data)
        var i = 0
        var results: [Data] = []

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while i < b.count, shift < 64 {
                let x = b[i]
                i += 1
                result |= UInt64(x & 0x7F) << shift
                if (x & 0x80) == 0 { return result }
                shift += 7
            }
            return nil
        }

        while i < b.count {
            guard let key = readVarint() else { break }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard readVarint() != nil else { return results }
            case 1:
                guard b.count - i >= 8 else { return results }
                i += 8
            case 2:
                guard let n = readVarint(), n <= UInt64(b.count - i) else { return results }
                let slice = Data(b[i..<(i + Int(n))])
                if field == targetField {
                    results.append(slice)
                }
                i += Int(n)
            case 5:
                guard b.count - i >= 4 else { return results }
                i += 4
            default:
                return results
            }
        }
        return results
    }
}

struct InstalledWatchFace: Identifiable, Equatable {
    let id: String
    let name: String
    let isActive: Bool
    let canDelete: Bool
    let version: UInt64
}

// MARK: - WatchFace Binary Metadata Parser

enum WatchFaceBinaryParser {
    static func extractMetadata(from file: WatchFaceFile) -> (id: String, version: UInt64) {
        let bytes = [UInt8](file.data)

        // Version (bytes 4..<8 little-endian uint32 in Xiaomi watchface header, including 0)
        var version: UInt64 = 0
        if bytes.count >= 8 {
            let v = UInt32(bytes[4])
                | (UInt32(bytes[5]) << 8)
                | (UInt32(bytes[6]) << 16)
                | (UInt32(bytes[7]) << 24)
            version = UInt64(v)
        }

        // Watchface ID: try ASCII digits at offset 40..<64 first
        if bytes.count >= 45 {
            let end = min(bytes.count, 64)
            var digits: [UInt8] = []
            for idx in 40..<end {
                let c = bytes[idx]
                if c >= 0x30 && c <= 0x39 {
                    digits.append(c)
                } else {
                    break
                }
            }
            if digits.count >= 5, let idStr = String(bytes: digits, encoding: .ascii) {
                return (idStr, version)
            }
        }

        // Fallback: leading digits from filename (e.g. "565700114_watchface_xxx.bin")
        let prefixDigits = file.fileName.prefix { $0.isNumber }
        if prefixDigits.count >= 5 {
            return (String(prefixDigits), version)
        }

        // Last resort: first 9 chars of MD5
        return (String(file.md5Hex.prefix(9)), version)
    }
}

// MARK: - Verified Xiaomi BLE V2 Protobuf Command Builder

enum WearPacketBuilder {
    static let typeAuth: UInt64 = 1
    static let subtypeNonce: UInt64 = 26
    static let subtypeAuthConfirm: UInt64 = 27

    static let typeWatchFace: UInt64 = 4
    static let subtypeWatchFaceList: UInt64 = 0
    static let subtypeWatchFaceSetActive: UInt64 = 1
    static let subtypeWatchFaceDelete: UInt64 = 2
    static let subtypeWatchFacePrepare: UInt64 = 4
    static let subtypeWatchFaceResult: UInt64 = 5

    static let typeMass: UInt64 = 22
    static let subtypeMassPrepare: UInt64 = 0
    static let subtypeMassControl: UInt64 = 1

    /// Step 1: Command{1: 1, 2: 26, 3: Account{30: AppVerify{1: phoneNonce}}}
    static func buildGetNonceRequest(phoneNonce: Data) -> Data {
        var packet = ProtobufWriter()
        packet.writeVarintField(1, typeAuth)
        packet.writeVarintField(2, subtypeNonce)
        packet.writeMessage(fieldNumber: 3) { account in
            account.writeMessage(fieldNumber: 30) { verify in
                verify.writeBytes(fieldNumber: 1, value: phoneNonce)
            }
        }
        return packet.data
    }

    /// Step 3: derives session keys, verifies watch HMAC, and builds
    /// Command{1: 1, 2: 27, 3: Account{32: AppConfirm{1: hmac, 2: ccm(CompanionDevice)}}}
    static func buildAuthConfirmRequest(
        authKey: Data,
        phoneNonce: Data,
        watchNonce: Data,
        watchHmac: Data,
        deviceName: String
    ) throws -> (command: Data, keys: XiaomiSessionKeys) {
        let keys = XiaomiCrypto.deriveSessionKeys(
            authKey: authKey,
            phoneNonce: phoneNonce,
            watchNonce: watchNonce
        )

        var watchThenPhone = Data()
        watchThenPhone.append(watchNonce)
        watchThenPhone.append(phoneNonce)
        let expectedWatchHmac = XiaomiCrypto.hmacSHA256(key: keys.decryptionKey, data: watchThenPhone)
        guard expectedWatchHmac == watchHmac else {
            throw NSError(
                domain: "Auth",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "AuthKey가 워치와 일치하지 않습니다(HMAC 불일치). 계정 탭에서 AuthKey를 다시 확인하세요."]
            )
        }

        // CompanionDevice: device_type=iOS(1), device_name, app_capability=0xFFFFFFFF
        var companion = ProtobufWriter()
        companion.writeVarintField(1, 1)
        companion.writeString(fieldNumber: 3, value: deviceName)
        companion.writeVarintField(4, 0xFFFF_FFFF)

        let ccmNonce = keys.encryptionIV + Data(count: 8)
        let encryptedCompanion = try XiaomiCrypto.aes128CCMEncrypt(
            key: keys.encryptionKey,
            nonce: ccmNonce,
            plaintext: companion.data,
            aad: Data(),
            tagLength: 4
        )

        var phoneThenWatch = Data()
        phoneThenWatch.append(phoneNonce)
        phoneThenWatch.append(watchNonce)
        let appHmac = XiaomiCrypto.hmacSHA256(key: keys.encryptionKey, data: phoneThenWatch)

        var packet = ProtobufWriter()
        packet.writeVarintField(1, typeAuth)
        packet.writeVarintField(2, subtypeAuthConfirm)
        packet.writeMessage(fieldNumber: 3) { account in
            account.writeMessage(fieldNumber: 32) { confirm in
                confirm.writeBytes(fieldNumber: 1, value: appHmac)
                confirm.writeBytes(fieldNumber: 2, value: encryptedCompanion)
            }
        }
        return (packet.data, keys)
    }

    /// Command{1: 4, 2: 0} — list installed watchfaces on the watch.
    static func buildWatchFaceListRequest() -> Data {
        var packet = ProtobufWriter()
        packet.writeVarintField(1, typeWatchFace)
        packet.writeVarintField(2, subtypeWatchFaceList)
        return packet.data
    }

    /// Command{1: 4, 2: 1, 6: Face{2: watchFaceId}} — switch active watchface.
    static func buildWatchFaceSetActiveRequest(watchFaceId: String) -> Data {
        var packet = ProtobufWriter()
        packet.writeVarintField(1, typeWatchFace)
        packet.writeVarintField(2, subtypeWatchFaceSetActive)
        packet.writeMessage(fieldNumber: 6) { face in
            face.writeString(fieldNumber: 2, value: watchFaceId)
        }
        return packet.data
    }

    /// Command{1: 4, 2: 2, 6: Face{2: watchFaceId}} — remove installed watchface.
    static func buildWatchFaceDeleteRequest(watchFaceId: String) -> Data {
        var packet = ProtobufWriter()
        packet.writeVarintField(1, typeWatchFace)
        packet.writeVarintField(2, subtypeWatchFaceDelete)
        packet.writeMessage(fieldNumber: 6) { face in
            face.writeString(fieldNumber: 2, value: watchFaceId)
        }
        return packet.data
    }

    /// Command{1: 22, 2: 1, 24: Mass{3: Control{1: 1(cancel), 2: dataType, 3: md5}}}
    static func buildMassControlCancelRequest(dataType: UInt32 = 16, md5: Data) -> Data {
        var packet = ProtobufWriter()
        packet.writeVarintField(1, typeMass)
        packet.writeVarintField(2, subtypeMassControl)
        packet.writeMessage(fieldNumber: 24) { mass in
            mass.writeMessage(fieldNumber: 3) { control in
                control.writeVarintField(1, 1)
                control.writeVarintField(2, UInt64(dataType))
                control.writeBytes(fieldNumber: 3, value: md5)
            }
        }
        return packet.data
    }

    /// Parses Command{4, 0} -> watchface(6).watchfaceList(1).repeated(1)
    static func parseInstalledWatchFaces(from message: PBMessage) -> [InstalledWatchFace] {
        guard let listBlob = message.message(6)?.blobs[1] else { return [] }
        let items = PBMessage.repeatedBlobs(in: listBlob, fieldNumber: 1)
        return items.compactMap { itemBlob in
            guard let item = PBMessage(itemBlob),
                  let idData = item.blobs[1],
                  let id = String(data: idData, encoding: .utf8),
                  !id.isEmpty else {
                return nil
            }
            let name = item.blobs[2].flatMap { String(data: $0, encoding: .utf8) } ?? id
            let isActive = (item.varints[3] ?? 0) != 0
            let canDelete = (item.varints[4] ?? 0) != 0
            let version = item.varints[5] ?? 0
            return InstalledWatchFace(
                id: id,
                name: name.isEmpty ? id : name,
                isActive: isActive,
                canDelete: canDelete,
                version: version
            )
        }
    }

    /// Command{1: 4, 2: 4, 6: Face{6: Prepare{1: watchFaceId, 2: size, 3: version}}}
    static func buildWatchFacePrepareRequest(
        watchFaceId: String,
        size: Int,
        version: UInt64
    ) -> Data {
        var packet = ProtobufWriter()
        packet.writeVarintField(1, typeWatchFace)
        packet.writeVarintField(2, subtypeWatchFacePrepare)
        packet.writeMessage(fieldNumber: 6) { face in
            face.writeMessage(fieldNumber: 6) { info in
                info.writeString(fieldNumber: 1, value: watchFaceId)
                info.writeVarintField(2, UInt64(max(0, size)))
                info.writeVarintField(3, version)
            }
        }
        return packet.data
    }

    /// Command{1: 22, 2: 0, 24: Mass{1: Prepare{1: dataType(16), 2: md5, 3: totalSize}}}
    static func buildMassPrepareRequest(
        dataType: UInt32 = 16,
        md5: Data,
        totalSize: Int
    ) -> Data {
        var packet = ProtobufWriter()
        packet.writeVarintField(1, typeMass)
        packet.writeVarintField(2, subtypeMassPrepare)
        packet.writeMessage(fieldNumber: 24) { mass in
            mass.writeMessage(fieldNumber: 1) { req in
                req.writeVarintField(1, UInt64(dataType))
                req.writeBytes(fieldNumber: 2, value: md5)
                req.writeVarintField(3, UInt64(max(0, totalSize)))
            }
        }
        return packet.data
    }

    /// [0x00, 0x10] + md5 (16B) + size (u32 LE) + fileData + crc32 (u32 LE over all preceding bytes)
    static func buildMassEnvelope(fileData: Data, md5: Data) -> Data {
        var out = Data([0x00, 0x10])
        out.append(md5)
        withUnsafeBytes(of: UInt32(fileData.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(fileData)
        let crc = XiaomiCrypto.crc32(out)
        withUnsafeBytes(of: crc.littleEndian) { out.append(contentsOf: $0) }
        return out
    }

    /// [0x02, 0x01] + totalSlices (u16 LE) + sliceIndex1Based (u16 LE) + chunk
    static func buildMassSlicePayload(
        totalSlices: UInt16,
        sliceIndex1Based: UInt16,
        chunk: Data
    ) -> Data {
        var out = Data([0x02, 0x01])
        withUnsafeBytes(of: totalSlices.littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: sliceIndex1Based.littleEndian) { out.append(contentsOf: $0) }
        out.append(chunk)
        return out
    }
}
