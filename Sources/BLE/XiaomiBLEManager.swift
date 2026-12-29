import CoreBluetooth
import Foundation
import UIKit

struct DiscoveredBLEDevice: Identifiable, Equatable {
    let id: UUID
    let peripheral: CBPeripheral
    let name: String
    var rssi: Int
    var hasXiaomiService: Bool

    static func == (lhs: DiscoveredBLEDevice, rhs: DiscoveredBLEDevice) -> Bool {
        lhs.id == rhs.id && lhs.rssi == rhs.rssi && lhs.name == rhs.name && lhs.hasXiaomiService == rhs.hasXiaomiService
    }
}

enum BLEConnectionState: String {
    case idle = "대기 중"
    case scanning = "검색 중"
    case connecting = "연결 중"
    case discovering = "서비스 탐색 중"
    case connected = "연결됨"
    case authenticating = "인증 중"
    case authenticated = "인증 완료"
    case uploading = "전송 중"
    case error = "오류"
}

@MainActor
final class XiaomiBLEManager: NSObject, ObservableObject {
    // Xiaomi BLE V2 (Redmi Watch 6): S=FE95, 0050 [R], 005E [WnR,N] (RX), 005F [WnR,N] (TX)
    nonisolated static let serviceFE95 = CBUUID(string: "FE95")
    nonisolated static let charV2Info = CBUUID(string: "0050")
    nonisolated static let charV2Notify = CBUUID(string: "005E")
    nonisolated static let charV2Write = CBUUID(string: "005F")
    // Older BLE V1 compatibility
    nonisolated static let charNotify = CBUUID(string: "0051")
    nonisolated static let charWrite = CBUUID(string: "0052")
    nonisolated static let charMassWrite = CBUUID(string: "0053")

    @Published var bluetoothStateText: String = "초기화 중"
    @Published var connectionState: BLEConnectionState = .idle
    @Published var isScanning: Bool = false
    @Published var discoveredDevices: [DiscoveredBLEDevice] = []
    @Published var connectedDeviceName: String?
    @Published var connectedDeviceID: UUID?
    @Published var discoveredGATT: [String] = []
    @Published var uploadProgress: Double = 0
    @Published var installCompletedMessage: String?
    @Published var uploadSuccessCount: Int = 0
    @Published var installedWatchFaces: [InstalledWatchFace] = []
    @Published var isLoadingWatchFaces: Bool = false
    @Published var isAuthenticated: Bool = false
    @Published var isBusy: Bool = false
    @Published var logs: [String] = []

    var hasActiveConnection: Bool {
        activePeripheral != nil || connectedDeviceName != nil
    }

    private var centralManager: CBCentralManager!
    private var activePeripheral: CBPeripheral?
    private var notifyCharacteristic: CBCharacteristic?
    private var writeCharacteristic: CBCharacteristic?
    private var pendingServicesCount: Int = 0

    // BLE V2 frame transport state
    private var rxBuffer: [UInt8] = []
    private var txSeq: UInt8 = 0
    private var sentFrames: [UInt8: Data] = [:]
    private var sessionKeys: XiaomiSessionKeys?
    private var sessionConfigured: Bool = false
    private var isUploadingCanceled: Bool = false
    private var uploadTask: Task<Void, Never>?

    // Async waiters
    private var sessionConfigContinuation: CheckedContinuation<Void, Error>?
    private var sessionConfigToken: UUID?
    private var commandContinuation: CheckedContinuation<PBMessage, Error>?
    private var commandWaiterToken: UUID?
    private var expectedCommandFilter: (type: UInt64, subtype: UInt64)?
    private var pendingUploadSeqs: [UInt8] = []
    private var ackedUploadSlices: Int = 0
    private var nackResendSeqs: [UInt8] = []
    private var ackWaiter: CheckedContinuation<Void, Error>?
    private var ackWaiterToken: UUID?
    private var ackTimeoutTask: Task<Void, Never>?
    private var writeReadyContinuation: CheckedContinuation<Void, Error>?
    private var writeReadyToken: UUID?
    private var writeReadyTimeoutTask: Task<Void, Never>?
    private var installResultContinuation: CheckedContinuation<UInt64, Error>?
    private var installResultToken: UUID?
    private var receivedInstallCode: UInt64?
    private var currentInstallWatchFaceID: String?

