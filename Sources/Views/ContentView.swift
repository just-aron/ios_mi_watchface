import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var ble = XiaomiBLEManager()
    @StateObject private var miCloud = MiCloudService()
    @StateObject private var library = WatchFaceLibrary()

    @AppStorage("xiaomi_auth_key") private var authKeyHex: String = ""
    @State private var selectedTab: Int = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            WatchUploadView(
                ble: ble,
                miCloud: miCloud,
                library: library,
                authKeyHex: $authKeyHex,
                onOpenStore: { selectedTab = 1 },
                onOpenAccount: { selectedTab = 2 }
            )
            .tabItem {
                Label("워치", systemImage: "applewatch")
            }
            .tag(0)

            WatchFaceStoreView(
                library: library,
                ble: ble,
                onSelectAndGoToWatch: { selectedTab = 0 }
            )
            .tabItem {
                Label("스토어", systemImage: "square.grid.2x2")
            }
            .tag(1)

            MiCloudView(miCloud: miCloud)
                .tabItem {
                    Label("계정", systemImage: "person.crop.circle")
                }
                .tag(2)

            ProtocolLogView(ble: ble)
                .tabItem {
                    Label("로그", systemImage: "terminal")
                }
                .tag(3)
        }
        .overlay(alignment: .top) {
            if ble.isBusy && selectedTab != 0 {
                Button {
                    selectedTab = 0
                } label: {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.75)
                        Text("워치페이스 전송 중 \(Int(ble.uploadProgress * 100))%")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.primary)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .liquidGlassCard(cornerRadius: 20, padding: 2)
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .task {
            await miCloud.autoLoginOnLaunch()
        }
    }
}

// MARK: - Tab 1: Watch BLE Connection & Upload

private struct WatchUploadView: View {
    @ObservedObject var ble: XiaomiBLEManager
    @ObservedObject var miCloud: MiCloudService
    @ObservedObject var library: WatchFaceLibrary
    @Binding var authKeyHex: String

    var onOpenStore: () -> Void
    var onOpenAccount: () -> Void

    @State private var filterXiaomiOnly: Bool = false

    private var isAuthKeyValid: Bool {
        guard let data = XiaomiCrypto.parseHex(authKeyHex) else { return false }
        return data.count == 16
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    statusCard
                    selectedWatchFaceCard
                    scanCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(LiquidGlassBackground())
            .navigationTitle("RedmiFaceUploader")
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(ble.connectedDeviceName ?? "워치 미연결")
                        .font(.title3.weight(.bold))
                    Text("Bluetooth: \(ble.bluetoothStateText)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                GlassStatusPill(text: ble.connectionState.rawValue, color: statusColor)
            }

            HStack(spacing: 10) {
                Button {
                    onOpenAccount()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isAuthKeyValid ? "key.fill" : "key")
                        Text(isAuthKeyValid ? "AuthKey 준비됨" : "AuthKey 설정")
                    }
                    .font(.caption.weight(.semibold))
                }
                .liquidGlassButton(prominent: false)

                Spacer()

