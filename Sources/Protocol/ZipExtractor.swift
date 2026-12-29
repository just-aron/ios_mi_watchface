import Compression
import Foundation

struct ZipEntry {
    let name: String
    let compressionMethod: UInt16
    let compressedSize: Int
    let uncompressedSize: Int
    let localHeaderOffset: Int
}

enum ZipExtractor {
    /// Checks for standard ZIP local file header signature ("PK\x03\x04").
    static func isZipData(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let s = data.startIndex
        return data[s] == 0x50
            && data[s + 1] == 0x4B
            && data[s + 2] == 0x03
            && data[s + 3] == 0x04
    }

    /// Parses Central Directory records (supports Data Descriptor bit 3).
    static func listEntries(in data: Data) -> [ZipEntry] {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { return [] }

        // Locate End of Central Directory (0x06054B50) scanning backwards (up to 64KB comment).
        let minOffset = max(0, bytes.count - 65557)
        var eocdOffset: Int?
        var idx = bytes.count - 22
        while idx >= minOffset {
            if readUInt32LE(bytes, at: idx) == 0x06054B50 {
                eocdOffset = idx
                break
            }
            idx -= 1
        }
        guard let eocd = eocdOffset else { return [] }

        let totalEntries = Int(readUInt16LE(bytes, at: eocd + 10))
        let cdOffset = Int(readUInt32LE(bytes, at: eocd + 16))
        guard cdOffset >= 0, cdOffset < bytes.count else { return [] }

        var entries: [ZipEntry] = []
        var pos = cdOffset

        for _ in 0..<totalEntries {
            guard pos + 46 <= bytes.count else { break }
            guard readUInt32LE(bytes, at: pos) == 0x02014B50 else { break }

            let method = readUInt16LE(bytes, at: pos + 10)
            let compSize = Int(readUInt32LE(bytes, at: pos + 20))
            let uncompSize = Int(readUInt32LE(bytes, at: pos + 24))
            let nameLen = Int(readUInt16LE(bytes, at: pos + 28))
            let extraLen = Int(readUInt16LE(bytes, at: pos + 30))
            let commentLen = Int(readUInt16LE(bytes, at: pos + 32))
            let localOffset = Int(readUInt32LE(bytes, at: pos + 42))

            let nameStart = pos + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= bytes.count else { break }

            let name = String(bytes: bytes[nameStart..<nameEnd], encoding: .utf8)
                ?? String(bytes: bytes[nameStart..<nameEnd], encoding: .isoLatin1)
                ?? ""

            entries.append(ZipEntry(
                name: name,
                compressionMethod: method,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOffset
            ))

            pos = nameEnd + extraLen + commentLen
        }

        return entries
    }

    static func extractEntry(_ entry: ZipEntry, from data: Data) -> Data? {
        let bytes = [UInt8](data)
        let local = entry.localHeaderOffset
        guard local >= 0, local + 30 <= bytes.count else { return nil }
        guard readUInt32LE(bytes, at: local) == 0x04034B50 else { return nil }

        let nameLen = Int(readUInt16LE(bytes, at: local + 26))
        let extraLen = Int(readUInt16LE(bytes, at: local + 28))
        let dataStart = local + 30 + nameLen + extraLen
        let dataEnd = dataStart + entry.compressedSize
        guard dataStart >= 0, dataEnd <= bytes.count, entry.compressedSize >= 0 else { return nil }

        if entry.compressionMethod == 0 {
            return Data(bytes[dataStart..<dataEnd])
        }

        if entry.compressionMethod == 8 {
            guard entry.uncompressedSize > 0 else { return Data() }
            var dst = [UInt8](repeating: 0, count: entry.uncompressedSize)
            let decodedSize = bytes[dataStart..<dataEnd].withUnsafeBufferPointer { srcPtr in
                dst.withUnsafeMutableBufferPointer { dstPtr -> Int in
                    guard let srcBase = srcPtr.baseAddress, let dstBase = dstPtr.baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstBase,
                        entry.uncompressedSize,
                        srcBase,
                        entry.compressedSize,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            guard decodedSize > 0 else { return nil }
            return Data(dst[0..<decodedSize])
        }

        return nil
    }

    /// Extracts `resource.bin` (preferred) or the largest `.bin` / `.face` entry from a watchface ZIP.
    /// Returns `nil` for QuickApp `.rpk` archives containing `manifest.json`.
    static func extractWatchFaceBinary(from zipData: Data) -> (data: Data, innerName: String)? {
        guard isZipData(zipData) else { return nil }
        let entries = listEntries(in: zipData)
        guard !entries.isEmpty else { return nil }

        // Do not unwrap QuickApp (.rpk) archives containing manifest.json
        let hasManifest = entries.contains {
            let lower = $0.name.lowercased()
            return lower == "manifest.json" || lower.hasSuffix("/manifest.json")
        }
        if hasManifest {
            return nil
        }

        let target: ZipEntry? = entries.first {
            let lower = $0.name.lowercased()
            return lower == "resource.bin" || lower.hasSuffix("/resource.bin")
        } ?? entries
            .filter {
                let lower = $0.name.lowercased()
                return (lower.hasSuffix(".bin") || lower.hasSuffix(".face")) && !$0.name.hasSuffix("/")
            }
            .max { $0.uncompressedSize < $1.uncompressedSize }

        guard let entry = target, let extracted = extractEntry(entry, from: zipData), !extracted.isEmpty else {
            return nil
        }

        let innerName = (entry.name as NSString).lastPathComponent
        return (extracted, innerName.isEmpty ? "resource.bin" : innerName)
    }

    /// Extracts an embedded preview image (.png / .jpg / .jpeg / .webp) from a watchface ZIP if present.
    static func extractPreviewImage(from zipData: Data) -> Data? {
        guard isZipData(zipData) else { return nil }
        let entries = listEntries(in: zipData)
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp"]
        let candidates = entries.filter { entry in
            guard !entry.name.hasSuffix("/") else { return false }
            let lower = entry.name.lowercased()
            if lower.contains("__macosx/") { return false }
            let fileName = (lower as NSString).lastPathComponent
            if fileName.hasPrefix("._") { return false }
            let ext = (fileName as NSString).pathExtension
            return imageExts.contains(ext)
        }
        guard !candidates.isEmpty else { return nil }

        let keywords = ["preview", "icon", "thumb", "cover"]
        let primary = candidates.first { entry in
            let fileName = (entry.name.lowercased() as NSString).lastPathComponent
            return keywords.contains(where: { fileName.contains($0) }) && !fileName.contains("aod")
        }
        let secondary = candidates.first { entry in
            let fileName = (entry.name.lowercased() as NSString).lastPathComponent
            return keywords.contains(where: { fileName.contains($0) })
        }
        let target = primary ?? secondary ?? candidates.max { $0.uncompressedSize < $1.uncompressedSize }

        guard let entry = target, let extracted = extractEntry(entry, from: zipData), !extracted.isEmpty else {
            return nil
        }
        return extracted
    }

    private static func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