    private var currentWindow: Int = 6
    private let maxUploadWindow: Int = 8
    private var cleanAcksSinceGrow: Int = 0
    private let maxLogEntries = 300
    private let logFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: .main)
        log("BLE 매니저 초기화 완료")
    }

    // MARK: - Logging

    func log(_ message: String) {
        let line = "[\(logFormatter.string(from: Date()))] \(message)"
        logs.append(line)
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
    }

    func clearLogs() {
        logs.removeAll()
        log("로그 초기화")
    }

    func exportLogText() -> String {
        var header = "Mi Face Uploader BLE Log\n"
        header += "상태: \(connectionState.rawValue)\n"
        header += "블루투스: \(bluetoothStateText)\n"
        if !discoveredGATT.isEmpty {
            header += "\n--- GATT ---\n" + discoveredGATT.joined(separator: "\n") + "\n"
        }
        header += "\n--- LOG ---\n"
        return header + logs.joined(separator: "\n")
    }

    // MARK: - Scan & Retrieve Connected

    func startScan(filterXiaomiOnly: Bool) {
        guard centralManager.state == .poweredOn else {
            log("블루투스가 켜져 있지 않습니다: \(bluetoothStateText)")
            return
        }
        stopScan()
        discoveredDevices.removeAll()
        isScanning = true
        connectionState = .scanning

        let services: [CBUUID]? = filterXiaomiOnly ? [Self.serviceFE95] : nil
        centralManager.scanForPeripherals(
            withServices: services,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        log(filterXiaomiOnly ? "FE95 서비스 기기 스캔 시작" : "전체 BLE 기기 스캔 시작")
    }

    func stopScan() {
        if isScanning {
            centralManager.stopScan()
            isScanning = false
            if connectionState == .scanning {
                connectionState = activePeripheral?.state == .connected ? .connected : .idle
            }
            log("BLE 스캔 중지")
        }
    }

    func findSystemConnectedDevices() {
        guard centralManager.state == .poweredOn else {
            log("블루투스가 켜져 있지 않습니다: \(bluetoothStateText)")
            return
        }
        let serviceUUIDs = [
            Self.serviceFE95,
            CBUUID(string: "180A"),
            CBUUID(string: "180F")
        ]
        let connected = centralManager.retrieveConnectedPeripherals(withServices: serviceUUIDs)
        var seen = Set<UUID>()
        var unique: [CBPeripheral] = []
        for p in connected where !seen.contains(p.identifier) {
            seen.insert(p.identifier)
            unique.append(p)
        }
        log("시스템 연결 기기 수: \(unique.count)")
        for peripheral in unique {
            upsertDevice(
                peripheral: peripheral,
                rssi: 0,
                hasXiaomiService: true,
                advertisedName: peripheral.name
            )
            log("  • 발견: \(peripheral.name ?? "이름 없음") (\(peripheral.identifier.uuidString.prefix(8)))")
        }
    }

    // MARK: - Connect / Disconnect

    func connect(to device: DiscoveredBLEDevice) {
        stopScan()
        disconnect()
        discoveredGATT.removeAll()
        resetSessionState()
        activePeripheral = device.peripheral
        activePeripheral?.delegate = self
        connectedDeviceID = device.id
        connectedDeviceName = device.name
        connectionState = .connecting
        log("연결 시도: \(device.name) (\(device.id.uuidString.prefix(8)))")
        centralManager.connect(device.peripheral, options: nil)
    }

    func disconnect() {
        isUploadingCanceled = true
        uploadTask?.cancel()
        uploadTask = nil
        cancelAllWaiters(with: CancellationError())
        if let peripheral = activePeripheral {
            log("사용자 요청으로 연결 해제")
            centralManager.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        notifyCharacteristic = nil
        writeCharacteristic = nil
        connectedDeviceID = nil
        connectedDeviceName = nil
        resetSessionState()
        uploadProgress = 0
        installCompletedMessage = nil
        installedWatchFaces = []
        if connectionState != .scanning {
            connectionState = .idle
        }
    }

    private func resetSessionState() {
        rxBuffer.removeAll()
        txSeq = 0
        sentFrames.removeAll()
        pendingUploadSeqs.removeAll()
        ackedUploadSlices = 0
        nackResendSeqs.removeAll()
        sessionKeys = nil
        sessionConfigured = false
        isAuthenticated = false
        receivedInstallCode = nil
        currentInstallWatchFaceID = nil
    }

    // MARK: - BLE V2 Session & Auth

    func authenticate(authKeyHex: String) async throws {
        guard let peripheral = activePeripheral, peripheral.state == .connected else {
            throw NSError(domain: "BLE", code: -1, userInfo: [NSLocalizedDescriptionKey: "먼저 워치에 연결하세요."])
        }
        guard let txChar = writeCharacteristic else {
            throw NSError(domain: "BLE", code: -2, userInfo: [NSLocalizedDescriptionKey: "쓰기 특성(005F)을 찾지 못했습니다. GATT 로그를 확인하세요."])
        }
        guard let authKey = XiaomiCrypto.parseHex(authKeyHex), authKey.count == 16 else {
            throw XiaomiCryptoError.invalidKeyLength
        }

        connectionState = .authenticating
        resetSessionState()
        log("BLE V2 세션 시작 (TX=\(txChar.uuid.uuidString), RX=\(notifyCharacteristic?.uuid.uuidString ?? "없음"))")

        // Step 0: SessionConfig (kind=2, seq=0)
        let sessionFrame = MiFrame.encode(kind: MiFrame.kindSessionConfig, seq: 0, payload: MiFrame.startSessionPayload)
        log("→ SessionConfig (\(sessionFrame.count)B)")
        try await writeRawFrame(sessionFrame, to: txChar, on: peripheral)
        try await waitForSessionConfig(timeoutSeconds: 6)

        // Step 1: auth 1/2 — appVerify (type=1, subtype=26, unencrypted)
        let phoneNonce = XiaomiCrypto.randomBytes(count: 16)
        let nonceCmd = WearPacketBuilder.buildGetNonceRequest(phoneNonce: phoneNonce)
        log("→ Auth 1/2 (getNonce, \(nonceCmd.count)B)")
        try await sendCommand(nonceCmd, encrypted: false, on: peripheral, to: txChar)

        let nonceReply = try await waitForCommand(expectedType: 1, expectedSubtype: 26, timeoutSeconds: 8)
        guard let deviceVerify = nonceReply.message(3)?.message(31),
              let watchNonce = deviceVerify.blobs[1],
              let watchHmac = deviceVerify.blobs[2] else {
            throw NSError(
                domain: "Auth",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "Auth 1/2 응답에서 watchNonce/HMAC을 찾지 못했습니다."]
            )
        }
        log("← Auth 1/2 응답 수신 (watchNonce=\(watchNonce.count)B, hmac=\(watchHmac.count)B)")

        // Step 2: auth 2/2 — verify watch HMAC & send appConfirm (type=1, subtype=27)
        let confirm = try WearPacketBuilder.buildAuthConfirmRequest(
            authKey: authKey,
            phoneNonce: phoneNonce,
            watchNonce: watchNonce,
            watchHmac: watchHmac,
            deviceName: "Mi Face Uploader"
        )
        sessionKeys = confirm.keys
        log("→ Auth 2/2 (appConfirm, \(confirm.command.count)B)")
        try await sendCommand(confirm.command, encrypted: false, on: peripheral, to: txChar)

        if let authReply = try? await waitForCommand(expectedType: 1, expectedSubtype: 27, timeoutSeconds: 8) {
            let status = authReply.varints[100] ?? 0
            log("← Auth 2/2 응답 (type=\(authReply.varints[1] ?? 0), sub=\(authReply.varints[2] ?? 0), status=\(status))")
        } else {
            log("← Auth 2/2 응답 대기 시간 초과 (계속 시도)")
        }

        isAuthenticated = true
        connectionState = .authenticated
        log("BLE V2 인증 완료!")
    }

    // MARK: - WatchFace Upload (4/4 -> 22/0 -> Mass Slices -> 4/5)

    func startUploadWatchFace(_ file: WatchFaceFile, authKeyHex: String) {
        guard !isBusy else { return }
        uploadTask?.cancel()
        uploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.uploadWatchFace(file, authKeyHex: authKeyHex)
            self.uploadTask = nil
        }
    }

    func uploadWatchFace(_ file: WatchFaceFile, authKeyHex: String) async {
        guard !isBusy else { return }
        guard let peripheral = activePeripheral, peripheral.state == .connected else {
            log("오류: 워치가 연결되어 있지 않습니다.")
            return
        }

        var targetFile = file
        if file.fileURL?.pathExtension.lowercased() != "rpk",
           ZipExtractor.isZipData(file.data),
           let extracted = ZipExtractor.extractWatchFaceBinary(from: file.data) {
            targetFile = WatchFaceFile.make(
                fileName: extracted.innerName,
                fileURL: file.fileURL,
                data: extracted.data,
                addedAt: file.addedAt
            )
            log("ZIP에서 워치페이스 바이너리 자동 추출: \(extracted.innerName) (\(extracted.data.count)B)")
        }

        isBusy = true
        isUploadingCanceled = false
        uploadProgress = 0
        installCompletedMessage = nil
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            isBusy = false
        }

        do {
            if !isAuthenticated || sessionKeys == nil {
                try await authenticate(authKeyHex: authKeyHex)
            }
            guard let txChar = writeCharacteristic else {
                throw NSError(domain: "BLE", code: -2, userInfo: [NSLocalizedDescriptionKey: "쓰기 특성(005F)이 없습니다."])
            }

            connectionState = .uploading
            let meta = WatchFaceBinaryParser.extractMetadata(from: targetFile)
            receivedInstallCode = nil
            currentInstallWatchFaceID = meta.id
            log("워치페이스 준비: id=\(meta.id), ver=\(meta.version), size=\(targetFile.sizeBytes)B, md5=\(targetFile.md5Hex)")

            // Step 3: 4/4 WatchFace Prepare (encrypted)
            let wfPrepare = WearPacketBuilder.buildWatchFacePrepareRequest(
                watchFaceId: meta.id,
                size: targetFile.sizeBytes,
                version: meta.version
            )
            log("→ WatchFace Prepare (4/4)")
            try await sendCommand(wfPrepare, encrypted: true, on: peripheral, to: txChar)

            let wfReply = try await waitForCommand(expectedType: 4, expectedSubtype: 4, timeoutSeconds: 8)
            var sizeHint: UInt64 = 0
            let faceMsg = wfReply.message(6)
            let faceReply = faceMsg?.message(9)
            sizeHint = faceReply?.varints[4] ?? 0
            let wfCode = faceReply?.varints[2] ?? faceMsg?.varints[5]
            if let wfCode, wfCode != 0 {
                let reason = Self.describePrepareCode(wfCode)
                throw NSError(domain: "WatchFace", code: Int(wfCode), userInfo: [NSLocalizedDescriptionKey: "워치가 4/4 준비를 거부했습니다 (코드: \(wfCode) — \(reason))"])
            } else if let status = wfReply.varints[100], status != 0 {
                throw NSError(domain: "WatchFace", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "4/4 오류 (상태: \(status))"])
            }
            log("← 4/4 준비 승인 (code=\(wfCode ?? 0), hint=\(sizeHint))")

            // Step 4: 22/0 Mass Prepare (encrypted)
            let massPrepare = WearPacketBuilder.buildMassPrepareRequest(
                dataType: 16,
                md5: targetFile.md5Bytes,
                totalSize: targetFile.sizeBytes
            )
            log("→ Mass Prepare (22/0)")
            try await sendCommand(massPrepare, encrypted: true, on: peripheral, to: txChar)

            let massReply = try await waitForCommand(expectedType: 22, expectedSubtype: 0, timeoutSeconds: 8)
            guard let ack = massReply.message(24)?.message(2) else {
                throw NSError(domain: "Mass", code: -1, userInfo: [NSLocalizedDescriptionKey: "22/0 응답 형식이 예상과 다릅니다."])
            }
            let massStatus = ack.varints[2] ?? 0
            let massComp = ack.varints[3] ?? 0
            let massResume = ack.varints[4] ?? 0
            let massMaxLen = ack.varints[5] ?? 0
            log("← 22/0 응답 필드: status=\(massStatus), comp=\(massComp), resume=\(massResume), maxLen=\(massMaxLen)")

            guard massStatus == 0 else {
                let reason = Self.describePrepareCode(massStatus)
                throw NSError(domain: "Mass", code: Int(massStatus), userInfo: [NSLocalizedDescriptionKey: "워치가 22/0 대용량 전송을 거부했습니다 (코드: \(massStatus) — \(reason))"])
            }
            let candidates: [UInt64] = [massMaxLen, sizeHint, 4096]
            let limitCandidate: UInt64 = candidates.first(where: { $0 != 0 }) ?? 4096
            let clampedLimit = max(32, min(Int(limitCandidate), 4096))
            let sliceSize = clampedLimit - 6
            log("← 22/0 승인 (MTU limit=\(limitCandidate), slice=\(sliceSize)B)")

            // Step 5: Build Mass Envelope & send slices with sliding window ACK
            let payloadData: Data
            if massResume > 0 && Int(massResume) < targetFile.data.count {
                payloadData = targetFile.data.subdata(in: Int(massResume)..<targetFile.data.count)
            } else {
                payloadData = targetFile.data
            }
            let envelope = WearPacketBuilder.buildMassEnvelope(fileData: payloadData, md5: targetFile.md5Bytes)
            let totalSlices = (envelope.count + sliceSize - 1) / sliceSize
            if massResume > 0 && Int(massResume) < targetFile.data.count {
                log("이어받기 전송: \(massResume)B 이후 남은 \(payloadData.count)B (총 \(totalSlices) 슬라이스, 슬라이스 1부터)")
            } else {
                log("데이터 전송 시작: 총 \(totalSlices) 슬라이스 (\(envelope.count)B)")
            }

            pendingUploadSeqs.removeAll()
            ackedUploadSlices = 0
            nackResendSeqs.removeAll()
            sentFrames.removeAll()
            currentWindow = 6
            cleanAcksSinceGrow = 0
            let uploadStartTime = CFAbsoluteTimeGetCurrent()
            var nextSliceIndex = 0
            var nackRetries = 0
            var lastLoggedSlice = 0

            while ackedUploadSlices < totalSlices {
                if isUploadingCanceled || Task.isCancelled {
                    log("전송이 취소되었습니다.")
                    connectionState = .authenticated
                    return
                }

                // Handle any queued NACK retransmissions sequentially via writeRawFrame
                if !nackResendSeqs.isEmpty {
                    let toResend = nackResendSeqs
                    nackResendSeqs.removeAll()
                    nackRetries += 1
                    currentWindow = max(2, currentWindow / 2)
                    cleanAcksSinceGrow = 0
                    guard nackRetries <= 8 else {
                        throw NSError(domain: "BLE", code: -500, userInfo: [NSLocalizedDescriptionKey: "재전송 횟수 초과 (NACK 반복)"])
                    }
                    log("↺ NACK 재전송 실행 (\(toResend.count)건, 시도 \(nackRetries)/8, 윈도우=\(currentWindow))")
                    for s in toResend {
                        if let frame = sentFrames[s] {
                            try await writeRawFrame(frame, to: txChar, on: peripheral)
                        }
                    }
                }

                // Fill adaptive window up to `currentWindow`
                while nextSliceIndex < totalSlices && pendingUploadSeqs.count < currentWindow {
                    let start = nextSliceIndex * sliceSize
                    let end = min(start + sliceSize, envelope.count)
                    let chunk = envelope.subdata(in: start..<end)
                    let payload = WearPacketBuilder.buildMassSlicePayload(
                        totalSlices: UInt16(totalSlices),
                        sliceIndex1Based: UInt16(nextSliceIndex + 1),
                        chunk: chunk
                    )
                    let frameSeq = txSeq
                    let frame = MiFrame.encode(kind: MiFrame.kindData, seq: frameSeq, payload: payload)
                    sentFrames[frameSeq] = frame
                    pendingUploadSeqs.append(frameSeq)
                    txSeq &+= 1
                    nextSliceIndex += 1
                    try await writeRawFrame(frame, to: txChar, on: peripheral)
                }

                if !pendingUploadSeqs.isEmpty && nackResendSeqs.isEmpty {
                    try await waitForAckProgress(timeoutSeconds: 10)
                    uploadProgress = min(1.0, Double(ackedUploadSlices) / Double(totalSlices))
                    if ackedUploadSlices == totalSlices || ackedUploadSlices - lastLoggedSlice >= 10 {
                        lastLoggedSlice = ackedUploadSlices
                        log("전송 진행: \(ackedUploadSlices)/\(totalSlices) (\(Int(uploadProgress * 100))%, 윈도우=\(currentWindow))")
                    }
                }
            }

            let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - uploadStartTime)
            let kbps = (Double(envelope.count) / 1024.0) / elapsed
            log(String(format: "전송 속도: %.2f KB/s (소요 %.1f초)", kbps, elapsed))

            // Step 6: Wait for 4/5 install result
            log("모든 슬라이스 전송 완료 — 워치 설치 확인(4/5) 대기 중...")
            var doneText = "전송 완료! 워치 화면을 확인해 주세요."
            if let installCode = try? await waitForInstallResult(timeoutSeconds: 15) {
                if installCode == 2 || installCode == 3 {
                    log("워치페이스 설치 완료! (코드: \(installCode))")
                    doneText = "워치페이스 설치 완료!"
                } else {
                    log("워치 설치 결과 코드: \(installCode)")
                    doneText = "전송 완료 (설치 코드: \(installCode))"
                }
            } else {
                log("설치 확인 응답 대기 종료 — 워치 화면을 확인해 주세요.")
            }

            uploadProgress = 0
            installCompletedMessage = doneText
            uploadSuccessCount += 1
            connectionState = .authenticated

            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard let self, self.installCompletedMessage == doneText else { return }
                self.installCompletedMessage = nil
            }
        } catch {
            uploadProgress = 0
            log("오류: \(error.localizedDescription)")
            connectionState = .error
        }
    }

    // MARK: - Installed WatchFace Management (4/0 List, 4/1 Apply, 4/2 Delete)

    func fetchInstalledWatchFaces(authKeyHex: String) async {
        guard !isBusy, !isLoadingWatchFaces else { return }
        guard let peripheral = activePeripheral, peripheral.state == .connected else {
            log("오류: 워치가 연결되어 있지 않습니다.")
            return
        }

        isLoadingWatchFaces = true
        defer { isLoadingWatchFaces = false }

        do {
            if !isAuthenticated || sessionKeys == nil {
                try await authenticate(authKeyHex: authKeyHex)
            }
            guard let txChar = writeCharacteristic else {
                throw NSError(domain: "BLE", code: -2, userInfo: [NSLocalizedDescriptionKey: "쓰기 특성(005F)이 없습니다."])
            }
            log("→ 설치된 워치페이스 목록 요청 (4/0)")
            try await sendCommand(WearPacketBuilder.buildWatchFaceListRequest(), encrypted: true, on: peripheral, to: txChar)
            let reply = try await waitForCommand(expectedType: 4, expectedSubtype: 0, timeoutSeconds: 8)
            let list = WearPacketBuilder.parseInstalledWatchFaces(from: reply)
            installedWatchFaces = list
            log("← 설치된 워치페이스 \(list.count)개 조회 완료")
        } catch {
            log("워치페이스 목록 조회 실패: \(error.localizedDescription)")
        }
    }

    func activateInstalledWatchFace(_ face: InstalledWatchFace, authKeyHex: String) async {
        guard !isBusy, !isLoadingWatchFaces else { return }
        guard let peripheral = activePeripheral, peripheral.state == .connected else {
            log("오류: 워치가 연결되어 있지 않습니다.")
            return
        }

        isLoadingWatchFaces = true
        defer { isLoadingWatchFaces = false }

        do {
            if !isAuthenticated || sessionKeys == nil {
                try await authenticate(authKeyHex: authKeyHex)
            }
            guard let txChar = writeCharacteristic else {
                throw NSError(domain: "BLE", code: -2, userInfo: [NSLocalizedDescriptionKey: "쓰기 특성(005F)이 없습니다."])
            }
            log("→ 워치페이스 적용 요청 (4/1): \(face.name) (\(face.id))")
            try await sendCommand(WearPacketBuilder.buildWatchFaceSetActiveRequest(watchFaceId: face.id), encrypted: true, on: peripheral, to: txChar)
            _ = try? await waitForCommand(expectedType: 4, expectedSubtype: 1, timeoutSeconds: 6)
            log("워치페이스 적용 완료: \(face.name)")
            isLoadingWatchFaces = false
            await fetchInstalledWatchFaces(authKeyHex: authKeyHex)
        } catch {
            log("워치페이스 적용 실패: \(error.localizedDescription)")
        }
    }

    func deleteInstalledWatchFace(_ face: InstalledWatchFace, authKeyHex: String) async {
        guard face.canDelete && !face.isActive else {
            log("기본 또는 현재 사용 중인 워치페이스는 삭제할 수 없습니다.")
            return
        }
        guard !isBusy, !isLoadingWatchFaces else { return }
        guard let peripheral = activePeripheral, peripheral.state == .connected else {
            log("오류: 워치가 연결되어 있지 않습니다.")
            return
        }

        isLoadingWatchFaces = true
        defer { isLoadingWatchFaces = false }

        do {
            if !isAuthenticated || sessionKeys == nil {
                try await authenticate(authKeyHex: authKeyHex)
            }
            guard let txChar = writeCharacteristic else {
                throw NSError(domain: "BLE", code: -2, userInfo: [NSLocalizedDescriptionKey: "쓰기 특성(005F)이 없습니다."])
            }
            log("→ 워치페이스 삭제 요청 (4/2): \(face.name) (\(face.id))")
            try await sendCommand(WearPacketBuilder.buildWatchFaceDeleteRequest(watchFaceId: face.id), encrypted: true, on: peripheral, to: txChar)
            _ = try? await waitForCommand(expectedType: 4, expectedSubtype: 2, timeoutSeconds: 6)
            log("워치페이스 삭제 요청 완료: \(face.name)")
            isLoadingWatchFaces = false
            await fetchInstalledWatchFaces(authKeyHex: authKeyHex)
        } catch {
            log("워치페이스 삭제 실패: \(error.localizedDescription)")
        }
    }

    // MARK: - Frame TX Helpers

    private func sendCommand(
        _ protobuf: Data,
        encrypted: Bool,
        on peripheral: CBPeripheral,
        to characteristic: CBCharacteristic
    ) async throws {
        var body = protobuf
        if encrypted {
            guard let keys = sessionKeys else {
                throw NSError(domain: "Auth", code: -5, userInfo: [NSLocalizedDescriptionKey: "세션 키가 없습니다."])
            }
            body = try XiaomiCrypto.aes128CTR(key: keys.encryptionKey, input: protobuf)
        }
        var payload = Data([0x01, encrypted ? 0x02 : 0x01])
        payload.append(body)

        let seq = txSeq
        let frame = MiFrame.encode(kind: MiFrame.kindData, seq: seq, payload: payload)
        sentFrames[seq] = frame
        txSeq &+= 1
        try await writeRawFrame(frame, to: characteristic, on: peripheral)
    }

    private func writeRawFrame(
        _ frame: Data,
        to characteristic: CBCharacteristic,
        on peripheral: CBPeripheral
    ) async throws {
        let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        let maxLen = max(20, peripheral.maximumWriteValueLength(for: writeType))

        var offset = 0
        while offset < frame.count {
            if isUploadingCanceled || Task.isCancelled {
                throw CancellationError()
            }
            if writeType == .withoutResponse {
                try await waitForWriteReady(on: peripheral)
            }
            let end = min(offset + maxLen, frame.count)
            let chunk = frame.subdata(in: offset..<end)
            peripheral.writeValue(chunk, for: characteristic, type: writeType)
            offset = end
        }
    }

    private func waitForWriteReady(on peripheral: CBPeripheral, timeoutSeconds: Double = 5) async throws {
        if peripheral.canSendWriteWithoutResponse { return }
        writeReadyTimeoutTask?.cancel()
        writeReadyTimeoutTask = nil
        writeReadyToken = nil
        writeReadyContinuation?.resume(throwing: CancellationError())
        writeReadyContinuation = nil

        let token = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.writeReadyToken = token
            self.writeReadyContinuation = continuation
            self.writeReadyTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled, let self, self.writeReadyToken == token, let cont = self.writeReadyContinuation else { return }
                self.writeReadyToken = nil
                self.writeReadyTimeoutTask = nil
                self.writeReadyContinuation = nil
                cont.resume(throwing: NSError(
                    domain: "BLE",
                    code: -408,
                    userInfo: [NSLocalizedDescriptionKey: "BLE 쓰기 버퍼 대기 시간 초과"]
                ))
            }
        }
    }

    // MARK: - Async Waiters

    private func waitForSessionConfig(timeoutSeconds: Double) async throws {
        if sessionConfigured { return }
        sessionConfigToken = nil
        sessionConfigContinuation?.resume(throwing: CancellationError())
        sessionConfigContinuation = nil

        let token = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.sessionConfigToken = token
            self.sessionConfigContinuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard let self, self.sessionConfigToken == token, let cont = self.sessionConfigContinuation else { return }
                self.sessionConfigToken = nil
                self.sessionConfigContinuation = nil
                cont.resume(throwing: NSError(
                    domain: "BLE",
                    code: -408,
                    userInfo: [NSLocalizedDescriptionKey: "SessionConfig 응답 시간 초과 (\(Int(timeoutSeconds))초)"]
                ))
            }
        }
    }

    private func waitForCommand(
        expectedType: UInt64,
        expectedSubtype: UInt64,
        timeoutSeconds: Double
    ) async throws -> PBMessage {
        commandWaiterToken = nil
        expectedCommandFilter = nil
        commandContinuation?.resume(throwing: CancellationError())
        commandContinuation = nil

        let token = UUID()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PBMessage, Error>) in
            self.commandWaiterToken = token
            self.expectedCommandFilter = (expectedType, expectedSubtype)
            self.commandContinuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard let self, self.commandWaiterToken == token, let cont = self.commandContinuation else { return }
                self.commandWaiterToken = nil
                self.expectedCommandFilter = nil
                self.commandContinuation = nil
                cont.resume(throwing: NSError(
                    domain: "BLE",
                    code: -408,
                    userInfo: [NSLocalizedDescriptionKey: "워치 응답 시간 초과 (\(Int(timeoutSeconds))초, 대기 CMD \(expectedType)/\(expectedSubtype))"]
                ))
            }
        }
    }

    private func waitForAckProgress(timeoutSeconds: Double) async throws {
        ackTimeoutTask?.cancel()
        ackTimeoutTask = nil
        ackWaiterToken = nil
        ackWaiter?.resume(throwing: CancellationError())
        ackWaiter = nil

        let token = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.ackWaiterToken = token
            self.ackWaiter = continuation
            self.ackTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled, let self, self.ackWaiterToken == token, let cont = self.ackWaiter else { return }
                self.ackWaiterToken = nil
                self.ackTimeoutTask = nil
                self.ackWaiter = nil
                cont.resume(throwing: NSError(
                    domain: "BLE",
                    code: -408,
                    userInfo: [NSLocalizedDescriptionKey: "데이터 ACK 응답 시간 초과"]
                ))
            }
        }
    }

    private func waitForInstallResult(timeoutSeconds: Double) async throws -> UInt64 {
        if let code = receivedInstallCode {
            receivedInstallCode = nil
            return code
        }
        installResultToken = nil
        installResultContinuation?.resume(throwing: CancellationError())
        installResultContinuation = nil

        let token = UUID()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt64, Error>) in
            self.installResultToken = token
            self.installResultContinuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard let self, self.installResultToken == token, let cont = self.installResultContinuation else { return }
                self.installResultToken = nil
                self.installResultContinuation = nil
                cont.resume(throwing: NSError(
                    domain: "BLE",
                    code: -408,
                    userInfo: [NSLocalizedDescriptionKey: "설치 확인 응답 시간 초과"]
                ))
            }
        }
    }

    private func cancelAllWaiters(with error: Error) {
        ackTimeoutTask?.cancel(); ackTimeoutTask = nil
        writeReadyTimeoutTask?.cancel(); writeReadyTimeoutTask = nil
        if let c = sessionConfigContinuation { sessionConfigToken = nil; sessionConfigContinuation = nil; c.resume(throwing: error) }
        if let c = commandContinuation { commandWaiterToken = nil; expectedCommandFilter = nil; commandContinuation = nil; c.resume(throwing: error) }
        if let c = ackWaiter { ackWaiterToken = nil; ackWaiter = nil; c.resume(throwing: error) }
        if let c = writeReadyContinuation { writeReadyToken = nil; writeReadyContinuation = nil; c.resume(throwing: error) }
        if let c = installResultContinuation { installResultToken = nil; installResultContinuation = nil; c.resume(throwing: error) }
    }

    // MARK: - Device List Helpers

    private func upsertDevice(
        peripheral: CBPeripheral,
        rssi: Int,
        hasXiaomiService: Bool,
        advertisedName: String?
    ) {
        let displayName = advertisedName ?? peripheral.name ?? "알 수 없는 기기"
        if let idx = discoveredDevices.firstIndex(where: { $0.id == peripheral.identifier }) {
            discoveredDevices[idx].rssi = rssi
            discoveredDevices[idx].hasXiaomiService = discoveredDevices[idx].hasXiaomiService || hasXiaomiService
        } else {
            let device = DiscoveredBLEDevice(
                id: peripheral.identifier,
                peripheral: peripheral,
                name: displayName,
                rssi: rssi,
                hasXiaomiService: hasXiaomiService
            )
            discoveredDevices.append(device)
            discoveredDevices.sort { $0.rssi > $1.rssi }
        }
    }

    private static func describePrepareCode(_ code: UInt64) -> String {
        switch code {
        case 0: return "승인"
        case 1: return "워치 바쁨/준비 안됨 (또는 이전 전송 잔여 상태)"
        case 2: return "저장 공간/슬롯 부족 또는 이미 존재"
        case 3: return "지원 불가/중복 파일"
        case 4: return "배터리 부족"
        default: return "알 수 없는 상태"
        }
    }

    private func describeProperties(_ props: CBCharacteristicProperties) -> String {
        var list: [String] = []
        if props.contains(.read) { list.append("R") }
        if props.contains(.write) { list.append("W") }
        if props.contains(.writeWithoutResponse) { list.append("WnR") }
        if props.contains(.notify) { list.append("N") }
        if props.contains(.indicate) { list.append("I") }
        return list.joined(separator: ",")
    }
}