                if ble.hasActiveConnection {
                    Button(role: .destructive) {
                        ble.disconnect()
                    } label: {
                        Label("연결 해제", systemImage: "xmark.circle.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .tint(.red)
                    .liquidGlassButton(prominent: true)
                }
            }
        }
        .liquidGlassCard()
    }

    private var selectedWatchFaceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("선택된 워치페이스", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Button("스토어 열기") {
                    onOpenStore()
                }
                .font(.caption.weight(.semibold))
                .liquidGlassButton(prominent: false)
            }

            if let file = library.selectedFile {
                VStack(alignment: .leading, spacing: 4) {
                    Text(file.fileName)
                        .font(.subheadline.weight(.semibold))
                    Text("크기: \(file.formattedSize) · CRC32: \(file.crc32Hex)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("MD5: \(file.md5Hex)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                Text("스토어 탭에서 워치페이스를 다운로드하거나 파일 앱에서 가져오세요.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if ble.isBusy || ble.uploadProgress > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: ble.uploadProgress)
                    Text("전송 진행률: \(Int(ble.uploadProgress * 100))%")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Button {
                guard let file = library.selectedFile else { return }
                ble.startUploadWatchFace(file, authKeyHex: authKeyHex)
            } label: {
                Label(
                    ble.isBusy ? "전송 중..." : "인증 + 워치페이스 전송",
                    systemImage: "arrow.up.circle.fill"
                )
                .frame(maxWidth: .infinity)
            }
            .liquidGlassButton(prominent: true)
            .disabled(library.selectedFile == nil || ble.connectedDeviceName == nil || !isAuthKeyValid || ble.isBusy)
        }
        .liquidGlassCard()
    }

    private var scanCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("BLE 기기 검색", systemImage: "dot.radiowaves.left.and.right")
                .font(.headline)

            Toggle("샤오미 FE95 서비스만 검색", isOn: $filterXiaomiOnly)
                .font(.subheadline)

            HStack(spacing: 10) {
                Button {
                    if ble.isScanning {
                        ble.stopScan()
                    } else {
                        ble.startScan(filterXiaomiOnly: filterXiaomiOnly)
                    }
                } label: {
                    HStack {
                        if ble.isScanning {
                            ProgressView().scaleEffect(0.8)
                        }
                        Text(ble.isScanning ? "검색 중지" : "주변 기기 검색")
                    }
                    .frame(maxWidth: .infinity)
                }
                .liquidGlassButton(prominent: true)

                Button {
                    ble.findSystemConnectedDevices()
                } label: {
                    Text("연결된 기기")
                        .frame(maxWidth: .infinity)
                }
                .liquidGlassButton(prominent: false)
            }

            if !ble.discoveredDevices.isEmpty {
                ForEach(ble.discoveredDevices) { device in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(device.name)
                                    .font(.subheadline.weight(.medium))
                                if device.hasXiaomiService {
                                    GlassStatusPill(text: "FE95", color: .orange)
                                }
                            }
                            Text("\(device.id.uuidString.prefix(8))… · RSSI \(device.rssi)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if device.id == ble.connectedDeviceID {
                            Button("연결 해제", role: .destructive) {
                                ble.disconnect()
                            }
                            .font(.caption.weight(.semibold))
                            .tint(.red)
                            .liquidGlassButton(prominent: true)
                        } else {
                            Button("연결") {
                                ble.connect(to: device)
                            }
                            .font(.caption.weight(.semibold))
                            .liquidGlassButton(prominent: false)
                        }
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
        .liquidGlassCard()
    }

    private var statusColor: Color {
        switch ble.connectionState {
        case .connected, .authenticated:
            return .green
        case .scanning, .connecting, .discovering, .authenticating, .uploading:
            return .cyan
        case .error:
            return .red
        case .idle:
            return .secondary
        }
    }
}

// MARK: - Tab 4: GATT & Protocol Logs

private struct ProtocolLogView: View {
    @ObservedObject var ble: XiaomiBLEManager
    @State private var showCopiedToast: Bool = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("GATT 구조", systemImage: "cpu")
                            .font(.headline)

                        if ble.discoveredGATT.isEmpty {
                            Text("워치에 연결하면 발견된 GATT 서비스/특성 목록이 표시됩니다.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            ScrollView(.horizontal, showsIndicators: true) {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(ble.discoveredGATT.enumerated()), id: \.offset) { _, line in
                                        Text(line)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(line.hasPrefix("S:") ? .primary : .secondary)
                                    }
                                }
                            }
                        }
                    }
                    .liquidGlassCard()

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("프로토콜 로그", systemImage: "text.alignleft")
                                .font(.headline)
                            Spacer()
                            Button(showCopiedToast ? "복사됨!" : "복사") {
                                UIPasteboard.general.string = ble.exportLogText()
                                showCopiedToast = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    showCopiedToast = false
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .liquidGlassButton(prominent: false)

                            Button("지우기", role: .destructive) {
                                ble.clearLogs()
                            }
                            .font(.caption.weight(.semibold))
                            .liquidGlassButton(prominent: false)
                        }

                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(ble.logs.reversed().enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .liquidGlassCard()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(LiquidGlassBackground())
            .navigationTitle("GATT & 로그")
        }
    }
}
