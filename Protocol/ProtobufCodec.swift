import Foundation

// MARK: - Minimal Pure-Swift Protobuf Encoder / Decoder

struct ProtobufWriter {
    private(set) var data = Data()

    mutating func writeVarint(_ value: UInt64) {
        var v = value
        while true {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                byte |= 0x80
            }
            data.append(byte)
            if v == 0 { break }
        }
    }

    mutating func writeTag(fieldNumber: Int, wireType: UInt64) {
        writeVarint(UInt64(fieldNumber << 3) | wireType)
    }

    mutating func writeUInt32(fieldNumber: Int, value: UInt32) {
        writeTag(fieldNumber: fieldNumber, wireType: 0)
        writeVarint(UInt64(value))
    }

    mutating func writeInt64(fieldNumber: Int, value: Int64) {
        writeTag(fieldNumber: fieldNumber, wireType: 0)
        writeVarint(UInt64(bitPattern: value))
    }

    mutating func writeFixed32(fieldNumber: Int, value: UInt32) {
        writeTag(fieldNumber: fieldNumber, wireType: 5)
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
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

enum ProtobufWireValue {
    case varint(UInt64)
    case fixed64(UInt64)
    case lengthDelimited(Data)
    case fixed32(UInt32)
}

struct ProtobufField {
    let number: Int
    let wireType: Int
    let value: ProtobufWireValue
}

struct ProtobufReader {
    private let bytes: [UInt8]
    private var offset: Int = 0

    init(data: Data) {
        self.bytes = [UInt8](data)
    }

    mutating func readAllFields() -> [ProtobufField] {
        var fields: [ProtobufField] = []
        while offset < bytes.count {
            guard let tag = readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            guard fieldNumber > 0 else { break }

            switch wireType {
            case 0:
                guard let v = readVarint() else { return fields }
                fields.append(ProtobufField(number: fieldNumber, wireType: wireType, value: .varint(v)))
            case 1:
                guard offset + 8 <= bytes.count else { return fields }
                var v: UInt64 = 0
                for i in 0..<8 {
                    v |= UInt64(bytes[offset + i]) << (i * 8)
                }
                offset += 8
                fields.append(ProtobufField(number: fieldNumber, wireType: wireType, value: .fixed64(v)))
            case 2:
                guard let len = readVarint(),
                      len <= UInt64(bytes.count - offset) else { return fields }
                let end = offset + Int(len)
                let slice = Data(bytes[offset..<end])
                offset = end
                fields.append(ProtobufField(number: fieldNumber, wireType: wireType, value: .lengthDelimited(slice)))
            case 5:
                guard offset + 4 <= bytes.count else { return fields }
                var v: UInt32 = 0
                for i in 0..<4 {
                    v |= UInt32(bytes[offset + i]) << (i * 8)
                }
                offset += 4
                fields.append(ProtobufField(number: fieldNumber, wireType: wireType, value: .fixed32(v)))
            default:
                return fields
            }
        }
        return fields
    }

    private mutating func readVarint() -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }

    /// Recursively searches for the first length-delimited field matching `expectedLength`.
    static func findBytes(in data: Data, expectedLength: Int, depth: Int = 0) -> Data? {
        guard depth < 4 else { return nil }
        var reader = ProtobufReader(data: data)
        for field in reader.readAllFields() {
            if case .lengthDelimited(let payload) = field.value {
                if payload.count == expectedLength {
                    return payload
                }
                if let nested = findBytes(in: payload, expectedLength: expectedLength, depth: depth + 1) {
                    return nested
                }
            }
        }
        return nil
    }
}

// MARK: - Xiaomi WearPacket Envelope Builder

/// Xiaomi Wear (Mi Fitness / HyperOS Vela) Protobuf Packet Envelope
/// Reference structure:
///   WearPacket {
///     uint32 type = 1; // 1: ACCOUNT, 2: SYSTEM, 8: WATCH_FACE, ...
///     uint32 id   = 2; // command id
///     oneof payload { ... }
///   }
enum WearPacketBuilder {
    enum PacketType: UInt32 {
        case account = 1
        case system = 2
        case watchFace = 8
        case mass = 12
    }

