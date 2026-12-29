import Foundation

// MARK: - Store Models

struct StoreServer: Identifiable, Hashable, Codable {
    let name: String
    let site: String
    let etc: String?

    var id: String { site }

    var isOfficial: Bool {
        site.contains("watch-appstore.iot.mi.com")
    }

    var isM0tral: Bool {
        site.contains("miwatch.de")
    }

    var isGitHubRaw: Bool {
        site.contains("raw.githubusercontent.com")
    }
}

struct StoreWatchModel: Identifiable, Hashable, Codable {
    let prod: String
    let name: String
    let width: String?
    let height: String?
    let link: String?
    let category: String?
    let category2: String?
    let mainProd: String?

    var id: String { prod }
    var resolvedMainProd: String {
        if let mainProd, !mainProd.isEmpty { return mainProd }
        return prod
    }
}

struct StoreWatchFace: Identifiable, Equatable {
    let id: String
    let displayName: String
    let icon: String
    let aodIcon: String?
    let configFile: String?
    let configFileV2: String?
    let publishName: String
    let downloadCount: String
    let introduction: String
    let price: String
    let tabName: String

    var directDownloadURL: URL? {
        if let cf = configFile, !cf.isEmpty, let url = URL(string: cf) {
            return url
        }
        if let cf2 = configFileV2, !cf2.isEmpty, let url = URL(string: cf2) {
            return url
        }
        return nil
    }

    var badgeText: String? {
        if tabName == "quickApp" { return "앱" }
        if tabName == "patch" { return "패치" }
        return nil
    }
}

// MARK: - Store Service

@MainActor
final class WatchFaceStoreService: ObservableObject {
    @Published var servers: [StoreServer] = []
    @Published var watches: [StoreWatchModel] = []
    @Published var selectedServer: StoreServer?
    @Published var selectedWatch: StoreWatchModel?
    @Published var faces: [StoreWatchFace] = []

    @Published var isLoadingCatalog: Bool = false
    @Published var isLoadingFaces: Bool = false
    @Published var hasMore: Bool = false
    @Published var errorMessage: String?
    @Published var hideOfficialOnPrivateServer: Bool = true

    private var currentPage: Int = 1
    private let pageSize: Int = 100

    private let serverListURL = URL(string: "https://w-peach.duckdns.org/util/notion?url=https%3A%2F%2Fmaga32.notion.site%2Fd37cfbe7f2c94bd5ade8c6a8816ab913")!
    private let watchListURL = URL(string: "https://w-peach.duckdns.org/util/notion?url=https%3A%2F%2Fmaga32.notion.site%2Fd6818f3316f74127be7d5b53948651da")!

    var isSelectedServerM0tral: Bool {
        selectedServer?.isM0tral == true
    }

    func loadCatalogIfNeeded() async {
        guard servers.isEmpty || watches.isEmpty else { return }
        await loadCatalog()
    }

    func loadCatalog() async {
        isLoadingCatalog = true
        errorMessage = nil
        defer { isLoadingCatalog = false }

        do {
            async let serversTask = fetchJSONArray(from: serverListURL, as: [StoreServer].self)
            async let watchesTask = fetchJSONArray(from: watchListURL, as: [StoreWatchModel].self)

            let (rawServers, rawWatches) = try await (serversTask, watchesTask)
            let validServers = rawServers.filter { $0.site.lowercased().hasPrefix("http") }

            servers = validServers
            watches = rawWatches

            if selectedServer == nil || !validServers.contains(where: { $0.site == selectedServer?.site }) {
                selectedServer = validServers.first(where: { $0.isGitHubRaw }) ?? validServers.first
            }

            if selectedWatch == nil || !rawWatches.contains(where: { $0.prod == selectedWatch?.prod }) {
                selectedWatch = rawWatches.first(where: { $0.prod == "miwear.watch.p65gl" })
                    ?? rawWatches.first(where: { $0.name.contains("레드미워치6") })
                    ?? rawWatches.first
            }

            await search(reset: true)
        } catch {
            errorMessage = "스토어 목록을 불러오지 못했습니다: \(error.localizedDescription)"
        }
    }

    func switchToDefaultWorkingServer() async {
        if let githubServer = servers.first(where: { $0.isGitHubRaw }) {
            selectedServer = githubServer
            await search(reset: true)
        } else if let officialServer = servers.first(where: { $0.isOfficial }) {
            selectedServer = officialServer
            await search(reset: true)
        }
    }

