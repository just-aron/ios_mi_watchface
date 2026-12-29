import Foundation

@MainActor
final class WatchFaceLibrary: ObservableObject {
    @Published var items: [WatchFaceFile] = []
    @Published var selectedFile: WatchFaceFile?

    private let allowedExtensions: Set<String> = ["bin", "face", "rpk", "zip"]

    var libraryDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("WatchFaces", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var previewsDirectory: URL {
        let dir = libraryDirectory.appendingPathComponent(".previews", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func previewURL(forMD5 md5Hex: String) -> URL {
        previewsDirectory.appendingPathComponent("\(md5Hex).img")
    }

    init() {
        reload()
    }

    func reload() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: libraryDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            items = []
            return
        }

        let loaded = urls
            .filter { allowedExtensions.contains($0.pathExtension.lowercased()) || $0.pathExtension.isEmpty }
            .compactMap { url -> WatchFaceFile? in
                guard let base = try? WatchFaceFile.load(from: url) else { return nil }
                let cachedPreview = previewURL(forMD5: base.md5Hex)
                let preview = fm.fileExists(atPath: cachedPreview.path) ? cachedPreview : nil
                return WatchFaceFile(
                    fileName: base.fileName,
                    fileURL: base.fileURL,
                    previewImageURL: preview,
                    data: base.data,
                    sizeBytes: base.sizeBytes,
                    md5Bytes: base.md5Bytes,
                    md5Hex: base.md5Hex,
                    crc32: base.crc32,
                    addedAt: base.addedAt
                )
            }
            .sorted { $0.addedAt > $1.addedAt }

        items = loaded

        if let current = selectedFile,
           let matched = loaded.first(where: { $0.md5Hex == current.md5Hex && $0.fileName == current.fileName }) {
            selectedFile = matched
        } else if selectedFile == nil {
            selectedFile = loaded.first
        }
    }

    @discardableResult
    func saveDownloadedData(
        _ data: Data,
        suggestedFileName: String,
        previewImageData: Data? = nil
    ) throws -> WatchFaceFile {
        guard !data.isEmpty else {
            throw NSError(
                domain: "WatchFaceLibrary",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "다운로드된 파일이 비어 있습니다."]
            )
        }

        var finalData = data
        var finalName = suggestedFileName
        let lowerExt = (suggestedFileName as NSString).pathExtension.lowercased()
        if lowerExt != "rpk",
           ZipExtractor.isZipData(data),
           let extracted = ZipExtractor.extractWatchFaceBinary(from: data) {
            finalData = extracted.data
            let baseName = (suggestedFileName as NSString).deletingPathExtension
            let cleanBase = baseName.isEmpty ? (extracted.innerName as NSString).deletingPathExtension : baseName
            finalName = "\(cleanBase).bin"
        }

        let sanitized = sanitizeFileName(finalName)
        let targetURL = uniqueDestinationURL(for: sanitized)
        try finalData.write(to: targetURL, options: [.atomic])
        let baseFile = try WatchFaceFile.load(from: targetURL)
        var savedPreviewURL: URL?
        let resolvedPreviewData = previewImageData ?? (ZipExtractor.isZipData(data) ? ZipExtractor.extractPreviewImage(from: data) : nil)
        if let resolvedPreviewData, !resolvedPreviewData.isEmpty {
            let pURL = previewURL(forMD5: baseFile.md5Hex)
            try? resolvedPreviewData.write(to: pURL, options: [.atomic])
            if FileManager.default.fileExists(atPath: pURL.path) {
                savedPreviewURL = pURL
            }
        }
        reload()
        let finalFile = items.first(where: { $0.md5Hex == baseFile.md5Hex && $0.fileName == baseFile.fileName })
            ?? WatchFaceFile.make(
                fileName: baseFile.fileName,
                fileURL: targetURL,
                previewImageURL: savedPreviewURL,
                data: baseFile.data,
                addedAt: baseFile.addedAt
            )
        selectedFile = finalFile
        return finalFile
    }

    func resolveWatchFaceBinary(for file: WatchFaceFile) -> WatchFaceFile {
        guard file.fileURL?.pathExtension.lowercased() != "rpk",
              ZipExtractor.isZipData(file.data),
              let extracted = ZipExtractor.extractWatchFaceBinary(from: file.data) else {
            return file
        }
        return WatchFaceFile.make(
            fileName: extracted.innerName,
            fileURL: file.fileURL,
            data: extracted.data,
            addedAt: file.addedAt
        )
    }

    @discardableResult
    func importFile(from sourceURL: URL) throws -> WatchFaceFile {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: sourceURL)
        return try saveDownloadedData(data, suggestedFileName: sourceURL.lastPathComponent)
    }

    func delete(_ file: WatchFaceFile) {
        if let url = file.fileURL {
            try? FileManager.default.removeItem(at: url)
        }
        if selectedFile == file {
            selectedFile = nil
        }
        let stillUsed = items.contains { $0.id != file.id && $0.md5Hex == file.md5Hex }
        if !stillUsed {
            try? FileManager.default.removeItem(at: previewURL(forMD5: file.md5Hex))
        }
        reload()
    }

    private func sanitizeFileName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = trimmed.isEmpty ? "watchface_\(Int(Date().timeIntervalSince1970)).bin" : trimmed
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = fallback.components(separatedBy: invalid).joined(separator: "_")
        if cleaned.contains(".") {
            return cleaned
        }
        return cleaned + ".bin"
    }

    private func uniqueDestinationURL(for fileName: String) -> URL {
        let fm = FileManager.default
        let candidate = libraryDirectory.appendingPathComponent(fileName)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var index = 1
        while true {
            let nextName = ext.isEmpty ? "\(base)_\(index)" : "\(base)_\(index).\(ext)"
            let nextURL = libraryDirectory.appendingPathComponent(nextName)
            if !fm.fileExists(atPath: nextURL.path) {
                return nextURL
            }
            index += 1
        }
    }
}
