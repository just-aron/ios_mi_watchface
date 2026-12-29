import Foundation
import Security
import SwiftUI
import WebKit

// MARK: - Region & Models

enum MiCloudRegion: String, CaseIterable, Identifiable, Codable {
    case sg = "sg"
    case cn = "cn"
    case de = "de"
    case us = "us"
    case ru = "ru"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .sg: return "한국 / 글로벌 (SG)"
        case .cn: return "중국 본토 (CN)"
        case .de: return "유럽 (DE)"
        case .us: return "미국 (US)"
        case .ru: return "러시아 (RU)"
        }
    }

    var healthHost: String {
        switch self {
        case .cn: return "hlth.io.mi.com"
        case .sg: return "sg.hlth.io.mi.com"
        case .de: return "de.hlth.io.mi.com"
        case .us: return "us.hlth.io.mi.com"
        case .ru: return "ru.hlth.io.mi.com"
        }
    }
}

struct MiCloudSession: Codable {
    var userId: String
    var cUserId: String
    var serviceToken: String
    var ssecurity: String
    var passToken: String
    var region: MiCloudRegion
    var savedAt: Date
}

struct MiCloudDevice: Identifiable, Equatable {
    let id: String
    let name: String
    let model: String
    let mac: String
    let authKey: String?
}

// MARK: - Keychain Helper

private enum MiCloudKeychain {
    private static let service = "com.custom.redmifaceuploader.micloud"
    private static let account = "session"

    static func save(_ session: MiCloudSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(insert as CFDictionary, nil)
    }

    static func load() -> MiCloudSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(MiCloudSession.self, from: data)
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - MiCloud Service

@MainActor
final class MiCloudService: ObservableObject {
    @Published var session: MiCloudSession?
    @Published var region: MiCloudRegion = .sg
    @Published var devices: [MiCloudDevice] = []
    @Published var isLoading: Bool = false
    @Published var statusMessage: String = "로그인이 필요합니다."
    @Published var isLoginSheetPresented: Bool = false

    var isLoggedIn: Bool {
        session != nil && !(session?.serviceToken.isEmpty ?? true)
    }

    init() {
        if let saved = MiCloudKeychain.load() {
            session = saved
            region = saved.region
            statusMessage = "저장된 세션 복원됨 (ID: \(saved.userId))"
        }
    }

    func autoLoginOnLaunch() async {
        guard let saved = session else { return }
        if !saved.passToken.isEmpty && !saved.userId.isEmpty {
            await refreshSessionIfNeeded()
        }
        if isLoggedIn && devices.isEmpty {
            await fetchBoundDevices()
        }
    }

    func saveSessionFromWebLogin(
        userId: String,
        cUserId: String,
        serviceToken: String,
        ssecurity: String,
        passToken: String
    ) {
        let newSession = MiCloudSession(
            userId: userId,
            cUserId: cUserId,
            serviceToken: serviceToken,
            ssecurity: ssecurity,
            passToken: passToken,
            region: region,
            savedAt: Date()
        )
        session = newSession
        MiCloudKeychain.save(newSession)
        statusMessage = "로그인 완료 (ID: \(userId))"
        isLoginSheetPresented = false

        Task {
            await fetchBoundDevices()
        }
    }

    func updateRegion(_ newRegion: MiCloudRegion) {
        region = newRegion
        if var current = session {
            current.region = newRegion
            session = current
            MiCloudKeychain.save(current)
        }
    }

    func refreshSessionIfNeeded() async {
        guard let current = session, !current.passToken.isEmpty, !current.userId.isEmpty else {
            return
        }
        isLoading = true
        defer { isLoading = false }

        guard let url = URL(string: "https://account.xiaomi.com/pass/serviceLogin?sid=miothealth&_json=true") else {
            return
        }
        var request = URLRequest(url: url)
        request.setValue(
            "userId=\(current.userId); passToken=\(current.passToken); cUserId=\(current.cUserId)",
            forHTTPHeaderField: "Cookie"
        )
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let raw = String(data: data, encoding: .utf8) else { return }
            let cleaned = raw.replacingOccurrences(of: "&&&START&&&", with: "")
            guard let jsonData = cleaned.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                return
            }