    enum AccountCommand: UInt32 {
        case verifyDeviceKey = 1
        case getNonce = 26
        case authConfirm = 27
    }

    enum WatchFaceCommand: UInt32 {
        case prepareInstall = 5
    }

    enum MassCommand: UInt32 {
        case prepare = 1
        case data = 2
    }

    static func buildGetNonceRequest(phoneNonce: Data) -> Data {
        var packet = ProtobufWriter()
        packet.writeUInt32(fieldNumber: 1, value: PacketType.account.rawValue)
        packet.writeUInt32(fieldNumber: 2, value: AccountCommand.getNonce.rawValue)
        packet.writeMessage(fieldNumber: 3) { account in
            account.writeMessage(fieldNumber: 26) { nonceReq in
                nonceReq.writeBytes(fieldNumber: 1, value: phoneNonce)
            }
        }
        return packet.data
    }

    static func buildAuthConfirmRequest(hmac: Data) -> Data {
        var packet = ProtobufWriter()
        packet.writeUInt32(fieldNumber: 1, value: PacketType.account.rawValue)
        packet.writeUInt32(fieldNumber: 2, value: AccountCommand.authConfirm.rawValue)
        packet.writeMessage(fieldNumber: 3) { account in
            account.writeMessage(fieldNumber: 27) { confirm in
                confirm.writeBytes(fieldNumber: 1, value: hmac)
            }
        }
        return packet.data
    }

    static func buildWatchFacePrepareRequest(
        fileId: String,
        size: Int,
        md5: Data
    ) -> Data {
        var packet = ProtobufWriter()
        packet.writeUInt32(fieldNumber: 1, value: PacketType.watchFace.rawValue)
        packet.writeUInt32(fieldNumber: 2, value: WatchFaceCommand.prepareInstall.rawValue)
        packet.writeMessage(fieldNumber: 10) { watchFace in
            watchFace.writeMessage(fieldNumber: 5) { req in
                req.writeString(fieldNumber: 1, value: fileId)
                req.writeUInt32(fieldNumber: 2, value: UInt32(max(0, size)))
                req.writeBytes(fieldNumber: 3, value: md5)
            }
        }
        return packet.data
    }

    static func buildMassPrepareRequest(
        dataType: UInt32 = 16,
        dataId: Data,
        totalSize: Int,
        crc32: UInt32
    ) -> Data {
        var packet = ProtobufWriter()
        packet.writeUInt32(fieldNumber: 1, value: PacketType.mass.rawValue)
        packet.writeUInt32(fieldNumber: 2, value: MassCommand.prepare.rawValue)
        packet.writeMessage(fieldNumber: 14) { mass in
            mass.writeMessage(fieldNumber: 1) { req in
                req.writeUInt32(fieldNumber: 1, value: dataType)
                req.writeBytes(fieldNumber: 2, value: dataId)
                req.writeUInt32(fieldNumber: 3, value: UInt32(max(0, totalSize)))
                req.writeFixed32(fieldNumber: 4, value: crc32)
            }
        }
        return packet.data
    }

    static func buildMassDataChunk(
        segmentIndex: UInt32,
        totalSegments: UInt32,
        payload: Data
    ) -> Data {
        var packet = ProtobufWriter()
        packet.writeUInt32(fieldNumber: 1, value: PacketType.mass.rawValue)
        packet.writeUInt32(fieldNumber: 2, value: MassCommand.data.rawValue)
        packet.writeMessage(fieldNumber: 14) { mass in
            mass.writeMessage(fieldNumber: 2) { chunk in
                chunk.writeUInt32(fieldNumber: 1, value: segmentIndex)
                chunk.writeUInt32(fieldNumber: 2, value: totalSegments)
                chunk.writeBytes(fieldNumber: 3, value: payload)
            }
        }
        return packet.data
    }
}