    func search(reset: Bool) async {
        guard let server = selectedServer, let watch = selectedWatch else {
            return
        }

        if reset {
            currentPage = 1
            faces = []
            hasMore = false
        }

        isLoadingFaces = true
        errorMessage = nil
        defer { isLoadingFaces = false }

        do {
            let (rawData, statusCode) = try await requestFeed(server: server, watch: watch, page: currentPage)

            if server.isGitHubRaw && statusCode == 404 {
                hasMore = false
                if reset {
                    errorMessage = "선택한 기종(\(watch.name))에 등록된 워치페이스가 아직 없습니다."
                }
                return
            }

            guard (200...299).contains(statusCode) else {
                hasMore = false
                if server.isM0tral && statusCode == 403 {
                    errorMessage = "m0tral 사설서버 접근 거부 (HTTP 403) — 서버 측 차단 상태입니다. 다른 서버를 이용해 주세요."
                } else {
                    errorMessage = "\(server.name) 응답 오류 (HTTP \(statusCode))"
                }
                return
            }

            let parsed = parseFeedList(from: rawData, server: server)
            let filtered: [StoreWatchFace]
            if !server.isOfficial && hideOfficialOnPrivateServer {
                filtered = parsed.filter {
                    !$0.icon.contains("mi-img.com") && !$0.icon.contains("xiaomiwear.com")
                }
            } else {
                filtered = parsed
            }

            var existingIds = Set(faces.map(\.id))
            var appended: [StoreWatchFace] = []
            for item in filtered where !existingIds.contains(item.id) {
                existingIds.insert(item.id)
                appended.append(item)
            }

            if reset {
                faces = appended
            } else {
                faces.append(contentsOf: appended)
            }

            if server.isGitHubRaw {
                hasMore = false
            } else {
                hasMore = parsed.count >= pageSize
                if hasMore {
                    currentPage += 1
                }
            }

            if faces.isEmpty {
                errorMessage = "표시할 워치페이스가 없습니다."
            }
        } catch {
            hasMore = false
            errorMessage = "워치페이스 조회 실패: \(error.localizedDescription)"
        }
    }

    static func userAgent(for url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        if host == "miwatch.de" || host.hasSuffix(".miwatch.de") {
            return "Android-14-3.52.0i-Xiaomi-Redmi"
        }
        return "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)"
    }