// MARK: - CBCentralManagerDelegate

extension XiaomiBLEManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            switch central.state {
            case .poweredOn: bluetoothStateText = "켜짐"
            case .poweredOff: bluetoothStateText = "꺼짐"
            case .unauthorized: bluetoothStateText = "권한 거부됨"
            case .unsupported: bluetoothStateText = "BLE 미지원"
            case .resetting: bluetoothStateText = "재설정 중"
            case .unknown: bluetoothStateText = "알 수 없음"
            @unknown default: bluetoothStateText = "기타"
            }
            log("블루투스 상태: \(bluetoothStateText)")
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        let hasXiaomi = serviceUUIDs.contains(Self.serviceFE95) || serviceData[Self.serviceFE95] != nil
        let rssiValue = RSSI.intValue

        Task { @MainActor in
            upsertDevice(
                peripheral: peripheral,
                rssi: rssiValue,
                hasXiaomiService: hasXiaomi,
                advertisedName: localName
            )
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            connectionState = .discovering
            connectedDeviceName = peripheral.name ?? connectedDeviceName ?? "워치"
            log("연결 성공: \(connectedDeviceName ?? "") — 전체 GATT 서비스 탐색 시작")
            peripheral.discoverServices(nil)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            connectionState = .error
            connectedDeviceID = nil
            connectedDeviceName = nil
            if let cbError = error as? CBError, cbError.code == .peerRemovedPairingInformation {
                log("연결 실패: iOS에 이전 페어링 키가 남아 있습니다. [설정 → Bluetooth → 기기 (i) → 이 기기 지우기] 후 다시 시도하세요.")
            } else {
                log("연결 실패: \(error?.localizedDescription ?? "알 수 없는 오류")")
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            connectedDeviceID = nil
            connectedDeviceName = nil
            installedWatchFaces = []
            resetSessionState()
            connectionState = .idle
            cancelAllWaiters(
                with: error ?? NSError(domain: "BLE", code: -1, userInfo: [NSLocalizedDescriptionKey: "연결이 끊어졌습니다."])
            )
            log("연결 해제: \(error?.localizedDescription ?? "정상 종료")")
        }
    }
}

