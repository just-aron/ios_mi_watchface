import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct WatchFaceStoreView: View {
    @ObservedObject var library: WatchFaceLibrary
    @ObservedObject var ble: XiaomiBLEManager
    var onSelectAndGoToWatch: () -> Void

    @StateObject private var store = WatchFaceStoreService()

    enum StoreTab: String, CaseIterable {
        case store = "온라인 스토어"
        case local = "내 보관함"
    }

    @State private var activeTab: StoreTab = .store
    @State private var keyword: String = ""
    @State private var showWatchPicker: Bool = false
    @State private var selectedDetailFace: StoreWatchFace?
    @State private var toastMessage: String?
    @State private var isDownloading: Bool = false
    @State private var isImporterPresented: Bool = false

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var filteredFaces: [StoreWatchFace] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return store.faces }
        return store.faces.filter {
            $0.displayName.localizedCaseInsensitiveContains(trimmed)
                || $0.publishName.localizedCaseInsensitiveContains(trimmed)
                || $0.introduction.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("보기", selection: $activeTab) {
                    ForEach(StoreTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)

                if let toast = toastMessage {
                    HStack(spacing: 8) {
                        Image(systemName: isDownloading ? "arrow.down.circle.fill" : "checkmark.circle.fill")
                            .foregroundColor(isDownloading ? .cyan : .green)
                        Text(toast)
                            .font(.caption.weight(.semibold))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .liquidGlassCard(cornerRadius: 18, padding: 4)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if activeTab == .store {
                    onlineStoreSection
                } else {
                    localLibrarySection
                }
            }
            .background(LiquidGlassBackground())
            .navigationTitle("워치페이스 스토어")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if activeTab == .store {
                        Button {
                            Task {
                                if store.servers.isEmpty {
                                    await store.loadCatalog()
                                } else {
                                    await store.search(reset: true)
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    } else {
                        Button {
                            isImporterPresented = true
                        } label: {
                            Image(systemName: "plus")
                        }
                    }
                }
            }
            .task {
                await store.loadCatalogIfNeeded()
            }
            .sheet(isPresented: $isImporterPresented) {
                DocumentPickerSheet { url in
                    handlePickedURL(url)
                }
            }
            .sheet(isPresented: $showWatchPicker) {
                WatchModelPickerSheet(
                    watches: store.watches,
                    selected: store.selectedWatch
                ) { chosen in
                    store.selectedWatch = chosen
                    showWatchPicker = false
                    Task { await store.search(reset: true) }
                }
            }
            .sheet(item: $selectedDetailFace) { face in
                WatchFaceDetailSheet(
                    face: face,
                    category: store.selectedWatch?.category,
                    isDownloading: isDownloading,
                    onDownload: {
                        Task { await downloadFace(face) }
                    }
                )
            }
        }
    }

    // MARK: - Online Native Liquid Glass Store

    private var onlineStoreSection: some View {
        ScrollView {
            VStack(spacing: 14) {
                filterCard

                if store.isLoadingCatalog || (store.isLoadingFaces && store.faces.isEmpty) {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(store.isLoadingCatalog ? "서버 및 기종 목록 불러오는 중..." : "워치페이스 불러오는 중...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                    .liquidGlassCard(alignment: .center)
                } else if let error = store.errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundColor(.orange)
                        Text(error)
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundColor(.primary)

                        if store.isSelectedServerM0tral {
                            Button {
                                Task { await store.switchToDefaultWorkingServer() }
                            } label: {
                                Label("룽즈 개발자 서버로 전환", systemImage: "arrow.triangle.2.circlepath")
                                    .frame(maxWidth: .infinity)
                            }
                            .liquidGlassButton(prominent: true)
                        } else {
                            Button {
                                Task { await store.search(reset: true) }
                            } label: {
                                Label("다시 시도", systemImage: "arrow.clockwise")
                            }
                            .liquidGlassButton(prominent: false)
                        }
                    }
                    .padding(.vertical, 20)
                    .liquidGlassCard(alignment: .center)
                }

                if !filteredFaces.isEmpty {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(filteredFaces) { face in
                            StoreWatchFaceCard(
                                face: face,
                                category: store.selectedWatch?.category,
                                onTap: { selectedDetailFace = face }
                            )
                        }
                    }
                } else if !store.isLoadingFaces && !store.isLoadingCatalog && store.errorMessage == nil && !keyword.isEmpty {
                    Text("'\(keyword)' 검색 결과가 없습니다.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        .liquidGlassCard(alignment: .center)
                }

                if store.hasMore {
                    Button {
                        Task { await store.search(reset: false) }
                    } label: {
                        HStack {
                            if store.isLoadingFaces {
                                ProgressView().scaleEffect(0.8)
                            }
                            Text(store.isLoadingFaces ? "불러오는 중..." : "더보기")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .liquidGlassButton(prominent: false)
                    .disabled(store.isLoadingFaces)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    private var filterCard: some View {
        VStack(spacing: 10) {
            HStack {
                Image(systemName: "server.rack")
                    .foregroundColor(.cyan)
                Menu {
                    ForEach(store.servers) { server in
                        Button {
                            store.selectedServer = server
                            Task { await store.search(reset: true) }
                        } label: {
                            if store.selectedServer?.id == server.id {
                                Label(server.name, systemImage: "checkmark")
                            } else {
                                Text(server.name)
                            }
                        }
                    }
                } label: {
                    HStack {
                        Text(store.selectedServer?.name ?? "서버 선택")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            Button {
                showWatchPicker = true
            } label: {
                HStack {
                    Image(systemName: "applewatch")
                        .foregroundColor(.indigo)
                    Text(store.selectedWatch?.name ?? "기종 선택")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("이름 또는 제작자 검색", text: $keyword)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                if !keyword.isEmpty {
                    Button {
                        keyword = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            HStack {
                Text("\(filteredFaces.count)개 표시됨")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                if !(store.selectedServer?.isOfficial ?? true) {
                    Toggle("공식 제외", isOn: $store.hideOfficialOnPrivateServer)
                        .font(.caption)
                        .fixedSize()
                        .onChange(of: store.hideOfficialOnPrivateServer) { _ in
                            Task { await store.search(reset: true) }
                        }
                }
            }
        }
        .liquidGlassCard(cornerRadius: 24, padding: 14)
    }

    // MARK: - Local Library

    private var localLibrarySection: some View {
        ScrollView {
            VStack(spacing: 12) {
                Button {
                    isImporterPresented = true
                } label: {
                    Label("파일 앱에서 가져오기 (.bin / .face / .rpk)", systemImage: "doc.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .liquidGlassButton(prominent: true)

                if library.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "tray")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text("저장된 워치페이스가 없습니다.")
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.center)
                        Text("온라인 스토어에서 다운로드하거나 파일 앱에서 가져오세요.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .liquidGlassCard(alignment: .center)
                } else {
                    ForEach(library.items) { file in
                        let isSelected = library.selectedFile == file
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 12) {
                                LocalWatchFaceThumbnail(previewURL: file.previewImageURL)
                                    .frame(width: 64, height: 78)

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(file.fileName)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(2)
                                        Spacer(minLength: 4)
                                        if isSelected {
                                            GlassStatusPill(text: "선택됨", color: .cyan)
                                        }
                                    }
                                    Text("크기: \(file.formattedSize) · CRC32: \(file.crc32Hex)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Text("MD5: \(file.md5Hex)")
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }

                            HStack(spacing: 10) {
                                Button {
                                    library.selectedFile = file
                                    ble.log("보관함 워치페이스 선택: \(file.fileName)")
                                    onSelectAndGoToWatch()
                                } label: {
                                    Text("선택 후 전송 탭 이동")
                                        .font(.caption.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .liquidGlassButton(prominent: !isSelected)

                                Button(role: .destructive) {
                                    library.delete(file)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .liquidGlassButton(prominent: false)
                            }
                        }
                        .liquidGlassCard()
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Download & Import

    private func downloadFace(_ face: StoreWatchFace) async {
        isDownloading = true
        showToast("다운로드 준비 중: \(face.displayName)")
        ble.log("스토어 다운로드 요청: \(face.displayName) (id=\(face.id))")

        do {
            let downloadURL = try await store.resolveDownloadURL(for: face)
            let (data, response) = try await store.downloadFileData(from: downloadURL)
            var previewData: Data?
            if let iconURL = URL(string: face.icon),
               let (imgData, imgResp) = try? await store.downloadFileData(from: iconURL),
               let status = (imgResp as? HTTPURLResponse)?.statusCode,
               (200...299).contains(status),
               !imgData.isEmpty {
                previewData = imgData
            }
            let ext = downloadURL.pathExtension.isEmpty ? "bin" : downloadURL.pathExtension
            let suggestedName = response.suggestedFilename
                ?? "\(face.displayName).\(ext)"
            let saved = try library.saveDownloadedData(
                data,
                suggestedFileName: suggestedName,
                previewImageData: previewData
            )

            isDownloading = false
            selectedDetailFace = nil
            showToast("저장 완료: \(saved.fileName)")
            ble.log("스토어 다운로드 완료: \(saved.fileName) (\(saved.sizeBytes)B, MD5=\(saved.md5Hex))")
        } catch {
            isDownloading = false
            showToast("다운로드 실패: \(error.localizedDescription)")
            ble.log("스토어 다운로드 실패: \(error.localizedDescription)")
        }
    }

    private func handlePickedURL(_ url: URL) {
        do {
            let file = try library.importFile(from: url)
            showToast("가져오기 완료: \(file.fileName)")
            ble.log("파일 가져오기 완료: \(file.fileName) (\(file.sizeBytes)B)")
        } catch {
            showToast("가져오기 실패: \(error.localizedDescription)")
        }
    }

    private func showToast(_ text: String) {
        withAnimation {
            toastMessage = text
        }
        if !isDownloading {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                if !isDownloading && toastMessage == text {
                    withAnimation {
                        toastMessage = nil
                    }
                }
            }
        }
    }
}

// MARK: - Local Library WatchFace Thumbnail

struct LocalWatchFaceThumbnail: View {
    let previewURL: URL?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Group {
            if let previewURL,
               let uiImage = UIImage(contentsOfFile: previewURL.path) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .clipShape(shape)
            } else {
                shape
                    .fill(Color.primary.opacity(0.08))
                    .overlay(
                        Image(systemName: "applewatch")
                            .font(.title3)
                            .foregroundColor(.secondary)
                    )
            }
        }
    }
}

// MARK: - WatchFace Grid Card

private struct StoreWatchFaceCard: View {
    let face: StoreWatchFace
    let category: String?
    let onTap: () -> Void

    @State private var showAOD: Bool = false

    private var previewURL: URL? {
        if showAOD, let aod = face.aodIcon, let url = URL(string: aod) {
            return url
        }
        return URL(string: face.icon)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                AsyncImage(url: previewURL) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                            .clipShape(previewShape)
                    case .failure:
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                            .overlay(
                                Image(systemName: "photo")
                                    .foregroundColor(.secondary)
                            )
                            .aspectRatio(0.85, contentMode: .fit)
                    default:
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                            .overlay(ProgressView())
                            .aspectRatio(0.85, contentMode: .fit)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 150)

                if face.aodIcon != nil {
                    Button {
                        showAOD.toggle()
                    } label: {
                        Text(showAOD ? "AOD" : "일반")
                            .font(.caption2.bold())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(4)
                }
            }

            HStack(spacing: 4) {
                Text(face.displayName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                if let badge = face.badgeText {
                    Text(badge)
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.2), in: Capsule())
                        .foregroundColor(.cyan)
                }
            }

            HStack {
                Text(face.publishName)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
                HStack(spacing: 2) {
                    Image(systemName: "arrow.down.circle")
                    Text(face.downloadCount)
                }
                .font(.caption2)
                .foregroundColor(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .liquidGlassCard(cornerRadius: 22, padding: 10)
    }

    private var previewShape: AnyShape {
        if category == "미밴드" {
            return AnyShape(Capsule())
        } else if category == "샤오미워치" {
            return AnyShape(Circle())
        } else {
            return AnyShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }
}

// MARK: - WatchFace Detail Sheet

private struct WatchFaceDetailSheet: View {
    let face: StoreWatchFace
    let category: String?
    let isDownloading: Bool
    let onDownload: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showAOD: Bool = false

    private var previewURL: URL? {
        if showAOD, let aod = face.aodIcon, let url = URL(string: aod) {
            return url
        }
        return URL(string: face.icon)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    AsyncImage(url: previewURL) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .scaledToFit()
                                .frame(maxHeight: 210)
                                .clipShape(previewShape)
                        case .failure:
                            Image(systemName: "photo")
                                .font(.largeTitle)
                                .foregroundColor(.secondary)
                                .frame(height: 160)
                        default:
                            ProgressView()
                                .frame(height: 160)
                        }
                    }

                    if face.aodIcon != nil {
                        Picker("미리보기", selection: $showAOD) {
                            Text("일반 화면").tag(false)
                            Text("AOD 화면").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 220)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text(face.displayName)
                            .font(.title3.weight(.bold))
                        HStack(spacing: 12) {
                            Label(face.publishName, systemImage: "person")
                            Label(face.downloadCount, systemImage: "arrow.down.circle")
                            if !face.price.isEmpty {
                                Label(face.price, systemImage: "tag")
                            }
                        }
                        .font(.caption)
                        .foregroundColor(.secondary)

                        if !face.introduction.isEmpty {
                            Divider()
                            Text(face.introduction)
                                .font(.footnote)
                                .foregroundColor(.primary)
                        }
                    }
                    .liquidGlassCard()
                }
                .padding(.horizontal)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .safeAreaInset(edge: .bottom) {
                Button(action: onDownload) {
                    HStack {
                        if isDownloading {
                            ProgressView().scaleEffect(0.85)
                        } else {
                            Image(systemName: "arrow.down.circle.fill")
                        }
                        Text(isDownloading ? "다운로드 중..." : "다운로드 및 보관함 저장")
                    }
                    .frame(maxWidth: .infinity)
                }
                .liquidGlassButton(prominent: true)
                .disabled(isDownloading)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .background(LiquidGlassBackground())
            .navigationTitle("워치페이스 상세")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
            }
        }
        .presentationDetents([.fraction(0.68), .large])
        .presentationDragIndicator(.visible)
    }

    private var previewShape: AnyShape {
        if category == "미밴드" {
            return AnyShape(Capsule())
        } else if category == "샤오미워치" {
            return AnyShape(Circle())
        } else {
            return AnyShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
    }
}

// MARK: - Native UIDocumentPicker Sheet

private struct DocumentPickerSheet: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var types: [UTType] = [.item, .data, .content, .archive, .zip]
        for ext in ["bin", "face", "rpk", "mwz", "zip"] {
            if let ut = UTType(filenameExtension: ext), !types.contains(ut) {
                types.append(ut)
            }
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void

        init(onPick: @escaping (URL) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let first = urls.first {
                onPick(first)
            }
        }
    }
}

// MARK: - Searchable Watch Model Picker Sheet

private struct WatchModelPickerSheet: View {
    let watches: [StoreWatchModel]
    let selected: StoreWatchModel?
    let onSelect: (StoreWatchModel) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""

    private var filtered: [StoreWatchModel] {
        let t = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return watches }
        return watches.filter {
            $0.name.localizedCaseInsensitiveContains(t)
                || $0.prod.localizedCaseInsensitiveContains(t)
                || ($0.category?.localizedCaseInsensitiveContains(t) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            List(filtered) { watch in
                Button {
                    onSelect(watch)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(watch.name)
                                .font(.body)
                                .foregroundColor(.primary)
                            Text(watch.prod)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if selected?.id == watch.id {
                            Image(systemName: "checkmark")
                                .foregroundColor(.cyan)
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "기종 이름 또는 모델명 검색")
            .navigationTitle("기종 선택")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
            }
        }
    }
}
