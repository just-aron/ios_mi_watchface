import SwiftUI

struct MiCloudView: View {
    @ObservedObject var miCloud: MiCloudService
    @AppStorage("xiaomi_auth_key") private var authKeyHex: String = ""
    @State private var appliedBanner: String?

    private var isAuthKeyValid: Bool {
        guard let data = XiaomiCrypto.parseHex(authKeyHex) else { return false }
        return data.count == 16
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    accountCard
                    devicesCard
                    manualKeyCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(LiquidGlassBackground())
            .navigationTitle("샤오미 계정")
            .sheet(isPresented: $miCloud.isLoginSheetPresented) {
                NavigationStack {
                    MiCloudWebLoginView { userId, cUserId, serviceToken, ssecurity, passToken in
                        miCloud.saveSessionFromWebLogin(
                            userId: userId,
                            cUserId: cUserId,
                            serviceToken: serviceToken,
                            ssecurity: ssecurity,
                            passToken: passToken
                        )
                    }
                    .navigationTitle("MiCloud 로그인")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("닫기") {
                                miCloud.isLoginSheetPresented = false
                            }
                        }
                    }
                }
            }
        }
    }

    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("MiCloud 자동 로그인", systemImage: "person.crop.circle.badge.checkmark")
                    .font(.headline)
                Spacer()
                GlassStatusPill(
                    text: miCloud.isLoggedIn ? "로그인됨" : "미로그인",
                    color: miCloud.isLoggedIn ? .green : .secondary
                )
            }

            Text(miCloud.statusMessage)
                .font(.footnote)
                .foregroundColor(.secondary)

            HStack {
                Text("서버 리전")
                    .font(.subheadline)
                Spacer()
                Picker("서버 리전", selection: Binding(
                    get: { miCloud.region },
                    set: { miCloud.updateRegion($0) }
                )) {
                    ForEach(MiCloudRegion.allCases) { r in
                        Text(r.displayName).tag(r)
                    }
                }
                .pickerStyle(.menu)
            }

            HStack(spacing: 10) {
                if miCloud.isLoggedIn {
                    Button {
                        Task { await miCloud.fetchBoundDevices() }
                    } label: {
                        HStack {
                            if miCloud.isLoading {
                                ProgressView().scaleEffect(0.8)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text("기기 & 키 조회")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .liquidGlassButton(prominent: true)
                    .disabled(miCloud.isLoading)

                    Button("로그아웃", role: .destructive) {
                        miCloud.logout()
                    }
                    .liquidGlassButton(prominent: false)
                } else {
                    Button {
                        miCloud.isLoginSheetPresented = true
                    } label: {
                        Label("샤오미 계정 로그인", systemImage: "arrow.right.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .liquidGlassButton(prominent: true)
                }
            }
        }
        .liquidGlassCard()
    }

    private var devicesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("연동된 기기", systemImage: "applewatch.radiowaves.left.and.right")
                    .font(.headline)
                Spacer()
                Text("\(miCloud.devices.count)대")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
            }

            if let banner = appliedBanner {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(banner)
                        .font(.caption.weight(.medium))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if miCloud.devices.isEmpty {
                Text("로그인 후 '기기 & 키 조회'를 누르면 계정에 등록된 워치와 AuthKey를 불러옵니다. (세션은 Keychain에 안전하게 저장되어 다음 실행 시 자동 로그인됩니다.)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(miCloud.devices) { device in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(device.name)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if device.authKey != nil {
                                GlassStatusPill(text: "AuthKey 있음", color: .green)
                            } else {
                                GlassStatusPill(text: "키 없음", color: .orange)
                            }
                        }
                        if !device.model.isEmpty || !device.mac.isEmpty {
                            Text([device.model, device.mac].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        if let key = device.authKey {
                            Text(key)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Button {
                                authKeyHex = key
                                appliedBanner = "\(device.name)의 AuthKey가 적용되었습니다."
                            } label: {
                                Text("이 기기 AuthKey 적용")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .liquidGlassButton(prominent: true)
                        }
                    }
                    .padding(12)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
        }
        .liquidGlassCard()
    }

    private var manualKeyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("AuthKey 직접 입력", systemImage: "key.fill")
                    .font(.headline)
                Spacer()
                GlassStatusPill(
                    text: isAuthKeyValid ? "유효 (16B)" : "32자리 Hex 필요",
                    color: isAuthKeyValid ? .green : .orange
                )
            }

            TextField("32자리 16진수 AuthKey 입력", text: $authKeyHex)
                .font(.system(.footnote, design: .monospaced))
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .padding(12)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            Text("클라우드 응답에 키가 없거나 이미 추출한 AuthKey가 있다면 여기에 직접 입력할 수 있습니다.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .liquidGlassCard()
    }
}