            if let location = obj["location"] as? String,
               let locURL = URL(string: location) {
                let (_, locResp) = try await URLSession.shared.data(from: locURL)
                if let httpResp = locResp as? HTTPURLResponse,
                   let fields = httpResp.allHeaderFields as? [String: String] {
                    let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: locURL)
                    if let tokenCookie = cookies.first(where: { $0.name == "serviceToken" }) {
                        var updated = current
                        updated.serviceToken = tokenCookie.value
                        if let ssec = obj["ssecurity"] as? String, !ssec.isEmpty {
                            updated.ssecurity = ssec
                        }
                        if let pt = obj["passToken"] as? String, !pt.isEmpty {
                            updated.passToken = pt
                        }
                        updated.savedAt = Date()
                        session = updated
                        MiCloudKeychain.save(updated)
                        statusMessage = "자동 로그인 갱신 완료 (ID: \(updated.userId))"
                        return
                    }
                }
            }
            statusMessage = "저장된 세션 사용 중 (ID: \(current.userId))"
        } catch {
            statusMessage = "세션 자동 갱신 실패 — 기존 세션 유지"
        }
    }

    func fetchBoundDevices() async {
        guard let current = session else {
            statusMessage = "먼저 샤오미 계정에 로그인하세요."
            return
        }

        isLoading = true
        defer { isLoading = false }
        statusMessage = "연동된 기기 목록 조회 중..."

        let host = region.healthHost
        let urlString = "https://\(host)/app/v1/home/get_bind_devices?locale=ko_KR"
        guard let url = URL(string: urlString) else {
            statusMessage = "잘못된 서버 주소입니다."
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(
            "userId=\(current.userId); cUserId=\(current.cUserId); serviceToken=\(current.serviceToken); locale=ko_KR",
            forHTTPHeaderField: "Cookie"
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MiFitness/3.63.0 (iPhone; iOS)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                statusMessage = "서버 응답 오류 (HTTP \(code)). 리전 변경 또는 재로그인을 시도하세요."
                return
            }

            let parsed = parseDevices(from: data)
            devices = parsed
            if parsed.isEmpty {
                statusMessage = "연동 기기가 없거나 응답 형식이 다릅니다. 리전을 확인하세요."
            } else {
                let withKey = parsed.filter { !($0.authKey?.isEmpty ?? true) }.count
                statusMessage = "기기 \(parsed.count)개 발견 (AuthKey 포함: \(withKey)개)"
            }
        } catch {
            statusMessage = "기기 조회 실패: \(error.localizedDescription)"
        }
    }

    func logout() {
        session = nil
        devices = []
        MiCloudKeychain.delete()
        let dataStore = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        dataStore.fetchDataRecords(ofTypes: types) { records in
            dataStore.removeData(ofTypes: types, for: records) {}
        }
        statusMessage = "로그아웃되었습니다."
    }

    private func parseDevices(from data: Data) -> [MiCloudDevice] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var dicts: [[String: Any]] = []
        collectDeviceDicts(from: root, into: &dicts)

        var seen = Set<String>()
        var result: [MiCloudDevice] = []
        for dict in dicts {
            let did = stringValue(dict["did"]) ?? stringValue(dict["mac"]) ?? UUID().uuidString
            if seen.contains(did) { continue }
            let model = stringValue(dict["model"]) ?? ""
            let mac = stringValue(dict["mac"]) ?? ""
            let name = stringValue(dict["name"]) ?? stringValue(dict["device_name"]) ?? model
            let key = findAuthKey(in: dict)

            guard !model.isEmpty || !mac.isEmpty || key != nil else { continue }
            seen.insert(did)
            result.append(MiCloudDevice(
                id: did,
                name: name.isEmpty ? "Xiaomi Wearable" : name,
                model: model,
                mac: mac,
                authKey: key
            ))
        }
        return result
    }

    private func collectDeviceDicts(from node: Any, into out: inout [[String: Any]]) {
        if let dict = node as? [String: Any] {
            if dict["model"] != nil || dict["encrypt_key"] != nil || dict["auth_key"] != nil || dict["did"] != nil {
                out.append(dict)
            }
            for (_, value) in dict {
                collectDeviceDicts(from: value, into: &out)
            }
        } else if let array = node as? [Any] {
            for item in array {
                collectDeviceDicts(from: item, into: &out)
            }
        }
    }

    private func findAuthKey(in dict: [String: Any]) -> String? {
        let candidateKeys = ["encrypt_key", "auth_key", "authKey", "encryptKey", "token", "key"]
        for k in candidateKeys {
            if let s = stringValue(dict[k]),
               let parsed = XiaomiCrypto.parseHex(s),
               parsed.count == 16 {
                return XiaomiCrypto.hexString(parsed)
            }
        }
        for (_, v) in dict {
            if let sub = v as? [String: Any], let nested = findAuthKey(in: sub) {
                return nested
            }
        }
        return nil
    }

    private func stringValue(_ any: Any?) -> String? {
        if let s = any as? String, !s.isEmpty { return s }
        if let n = any as? NSNumber { return n.stringValue }
        return nil
    }
}

// MARK: - Official Xiaomi Web Login Sheet

struct MiCloudWebLoginView: UIViewRepresentable {
    let onSessionCaptured: (_ userId: String, _ cUserId: String, _ serviceToken: String, _ ssecurity: String, _ passToken: String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSessionCaptured: onSessionCaptured)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator

        if let url = URL(string: "https://account.xiaomi.com/pass/serviceLogin?sid=miothealth") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onSessionCaptured: (String, String, String, String, String) -> Void
        private var didCapture = false

        init(onSessionCaptured: @escaping (String, String, String, String, String) -> Void) {
            self.onSessionCaptured = onSessionCaptured
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            inspectCookies(webView: webView)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            inspectCookies(webView: webView)
            decisionHandler(.allow)
        }

        private func inspectCookies(webView: WKWebView) {
            guard !didCapture else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.didCapture else { return }
                var map: [String: String] = [:]
                for cookie in cookies where cookie.domain.contains("mi.com") || cookie.domain.contains("xiaomi.com") {
                    if !cookie.value.isEmpty {
                        map[cookie.name] = cookie.value
                    }
                }
                if let serviceToken = map["serviceToken"],
                   let userId = map["userId"],
                   !serviceToken.isEmpty,
                   !userId.isEmpty {
                    self.didCapture = true
                    let cUserId = map["cUserId"] ?? ""
                    let ssecurity = map["ssecurity"] ?? ""
                    let passToken = map["passToken"] ?? ""
                    DispatchQueue.main.async {
                        self.onSessionCaptured(userId, cUserId, serviceToken, ssecurity, passToken)
                    }
                }
            }
        }
    }
}
