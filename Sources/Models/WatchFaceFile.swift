import CryptoKit
import Foundation

struct WatchFaceFile: Identifiable, Equatable {
    let id = UUID()
    let fileName: String
    let fileURL: URL?
    let previewImageURL: URL?
    let data: Data
    let sizeBytes: Int
    let md5Bytes: Data
    let md5Hex: String
    let crc32: UInt32
    let addedAt: Date

    static func load(from url: URL, previewImageURL: URL? = nil) throws -> WatchFaceFile {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        guard !data.isEmpty else {
            throw NSError(
                domain: "WatchFaceFile",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "선택한 파일이 비어 있습니다."]
            )
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modDate = (attrs?[.modificationDate] as? Date) ?? Date()

        return make(
            fileName: url.lastPathComponent,
            fileURL: url,
            previewImageURL: previewImageURL,
            data: data,
            addedAt: modDate
        )
    }

    static func make(
        fileName: String,
        fileURL: URL?,
        previewImageURL: URL? = nil,
        data: Data,
        addedAt: Date = Date()
    ) -> WatchFaceFile {
        let digest = Insecure.MD5.hash(data: data)
        let md5Bytes = Data(digest)
        let md5Hex = XiaomiCrypto.hexString(md5Bytes)
        let crc = XiaomiCrypto.crc32(data)

        return WatchFaceFile(
            fileName: fileName,
            fileURL: fileURL,
            previewImageURL: previewImageURL,
            data: data,
            sizeBytes: data.count,
            md5Bytes: md5Bytes,
            md5Hex: md5Hex,
            crc32: crc,
            addedAt: addedAt
        )
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
    }

    var crc32Hex: String {
        String(format: "%08X", crc32)
    }

    static func == (lhs: WatchFaceFile, rhs: WatchFaceFile) -> Bool {
        lhs.fileName == rhs.fileName && lhs.md5Hex == rhs.md5Hex && lhs.sizeBytes == rhs.sizeBytes
    }
}