// MARK: - CBPeripheralDelegate

extension XiaomiBLEManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            if let error {
                log("서비스 탐색 오류: \(error.localizedDescription)")
                return
            }
            guard let services = peripheral.services, !services.isEmpty else {
                log("발견된 GATT 서비스가 없습니다.")
                connectionState = .connected
                return
            }
            pendingServicesCount = services.count
            log("발견된 서비스 \(services.count)개")
            for service in services {
                discoveredGATT.append("S: \(service.uuid.uuidString)")
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        Task { @MainActor in
            if let error {
                log("캐릭터리스틱 탐색 오류 (\(service.uuid.uuidString)): \(error.localizedDescription)")
            } else if let chars = service.characteristics {
                for ch in chars {
                    let props = describeProperties(ch.properties)
                    discoveredGATT.append("  [\(service.uuid.uuidString)] C: \(ch.uuid.uuidString) [\(props)]")

                    if ch.uuid == Self.charV2Info {
                        peripheral.readValue(for: ch)
                    } else if ch.uuid == Self.charV2Notify {
                        notifyCharacteristic = ch
                        peripheral.setNotifyValue(true, for: ch)
                        log("FE95 V2 RX 구독: \(ch.uuid.uuidString)")
                    } else if ch.uuid == Self.charV2Write {
                        writeCharacteristic = ch
                        log("FE95 V2 TX 등록: \(ch.uuid.uuidString)")
                    } else if ch.uuid == Self.charNotify && notifyCharacteristic == nil {
                        notifyCharacteristic = ch
                        peripheral.setNotifyValue(true, for: ch)
                    } else if ch.uuid == Self.charWrite && writeCharacteristic == nil {
                        writeCharacteristic = ch
                    }
                }
            }

            pendingServicesCount = max(0, pendingServicesCount - 1)
            if pendingServicesCount == 0 {
                connectionState = .connected
                let nState = notifyCharacteristic?.uuid.uuidString ?? "없음"
                let wState = writeCharacteristic?.uuid.uuidString ?? "없음"
                log("GATT 탐색 완료 (RX: \(nState), TX: \(wState))")
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        Task { @MainActor in
            if let error {
                log("Notify 활성화 실패 (\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
            } else {
                log("Notify 상태 변경 (\(characteristic.uuid.uuidString)): \(characteristic.isNotifying ? "ON" : "OFF")")
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            if let error {
                log("RX 오류 (\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
                return
            }
            guard let data = characteristic.value, !data.isEmpty else { return }

            // 0050 is device info metadata — log only, do not feed into MiFrame buffer
            if characteristic.uuid == Self.charV2Info {
                log("RX [0050] (\(data.count)B): \(XiaomiCrypto.hexString(data))")
                return
            }

            rxBuffer.append(contentsOf: data)
            let packets = MiFrame.drain(&rxBuffer)
            if packets.isEmpty && data.count <= 32 {
                log("RX raw [\(characteristic.uuid.uuidString)] (\(data.count)B): \(XiaomiCrypto.hexString(data))")
            }

            for packet in packets {
                handleFrame(packet, on: peripheral)
            }
        }
    }

    private func handleFrame(_ packet: MiFrame.Packet, on peripheral: CBPeripheral) {
        switch packet.kind {
        case MiFrame.kindSessionConfig:
            sessionConfigured = true
            log("← SessionConfig ACK")
            if let cont = sessionConfigContinuation {
                sessionConfigToken = nil
                sessionConfigContinuation = nil
                cont.resume()
            }

        case MiFrame.kindAck:
            if let idx = pendingUploadSeqs.firstIndex(of: packet.seq) {
                let ackedSeqs = Array(pendingUploadSeqs.prefix(idx + 1))
                pendingUploadSeqs.removeFirst(ackedSeqs.count)
                for s in ackedSeqs {
                    sentFrames.removeValue(forKey: s)
                }
                ackedUploadSlices += ackedSeqs.count
                cleanAcksSinceGrow += ackedSeqs.count
                if cleanAcksSinceGrow >= 8 && currentWindow < maxUploadWindow {
                    currentWindow += 1
                    cleanAcksSinceGrow = 0
                }
                if let cont = ackWaiter {
                    ackTimeoutTask?.cancel()
                    ackTimeoutTask = nil
                    ackWaiterToken = nil
                    ackWaiter = nil
                    cont.resume()
                }
            }

        case MiFrame.kindNack:
            let resend = pendingUploadSeqs.isEmpty
                ? MiFrame.resendSeqs(next: txSeq, nack: packet.seq)
                : {
                    if let idx = pendingUploadSeqs.firstIndex(of: packet.seq) {
                        return Array(pendingUploadSeqs[idx...])
                    }
                    return pendingUploadSeqs
                }()
            log("← NACK seq=\(packet.seq), 재전송 예약 \(resend.count)건")
            nackResendSeqs = resend
            if let cont = ackWaiter {
                ackTimeoutTask?.cancel()
                ackTimeoutTask = nil
                ackWaiterToken = nil
                ackWaiter = nil
                cont.resume()
            }

        case MiFrame.kindData:
            // Immediately ACK incoming data frame
            if let txChar = writeCharacteristic {
                let ack = MiFrame.encode(kind: MiFrame.kindAck, seq: packet.seq, payload: Data())
                let wType: CBCharacteristicWriteType = txChar.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
                peripheral.writeValue(ack, for: txChar, type: wType)
            }

            guard packet.payload.count >= 2 else { return }
            let channel = packet.payload[0] & 0x0F
            let opcode = packet.payload[1]
            var body = Data(packet.payload.dropFirst(2))

            if opcode == 2, let keys = sessionKeys {
                if let decrypted = try? XiaomiCrypto.aes128CTR(key: keys.decryptionKey, input: body) {
                    body = decrypted
                } else {
                    log("RX 복호화 실패 (ch=\(channel), seq=\(packet.seq))")
                    return
                }
            }

            guard let msg = PBMessage(body) else {
                if channel != 7 {
                    log("RX 비-Protobuf 패킷 (ch=\(channel), op=\(opcode), \(body.count)B)")
                }
                return
            }

            let msgType = msg.varints[1] ?? 0
            let msgSub = msg.varints[2] ?? 0
            if (msgType == 4 && (msgSub == 4 || msgSub == 5)) || (msgType == 22 && msgSub == 0) {
                log("← CMD \(msgType)/\(msgSub) (ch=\(channel), op=\(opcode), \(body.count)B) hex=\(XiaomiCrypto.hexString(body))")
            } else {
                log("← CMD \(msgType)/\(msgSub) (ch=\(channel), op=\(opcode), \(body.count)B)")
            }

            // Check for watchface install result (4/5)
            if msgType == 4 && msgSub == 5,
               let result = msg.message(6)?.message(7),
               let code = result.varints[2] {
                if currentInstallWatchFaceID == nil || result.blobs[1] == Data((currentInstallWatchFaceID ?? "").utf8) {
                    if let cont = installResultContinuation {
                        installResultToken = nil
                        installResultContinuation = nil
                        cont.resume(returning: code)
                    } else {
                        receivedInstallCode = code
                    }
                    return
                }
            }

            if let cont = commandContinuation {
                if let filter = expectedCommandFilter,
                   filter.type != msgType || filter.subtype != msgSub {
                    return
                }
                commandWaiterToken = nil
                expectedCommandFilter = nil
                commandContinuation = nil
                cont.resume(returning: msg)
            }

        default:
            break
        }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            if let cont = writeReadyContinuation {
                writeReadyTimeoutTask?.cancel()
                writeReadyTimeoutTask = nil
                writeReadyToken = nil
                writeReadyContinuation = nil
                cont.resume()
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        Task { @MainActor in
            if let error {
                log("TX 오류 (\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
            }
        }
    }
}
