import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct WatchFaceStoreView: View {
    @ObservedObject var library: WatchFaceLibrary
    @ObservedObject var ble: XiaomiBLEManager
    var onSelectAndGoToWatch: () -> Void

    enum StoreTab: String, CaseIterable {
        case store = "온라인 스토어"
        case local = "내 보관함"
    }

    @State private var activeTab: StoreTab = .store
    @State private var storeURLString: String = "https://mi-facedown.pages.dev"
    @State private var currentURL: URL = URL(string: "https://mi-facedown.pages.dev")!
    @State private var reloadToken: Int = 0
    @State private var toastMessage: String?
    @State private var isDownloading: Bool = false
    @State private var isImporterPresented: Bool = false
    @State private var showURLSheet: Bool = false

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
                            .foregroundColor(isDownloading ? .blue : .green)
                        Text(toast)
                            .font(.caption.weight(.semibold))
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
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
                    HStack(spacing: 10) {
                        if activeTab == .store {
                            Button {
                                showURLSheet = true
                            } label: {
                                Image(systemName: "link")
                            }
                            Button {
                                reloadToken += 1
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
            }
            .fileImporter(
                isPresented: $isImporterPresented,
                allowedContentTypes: [.item, .data],
                allowsMultipleSelection: false
            ) { result in
                handleImport(result)
            }
            .sheet(isPresented: $showURLSheet) {
                NavigationStack {
                    VStack(spacing: 16) {
                        TextField("스토어 URL 입력", text: $storeURLString)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .keyboardType(.URL)
                            .padding(12)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                        Button("이동") {
                            if let url = normalizeURL(storeURLString) {
                                currentURL = url
                                reloadToken += 1
                            }
                            showURLSheet = false
                        }
                        .frame(maxWidth: .infinity)
                        .liquidGlassButton(prominent: true)

                        Spacer()
                    }
                    .padding()
                    .navigationTitle("스토어 주소 변경")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("닫기") { showURLSheet = false }
                        }
                    }
                }
                .presentationDetents([.height(220)])
            }
        }
    }

    private var onlineStoreSection: some View {
        StoreWebView(
            url: currentURL,
            reloadToken: reloadToken,
            onDownloadIntercepted: { downloadURL in
                Task {
                    await downloadWatchFace(from: downloadURL)
                }
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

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
                        Text("온라인 스토어에서 다운로드하거나 파일 앱에서 가져오세요.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 24)
                    .liquidGlassCard()
                } else {
                    ForEach(library.items) { file in
                        let isSelected = library.selectedFile == file
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(file.fileName)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Spacer()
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

    private func downloadWatchFace(from url: URL) async {
        isDownloading = true
        showToast("다운로드 중: \(url.lastPathComponent)")
        ble.log("스토어 다운로드 시작: \(url.absoluteString)")

        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            let suggestedName = response.suggestedFilename ?? (url.lastPathComponent.isEmpty ? "watchface.bin" : url.lastPathComponent)
            let saved = try library.saveDownloadedData(data, suggestedFileName: suggestedName)
            isDownloading = false
            showToast("저장 완료: \(saved.fileName) (워치 탭에서 전송 가능)")
            ble.log("스토어 다운로드 완료: \(saved.fileName) (\(saved.sizeBytes)B, MD5=\(saved.md5Hex))")
        } catch {
            isDownloading = false
            showToast("다운로드 실패: \(error.localizedDescription)")
            ble.log("스토어 다운로드 실패: \(error.localizedDescription)")
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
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

    private func normalizeURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        return URL(string: "https://" + trimmed)
    }
}

// MARK: - Embedded Store WebView

private struct StoreWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: Int
    let onDownloadIntercepted: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDownloadIntercepted: onDownloadIntercepted)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        context.coordinator.lastReloadToken = reloadToken
        context.coordinator.lastURL = url
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastURL != url || context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastURL = url
            context.coordinator.lastReloadToken = reloadToken
            webView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onDownloadIntercepted: (URL) -> Void
        var lastURL: URL?
        var lastReloadToken: Int = 0

        private let downloadExtensions: Set<String> = ["bin", "face", "rpk", "zip"]

        init(onDownloadIntercepted: @escaping (URL) -> Void) {
            self.onDownloadIntercepted = onDownloadIntercepted
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }

            // Intercept MiFaceDown local download bridge: https://mifacedown.local/?url=<encoded>
            if url.host == "mifacedown.local" {
                if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                   let rawTarget = comps.queryItems?.first(where: { $0.name == "url" })?.value,
                   let targetURL = URL(string: rawTarget) {
                    onDownloadIntercepted(targetURL)
                }
                decisionHandler(.cancel)
                return
            }

            if downloadExtensions.contains(url.pathExtension.lowercased()) {
                onDownloadIntercepted(url)
                decisionHandler(.cancel)
                return
            }

            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            if let http = navigationResponse.response as? HTTPURLResponse,
               let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
               disposition.lowercased().contains("attachment"),
               let url = http.url {
                onDownloadIntercepted(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}