    func downloadFileData(from url: URL) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent(for: url), forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        return try await URLSession.shared.data(for: request)
    }

    func resolveDownloadURL(for face: StoreWatchFace) async throws -> URL {
        guard let server = selectedServer, let watch = selectedWatch else {
            throw NSError(
                domain: "Store",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "서버 또는 기종이 선택되지 않았습니다."]
            )
        }

        if let direct = face.directDownloadURL {
            if server.site.contains("raw.githubusercontent.com/maga32/mi-facedown-files/main/") {
                let encodedMain = watch.resolvedMainProd.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? watch.resolvedMainProd
                let encodedId = face.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? face.id
                if let statURL = URL(string: "https://faceupload.w-peach.duckdns.org/downloads/\(encodedMain)/\(encodedId)") {
                    var req = URLRequest(url: statURL)
                    req.httpMethod = "POST"
                    Task.detached { _ = try? await URLSession.shared.data(for: req) }
                }
            }
            return direct
        }

        // m0tral paidwatchface endpoint fallback
        let encodedModel = watch.prod.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? watch.prod
        let encodedId = face.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? face.id
        let urlString = "\(server.site)paidwatchface/download?model=\(encodedModel)&id=\(encodedId)"
        guard let url = URL(string: urlString) else {
            throw NSError(
                domain: "Store",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "다운로드 URL 생성 실패"]
            )
        }

        var request = URLRequest(url: url)
        request.setValue(Self.userAgent(for: url), forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw NSError(
                domain: "Store",
                code: status,
                userInfo: [NSLocalizedDescriptionKey: "다운로드 링크 요청 실패 (HTTP \(status))"]
            )
        }

        let cleaned = sanitizeLooseJSON(data)
        guard let root = try? JSONSerialization.jsonObject(with: cleaned) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let info = result["download_info"] as? [String: Any] else {
            throw NSError(
                domain: "Store",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "다운로드 정보를 파싱하지 못했습니다."]
            )
        }

        let link = (info["config_file"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (info["config_file_v2"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        guard let finalLink = link, !finalLink.contains("buy"), let finalURL = URL(string: finalLink) else {
            throw NSError(
                domain: "Store",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "유료 상품이거나 다운로드가 불가능한 워치페이스입니다."]
            )
        }
        return finalURL
    }

    // MARK: - Private Networking & Parsing

    private func fetchJSONArray<T: Decodable>(from url: URL, as type: T.Type) async throws -> T {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var items = components?.queryItems ?? []
        items.append(URLQueryItem(name: "_t", value: String(Int(Date().timeIntervalSince1970))))
        components?.queryItems = items

        let requestURL = components?.url ?? url
        let (data, response) = try await URLSession.shared.data(from: requestURL)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw NSError(
                domain: "Store",
                code: status,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(status)"]
            )
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func requestFeed(server: StoreServer, watch: StoreWatchModel, page: Int) async throws -> (Data, Int) {
        var request: URLRequest

        if server.isOfficial {
            let encodedModel = watch.prod.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? watch.prod
            let urlString = "\(server.site)get_watchface_list?size=\(pageSize)&model=\(encodedModel)&page=\(page)"
            guard let url = URL(string: urlString) else {
                throw NSError(domain: "Store", code: -1, userInfo: [NSLocalizedDescriptionKey: "잘못된 공식 서버 URL"])
            }
            request = URLRequest(url: url)
            request.httpMethod = "GET"
        } else if server.isM0tral {
            guard let url = URL(string: "\(server.site)mall/watchface/index") else {
                throw NSError(domain: "Store", code: -1, userInfo: [NSLocalizedDescriptionKey: "잘못된 m0tral 서버 URL"])
            }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            let body = "model=\(formEncode(watch.prod))&page=\(page)&size=\(pageSize)"
            request.httpBody = Data(body.utf8)
        } else {
            let urlString = "\(server.site)\(watch.resolvedMainProd)/info.json?_t=\(Int(Date().timeIntervalSince1970))"
            guard let url = URL(string: urlString) else {
                throw NSError(domain: "Store", code: -1, userInfo: [NSLocalizedDescriptionKey: "잘못된 서버 URL"])
            }
            request = URLRequest(url: url)
            request.httpMethod = "GET"
        }

        if let reqURL = request.url {
            request.setValue(Self.userAgent(for: reqURL), forHTTPHeaderField: "User-Agent")
        }
        request.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    private func parseFeedList(from data: Data, server: StoreServer) -> [StoreWatchFace] {
        let cleaned = sanitizeLooseJSON(data)
        guard let root = try? JSONSerialization.jsonObject(with: cleaned) as? [String: Any] else {
            return []
        }

        let container: [String: Any]? = server.isOfficial
            ? (root["data"] as? [String: Any])
            : (root["result"] as? [String: Any])

        guard let rawList = container?["feed_watchface_list"] as? [[String: Any]] else {
            return []
        }

        return rawList.compactMap { item in
            let id = stringValue(item["id"]) ?? UUID().uuidString
            let displayName = stringValue(item["display_name"]) ?? "이름 없음"
            let icon = stringValue(item["icon"]) ?? ""
            let aodIcon = stringValue(item["aod_icon"])
            let configFile = stringValue(item["config_file"])
            let configFileV2 = stringValue(item["config_file_v2"])
            let publishName = stringValue(item["publish_name"]) ?? "unknown"
            let downloadCount = stringValue(item["download_count"]) ?? "0"
            let introduction = stringValue(item["introduction"]) ?? ""
            let price = stringValue(item["price"]) ?? ""
            let tabName = stringValue(item["tabName"]) ?? ""

            return StoreWatchFace(
                id: id,
                displayName: displayName,
                icon: icon,
                aodIcon: aodIcon,
                configFile: configFile,
                configFileV2: configFileV2,
                publishName: publishName,
                downloadCount: downloadCount,
                introduction: introduction,
                price: price,
                tabName: tabName
            )
        }
    }

    private func sanitizeLooseJSON(_ data: Data) -> Data {
        guard let text = String(data: data, encoding: .utf8) else { return data }
        let fixed = text
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: ":,", with: ":\"\",")
        return Data(fixed.utf8)
    }

    private func stringValue(_ any: Any?) -> String? {
        if let s = any as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if let n = any as? NSNumber {
            return n.stringValue
        }
        return nil
    }

    private func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
