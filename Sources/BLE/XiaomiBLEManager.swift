import CoreBluetooth
import Foundation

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
    // Known Xiaomi Mi Wear / HyperOS BLE UUIDs
    // Redmi Watch 6 (BLE V2): S=FE95, 0050 [R], 005E [WnR,N], 005F [WnR,N]
    // Older Mi Band 8 (BLE V1): 0051 [N], 0052 [W], 0053 [W]
    static let serviceFE95 = CBUUID(string: "FE95")
    static let charV2Info = CBUUID(string: "0050")
    static let charV2Notify = CBUUID(string: "005E")
    static let charV2Write = CBUUID(string: "005F")
    static let charNotify = CBUUID(string: "0051")
    static let charWrite = CBUUID(string: "0052")
    static let charMassWrite = CBUUID(string: "0053")

    @Published var bluetoothStateText: String = "초기화 중"
    @Published var connectionState: BLEConnectionState = .idle
    @Published var isScanning: Bool = false
    @Published var discoveredDevices: [DiscoveredBLEDevice] = []
    @Published var connectedDeviceName: String?
    @Published var connectedDeviceID: UUID?
    @Published var discoveredGATT: [String] = []

    var hasActiveConnection: Bool {
        activePeripheral != nil || connectedDeviceName != nil
    }
    @Published var uploadProgress: Double = 0
    @Published var isAuthenticated: Bool = false
    @Published var isBusy: Bool = false
    @Published var logs: [String] = []

    private var centralManager: CBCentralManager!
    private var activePeripheral: CBPeripheral?
    private var notifyCharacteristic: CBCharacteristic?
    private var writeCharacteristic: CBCharacteristic?
    private var altWriteCharacteristic: CBCharacteristic?
    private var massWriteCharacteristic: CBCharacteristic?
    private var pendingServicesCount: Int = 0

    private var sessionKeys: XiaomiSessionKeys?
    private var responseContinuation: CheckedContinuation<Data, Error>?
    private var isUploadingCanceled: Bool = false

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
        var header = "RedmiFaceUploader BLE Log\n"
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
        isAuthenticated = false
        sessionKeys = nil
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
        cancelPendingResponse(with: CancellationError())
        if let peripheral = activePeripheral {
            log("사용자 요청으로 연결 해제")
            centralManager.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        notifyCharacteristic = nil
        writeCharacteristic = nil
        altWriteCharacteristic = nil
        massWriteCharacteristic = nil
        connectedDeviceID = nil
        connectedDeviceName = nil
        isAuthenticated = false
        sessionKeys = nil
        uploadProgress = 0
        if connectionState != .scanning {
            connectionState = .idle
        }
    }

    // MARK: - Auth & WatchFace Upload

    func authenticate(authKeyHex: String) async throws {
        guard let peripheral = activePeripheral, peripheral.state == .connected else {
            throw NSError(domain: "BLE", code: -1, userInfo: [NSLocalizedDescriptionKey: "먼저 워치에 연결하세요."])
        }
        guard let initialWriteChar = writeCharacteristic ?? altWriteCharacteristic else {
            throw NSError(domain: "BLE", code: -2, userInfo: [NSLocalizedDescriptionKey: "쓰기 특성(005F/005E/0052)을 찾지 못했습니다. GATT 로그를 확인하세요."])
        }
        guard let authKey = XiaomiCrypto.parseHex(authKeyHex), authKey.count == 16 else {
            throw XiaomiCryptoError.invalidKeyLength
        }

        connectionState = .authenticating
        log("인증 핸드셰이크 시작 (AuthKey 16B 확인, Write=\(initialWriteChar.uuid.uuidString))")

        let phoneNonce = XiaomiCrypto.randomBytes(count: 16)
        let getNoncePacket = WearPacketBuilder.buildGetNonceRequest(phoneNonce: phoneNonce)
        log("TX getNonce [\(initialWriteChar.uuid.uuidString)] (\(getNoncePacket.count)B): \(XiaomiCrypto.hexString(getNoncePacket))")

        var activeWriteChar = initialWriteChar
        try await writeFramedPacket(getNoncePacket, to: activeWriteChar, on: peripheral)

        let watchNonceResponse: Data
        do {
            watchNonceResponse = try await waitForResponse(timeoutSeconds: 6)
        } catch {
            if let altChar = altWriteCharacteristic, altChar.uuid != activeWriteChar.uuid {
                log("\(activeWriteChar.uuid.uuidString) 응답 없음 — 대체 채널(\(altChar.uuid.uuidString))로 재시도")
                activeWriteChar = altChar
                log("TX getNonce [\(activeWriteChar.uuid.uuidString)] (\(getNoncePacket.count)B): \(XiaomiCrypto.hexString(getNoncePacket))")
                try await writeFramedPacket(getNoncePacket, to: activeWriteChar, on: peripheral)
                watchNonceResponse = try await waitForResponse(timeoutSeconds: 6)
                writeCharacteristic = activeWriteChar
            } else {
                throw error
            }
        }
        log("RX nonce 응답 (\(watchNonceResponse.count)B): \(XiaomiCrypto.hexString(watchNonceResponse))")

        guard let watchNonce = ProtobufReader.findBytes(in: watchNonceResponse, expectedLength: 16) else {
            throw NSError(
                domain: "Auth",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "응답에서 16바이트 watchNonce를 추출하지 못했습니다. RX 로그를 확인하세요."]
            )
        }

        let keys = XiaomiCrypto.deriveSessionKeys(
            authKey: authKey,
            phoneNonce: phoneNonce,
            watchNonce: watchNonce
        )
        sessionKeys = keys

        var noncePair = Data()
        noncePair.append(phoneNonce)
        noncePair.append(watchNonce)
        let confirmHMAC = XiaomiCrypto.hmacSHA256(key: keys.encryptionKey, data: noncePair)
        let confirmPacket = WearPacketBuilder.buildAuthConfirmRequest(hmac: confirmHMAC)
        log("TX authConfirm [\(activeWriteChar.uuid.uuidString)] (\(confirmPacket.count)B): \(XiaomiCrypto.hexString(confirmPacket))")

        try await writeFramedPacket(confirmPacket, to: activeWriteChar, on: peripheral)

        if let confirmResponse = try? await waitForResponse(timeoutSeconds: 6) {
            log("RX authConfirm 응답 (\(confirmResponse.count)B): \(XiaomiCrypto.hexString(confirmResponse))")
        } else {
            log("RX authConfirm 응답 대기 시간 초과 (계속 진행 가능 여부 확인 필요)")
        }

        isAuthenticated = true
        connectionState = .authenticated
        log("인증 단계 완료")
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
        defer { isBusy = false }

        do {
            if !isAuthenticated {
                try await authenticate(authKeyHex: authKeyHex)
            }

            guard let cmdChar = writeCharacteristic else {
                throw NSError(domain: "BLE", code: -2, userInfo: [NSLocalizedDescriptionKey: "명령 쓰기 특성(0052)이 없습니다."])
            }
            let dataChar = massWriteCharacteristic ?? cmdChar

            connectionState = .uploading
            log("워치페이스 준비 패킷 전송: \(targetFile.fileName) (\(targetFile.sizeBytes)B, MD5=\(targetFile.md5Hex), CRC32=\(targetFile.crc32Hex))")

            let prepareWF = WearPacketBuilder.buildWatchFacePrepareRequest(
                fileId: targetFile.md5Hex,
                size: targetFile.sizeBytes,
                md5: targetFile.md5Bytes
            )
            try await writeFramedPacket(prepareWF, to: cmdChar, on: peripheral)
            if let wfResp = try? await waitForResponse(timeoutSeconds: 5) {
                log("RX watchFacePrepare 응답: \(XiaomiCrypto.hexString(wfResp))")
            }

            let massPrepare = WearPacketBuilder.buildMassPrepareRequest(
                dataType: 16,
                dataId: targetFile.md5Bytes,
                totalSize: targetFile.sizeBytes,
                crc32: targetFile.crc32
            )
            try await writeFramedPacket(massPrepare, to: cmdChar, on: peripheral)
            if let massResp = try? await waitForResponse(timeoutSeconds: 5) {
                log("RX massPrepare 응답: \(XiaomiCrypto.hexString(massResp))")
            }

            // Chunk payload respecting peripheral MTU
            let writeType: CBCharacteristicWriteType = dataChar.properties.contains(.writeWithoutResponse)
                ? .withoutResponse
                : .withResponse
            let maxWrite = max(20, peripheral.maximumWriteValueLength(for: writeType))
            let chunkPayloadSize = max(16, min(240, maxWrite - 24))
            let totalSegments = UInt32((targetFile.sizeBytes + chunkPayloadSize - 1) / chunkPayloadSize)

            log("데이터 전송 시작: 총 \(totalSegments) 세그먼트 (MTU 쓰기 한도: \(maxWrite)B, 청크: \(chunkPayloadSize)B)")

            for segIndex in 0..<Int(totalSegments) {
                if isUploadingCanceled || Task.isCancelled {
                    log("전송이 취소되었습니다.")
                    connectionState = .connected
                    return
                }
                let start = segIndex * chunkPayloadSize
                let end = min(start + chunkPayloadSize, targetFile.sizeBytes)
                let slice = targetFile.data.subdata(in: start..<end)

                let packet = WearPacketBuilder.buildMassDataChunk(
                    segmentIndex: UInt32(segIndex),
                    totalSegments: totalSegments,
                    payload: slice
                )
                try await writeFramedPacket(packet, to: dataChar, on: peripheral)

                uploadProgress = Double(segIndex + 1) / Double(totalSegments)
                if segIndex % 25 == 0 || segIndex + 1 == Int(totalSegments) {
                    log("전송 진행: \(segIndex + 1)/\(totalSegments) (\(Int(uploadProgress * 100))%)")
                }
                try await Task.sleep(nanoseconds: 12_000_000) // 12ms pacing
            }

            log("워치페이스 데이터 전송 완료! 워치의 설치 응답을 확인하세요.")
            connectionState = .authenticated
        } catch {
            log("오류: \(error.localizedDescription)")
            connectionState = .error
        }
    }

    // MARK: - Helpers

    private func writeFramedPacket(
        _ packet: Data,
        to characteristic: CBCharacteristic,
        on peripheral: CBPeripheral
    ) async throws {
        let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        let maxLen = max(20, peripheral.maximumWriteValueLength(for: writeType))

        var offset = 0
        while offset < packet.count {
            let end = min(offset + maxLen, packet.count)
            let chunk = packet.subdata(in: offset..<end)
            peripheral.writeValue(chunk, for: characteristic, type: writeType)
            offset = end
            if offset < packet.count {
                try await Task.sleep(nanoseconds: 8_000_000)
            }
        }
    }

    private func waitForResponse(timeoutSeconds: Double) async throws -> Data {
        cancelPendingResponse(with: CancellationError())
        return try await withCheckedThrowingContinuation { continuation in
            self.responseContinuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard let self, self.responseContinuation != nil else { return }
                self.cancelPendingResponse(
                    with: NSError(
                        domain: "BLE",
                        code: -408,
                        userInfo: [NSLocalizedDescriptionKey: "워치 응답 시간 초과 (\(Int(timeoutSeconds))초)"]
                    )
                )
            }
        }
    }

    private func resolvePendingResponse(with data: Data) {
        if let continuation = responseContinuation {
            responseContinuation = nil
            continuation.resume(returning: data)
        }
    }

    private func cancelPendingResponse(with error: Error) {
        if let continuation = responseContinuation {
            responseContinuation = nil
            continuation.resume(throwing: error)
        }
    }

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
            case .poweredOn:
                bluetoothStateText = "켜짐"
            case .poweredOff:
                bluetoothStateText = "꺼짐"
            case .unauthorized:
                bluetoothStateText = "권한 거부됨"
            case .unsupported:
                bluetoothStateText = "BLE 미지원"
            case .resetting:
                bluetoothStateText = "재설정 중"
            case .unknown:
                bluetoothStateText = "알 수 없음"
            @unknown default:
                bluetoothStateText = "기타"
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
            isAuthenticated = false
            sessionKeys = nil
            connectedDeviceID = nil
            connectedDeviceName = nil
            connectionState = .idle
            cancelPendingResponse(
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
                        log("FE95 정보 특성 읽기 요청: \(ch.uuid.uuidString)")
                    } else if ch.uuid == Self.charV2Notify {
                        notifyCharacteristic = ch
                        altWriteCharacteristic = ch
                        if writeCharacteristic == nil {
                            writeCharacteristic = ch
                        }
                        peripheral.setNotifyValue(true, for: ch)
                        log("FE95 V2 알림/대체쓰기 등록: \(ch.uuid.uuidString)")
                    } else if ch.uuid == Self.charV2Write {
                        writeCharacteristic = ch
                        massWriteCharacteristic = ch
                        peripheral.setNotifyValue(true, for: ch)
                        log("FE95 V2 쓰기/대용량/알림 등록: \(ch.uuid.uuidString)")
                    } else if ch.uuid == Self.charNotify {
                        notifyCharacteristic = ch
                        peripheral.setNotifyValue(true, for: ch)
                        log("알림(Notify) 구독: \(ch.uuid.uuidString)")
                    } else if ch.uuid == Self.charWrite {
                        writeCharacteristic = ch
                        log("명령 쓰기 특성 등록: \(ch.uuid.uuidString)")
                    } else if ch.uuid == Self.charMassWrite {
                        massWriteCharacteristic = ch
                        log("대용량 쓰기 특성 등록: \(ch.uuid.uuidString)")
                    } else if service.uuid == Self.serviceFE95 &&
                                (ch.properties.contains(.notify) || ch.properties.contains(.indicate)) &&
                                notifyCharacteristic == nil {
                        notifyCharacteristic = ch
                        peripheral.setNotifyValue(true, for: ch)
                        log("FE95 대체 알림 구독: \(ch.uuid.uuidString)")
                    }
                }
            }

            pendingServicesCount = max(0, pendingServicesCount - 1)
            if pendingServicesCount == 0 {
                connectionState = .connected
                let nState = notifyCharacteristic?.uuid.uuidString ?? "없음"
                let wState = writeCharacteristic?.uuid.uuidString ?? "없음"
                log("GATT 탐색 완료 (Notify: \(nState), Write: \(wState))")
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
        Task { @MainActor in
            if let error {
                log("RX 오류 (\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
                return
            }
            guard let data = characteristic.value, !data.isEmpty else { return }
            log("RX [\(characteristic.uuid.uuidString.prefix(8))] (\(data.count)B): \(XiaomiCrypto.hexString(data))")
            resolvePendingResponse(with: data)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        Task { @MainActor in
            if let error {
                log("TX 오류 (\(characteristic.uuid.uuidString.prefix(8))): \(error.localizedDescription)")
            }
        }
    }
}
