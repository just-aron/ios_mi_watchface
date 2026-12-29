import CryptoKit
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

// MARK: - Xiaomi MiCloud RC4-drop1024 Signing Helpers

private enum MiCloudRC4 {
    static func generateNonce() -> String {
        var bytes = XiaomiCrypto.randomBytes(count: 8)
        let minutes = UInt32(Int64(Date().timeIntervalSince1970) / 60).bigEndian
        withUnsafeBytes(of: minutes) { bytes.append(contentsOf: $0) }
        return bytes.base64EncodedString()
    }

    static func signedNonce(ssecurity: String, nonce: String) -> String? {
        guard let ssecData = Data(base64Encoded: ssecurity),
              let nonceData = Data(base64Encoded: nonce) else {
            return nil
        }
        var combined = Data()
        combined.append(ssecData)
        combined.append(nonceData)
        let digest = SHA256.hash(data: combined)
        return Data(digest).base64EncodedString()
    }

    static func generateSignature(
        method: String,
        path: String,
        params: [String: String],
        signedNonce: String
    ) -> String {
        var parts: [String] = [method.uppercased(), path]
        for key in params.keys.sorted() {
            if let value = params[key] {
                parts.append("\(key)=\(value)")
            }
        }
        parts.append(signedNonce)
        let joined = parts.joined(separator: "&")
        let digest = Insecure.SHA1.hash(data: Data(joined.utf8))
        return Data(digest).base64EncodedString()
    }

    /// Stateful RC4 stream with 1024-byte keystream drop (matches Java Cipher.getInstance("RC4") in MiCloud.cloud).
    final class Stream {
        private var s: [UInt8]
        private var i: Int = 0
        private var j: Int = 0

        init(key: Data) {
            let keyBytes = [UInt8](key)
            var state = [UInt8](0...255)
            if !keyBytes.isEmpty {
                var jj = 0
                for ii in 0..<256 {
                    jj = (jj + Int(state[ii]) + Int(keyBytes[ii % keyBytes.count])) & 0xFF
                    state.swapAt(ii, jj)
                }
            }
            self.s = state
            // Drop first 1024 bytes of keystream once
            for _ in 0..<1024 {
                self.i = (self.i + 1) & 0xFF
                self.j = (self.j + Int(self.s[self.i])) & 0xFF
                self.s.swapAt(self.i, self.j)
            }
        }

        func process(_ input: Data) -> Data {
            let inputBytes = [UInt8](input)
            var output = [UInt8](repeating: 0, count: inputBytes.count)
            for idx in 0..<inputBytes.count {
                i = (i + 1) & 0xFF
                j = (j + Int(s[i])) & 0xFF
                s.swapAt(i, j)
                let k = s[(Int(s[i]) + Int(s[j])) & 0xFF]
                output[idx] = inputBytes[idx] ^ k
            }
            return Data(output)
        }
    }

    /// Standard RC4 with 1024-byte keystream drop (MiCloud ENCRYPT-RC4).
    static func rc4Drop1024(key: Data, input: Data) -> Data {
        Stream(key: key).process(input)
    }

    static func formEncodeValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func buildFormBody(_ orderedPairs: [(String, String)]) -> Data {
        let encoded = orderedPairs
            .map { "\(formEncodeValue($0.0))=\(formEncodeValue($0.1))" }
            .joined(separator: "&")
        return Data(encoded.utf8)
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

    private let sourceListPath = "/app/v1/source/get_source_list"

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
            if ssecurity.isEmpty && !passToken.isEmpty {
                await refreshSessionIfNeeded()
            }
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

        guard let loginURL = URL(string: "https://account.xiaomi.com/pass/serviceLogin?sid=miothealth&_json=true") else {
            return
        }

        let config = URLSessionConfiguration.ephemeral
        let cookieStorage = HTTPCookieStorage()
        config.httpCookieStorage = cookieStorage
        config.httpCookieAcceptPolicy = .always
        let ephemeralSession = URLSession(configuration: config)
        defer { ephemeralSession.finishTasksAndInvalidate() }

        var request = URLRequest(url: loginURL)
        request.setValue(
            "userId=\(current.userId); passToken=\(current.passToken); cUserId=\(current.cUserId)",
            forHTTPHeaderField: "Cookie"
        )
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, _) = try await ephemeralSession.data(for: request)
            guard let raw = String(data: data, encoding: .utf8) else { return }
            let cleaned = raw.replacingOccurrences(of: "&&&START&&&", with: "")
            guard let jsonData = cleaned.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                return
            }

            var updated = current
            if let ssec = obj["ssecurity"] as? String, !ssec.isEmpty {
                updated.ssecurity = ssec
            }
            if let pt = obj["passToken"] as? String, !pt.isEmpty {
                updated.passToken = pt
            }
            if let cid = obj["cUserId"] as? String, !cid.isEmpty {
                updated.cUserId = cid
            }

            if let location = obj["location"] as? String,
               let locURL = URL(string: location) {
                var locReq = URLRequest(url: locURL)
                locReq.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)", forHTTPHeaderField: "User-Agent")
                let (_, locResp) = try await ephemeralSession.data(for: locReq)

                var collectedCookies: [HTTPCookie] = cookieStorage.cookies ?? []
                if let httpResp = locResp as? HTTPURLResponse,
                   let fields = httpResp.allHeaderFields as? [String: String] {
                    collectedCookies.append(contentsOf: HTTPCookie.cookies(withResponseHeaderFields: fields, for: locURL))
                }
                if let tokenCookie = collectedCookies.first(where: { $0.name == "serviceToken" && !$0.value.isEmpty }) {
                    updated.serviceToken = tokenCookie.value
                }
                if let cUserCookie = collectedCookies.first(where: { $0.name == "cUserId" && !$0.value.isEmpty }) {
                    updated.cUserId = cUserCookie.value
                }
            }

            updated.savedAt = Date()
            session = updated
            MiCloudKeychain.save(updated)
            if !updated.ssecurity.isEmpty {
                statusMessage = "자동 로그인 갱신 완료 (ID: \(updated.userId))"
            } else {
                statusMessage = "세션 갱신됨 — ssecurity 미확인 (ID: \(updated.userId))"
            }
        } catch {
            statusMessage = "세션 자동 갱신 실패 — 기존 세션 유지"
        }
    }

    func fetchBoundDevices() async {
        guard var current = session else {
            statusMessage = "먼저 샤오미 계정에 로그인하세요."
            return
        }

        if current.ssecurity.isEmpty && !current.passToken.isEmpty {
            await refreshSessionIfNeeded()
            if let refreshed = session {
                current = refreshed
            }
        }

        guard !current.ssecurity.isEmpty else {
            statusMessage = "ssecurity 값이 없습니다. 로그아웃 후 다시 로그인해 주세요."
            return
        }

        isLoading = true
        defer { isLoading = false }
        statusMessage = "연동된 기기 목록 조회 중..."

        let host = region.healthHost
        let urlString = "https://\(host)\(sourceListPath)"
        guard let url = URL(string: urlString) else {
            statusMessage = "잘못된 서버 주소입니다."
            return
        }

        let nonce = MiCloudRC4.generateNonce()
        guard let sNonce = MiCloudRC4.signedNonce(ssecurity: current.ssecurity, nonce: nonce),
              let rc4Key = Data(base64Encoded: sNonce) else {
            statusMessage = "암호화 키(signedNonce) 생성 실패. 로그아웃 후 재로그인하세요."
            return
        }

        let plainDataJSON = "{\"page_size\":50,\"status\":1}"
        let rc4HashPlain = MiCloudRC4.generateSignature(
            method: "POST",
            path: sourceListPath,
            params: ["data": plainDataJSON],
            signedNonce: sNonce
        )

        let cipher = MiCloudRC4.Stream(key: rc4Key)
        let encryptedData = cipher.process(Data(plainDataJSON.utf8)).base64EncodedString()
        let encryptedRc4Hash = cipher.process(Data(rc4HashPlain.utf8)).base64EncodedString()

        let signature = MiCloudRC4.generateSignature(
            method: "POST",
            path: sourceListPath,
            params: [
                "data": encryptedData,
                "rc4_hash__": encryptedRc4Hash
            ],
            signedNonce: sNonce
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = MiCloudRC4.buildFormBody([
            ("rc4_hash__", encryptedRc4Hash),
            ("signature", signature),
            ("_nonce", nonce),
            ("data", encryptedData)
        ])
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("PROTOCAL-HTTP2", forHTTPHeaderField: "x-xiaomi-protocal-flag-cli")
        request.setValue("ENCRYPT-RC4", forHTTPHeaderField: "MIOT-ENCRYPT-ALGORITHM")
        request.setValue(
            "userId=\(current.userId); cUserId=\(current.cUserId); serviceToken=\(current.serviceToken); locale=ko_KR",
            forHTTPHeaderField: "Cookie"
        )
        request.setValue("MiFitness/3.63.0 (iPhone; iOS)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                statusMessage = "서버 응답 오류 (HTTP \(code)). 리전 변경 또는 재로그인을 시도하세요."
                return
            }

            let decodedData = decodeResponsePayload(data, rc4Key: rc4Key)
            let parsed = parseDevices(from: decodedData)
            devices = parsed
            if parsed.isEmpty {
                let preview = String(data: decodedData, encoding: .utf8)?.prefix(140) ?? ""
                if preview.contains("\"code\"") && !preview.contains("\"code\":0") && !preview.contains("\"code\": 0") {
                    statusMessage = "API 오류 응답: \(preview)"
                } else {
                    statusMessage = "연동 기기가 없습니다. 리전(\(region.rawValue.uppercased()))을 확인하세요."
                }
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

    private func decodeResponsePayload(_ data: Data, rc4Key: Data) -> Data {
        if let rawText = String(data: data, encoding: .utf8) {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
                return data
            }
            if let encryptedBytes = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters) {
                let decrypted = MiCloudRC4.rc4Drop1024(key: rc4Key, input: encryptedBytes)
                if let text = String(data: decrypted, encoding: .utf8),
                   text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                    return decrypted
                }
            }
        }
        return data
    }

    private func parseDevices(from data: Data) -> [MiCloudDevice] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var dicts: [[String: Any]] = []
        collectDeviceDicts(from: root, into: &dicts)

        var seen = Set<String>()
        var result: [MiCloudDevice] = []
        for dict in dicts {
            let expanded = expandDetailJSON(in: dict)
            let did = stringValue(expanded["did"]) ?? stringValue(expanded["mac"]) ?? UUID().uuidString
            if seen.contains(did) { continue }
            let model = stringValue(expanded["model"]) ?? ""
            let mac = stringValue(expanded["mac"]) ?? ""
            let name = stringValue(expanded["name"])
                ?? stringValue(expanded["device_name"])
                ?? stringValue(expanded["alias"])
                ?? model
            let key = findAuthKey(in: expanded)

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

    private func expandDetailJSON(in dict: [String: Any]) -> [String: Any] {
        var merged = dict
        for field in ["detail", "extra", "ext", "data"] {
            if let jsonString = dict[field] as? String,
               let jsonData = jsonString.data(using: .utf8),
               let nested = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
                for (k, v) in nested where merged[k] == nil {
                    merged[k] = v
                }
            }
        }
        return merged
    }

    private func collectDeviceDicts(from node: Any, into out: inout [[String: Any]]) {
        if let dict = node as? [String: Any] {
            if dict["model"] != nil || dict["encrypt_key"] != nil || dict["auth_key"] != nil || dict["did"] != nil || dict["detail"] != nil {
                out.append(dict)
            }
            for (_, value) in dict {
                collectDeviceDicts(from: value, into: &out)
            }
        } else if let jsonString = node as? String,
                  jsonString.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"),
                  let jsonData = jsonString.data(using: .utf8),
                  let nested = try? JSONSerialization.jsonObject(with: jsonData) {
            collectDeviceDicts(from: nested, into: &out)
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
            } else if let s = v as? String,
                      s.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"),
                      let d = s.data(using: .utf8),
                      let sub = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let nested = findAuthKey(in: sub) {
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
