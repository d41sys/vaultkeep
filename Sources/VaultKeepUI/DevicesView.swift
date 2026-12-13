import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import VaultCore
import VaultPlatform
import VaultSync

struct DevicesView: View {
    let model: AppModel

    private enum Sheet: String, Identifiable {
        case host, join
        var id: String { rawValue }
    }

    @Environment(\.vkAccent) private var accent
    @State private var sheet: Sheet?
    @State private var pendingUnpair: PairedDevice?

    private var isVaultLocked: Bool {
        if case .locked = model.session.state { true } else { false }
    }

    var body: some View {
        Group {
            #if os(macOS)
            macBody
                .navigationTitle("Devices & Sync")
            #else
            iosBody
            #endif
        }
        .sheet(item: $sheet) { sheet in
            PairingSheet(model: model, mode: sheet == .host ? .host : .join)
                .privacyCover()
        }
        .confirmationDialog("Unpair “\(pendingUnpair?.name ?? "")”?",
                            isPresented: Binding(get: { pendingUnpair != nil },
                                                 set: { if !$0 { pendingUnpair = nil } }),
                            titleVisibility: .visible, presenting: pendingUnpair) { device in
            Button("Unpair", role: .destructive) {
                model.sync.unpair(device.id)
                model.session.noteActivity()
            }
        } message: { _ in
            Text("The devices stop syncing. Logins already on that device stay there.")
        }
        .onChange(of: isVaultLocked) { _, locked in
            if locked {
                if sheet == .host { sheet = nil }
                pendingUnpair = nil
            }
        }
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Devices & Sync")
                        .font(.title2.bold())
                    Text("End-to-end encrypted sync directly over Wi-Fi and Bluetooth. Nothing passes through a server.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, VKSpace.xl)
            .padding(.vertical, VKSpace.md)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.lg) {
                    if let storageError = model.sync.storageError {
                        Label("Pairing data could not be read or saved: \(storageError)",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .vkCard()
                    }

                    // This Device Card
                    VStack(alignment: .leading, spacing: VKSpace.sm) {
                        VKSectionHeader(title: "This Device", systemImage: "laptopcomputer")
                        HStack(spacing: VKSpace.md) {
                            Image(systemName: "laptopcomputer")
                                .font(.title2)
                                .foregroundStyle(.tint)
                                .frame(width: VKLayout.deviceBadgeSize, height: VKLayout.deviceBadgeSize)
                                .background(accent.swatchColor.opacity(0.12),
                                            in: RoundedRectangle(cornerRadius: VKRadius.row))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                                Text(model.sync.device.name)
                                    .font(.headline)
                                Text("Ready for peer-to-peer sync")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            HStack(spacing: VKSpace.xs) {
                                Circle()
                                    .fill(.green)
                                    .frame(width: VKLayout.statusDotSize, height: VKLayout.statusDotSize)
                                    .accessibilityHidden(true)
                                Text("Active")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, VKSpace.sm)
                            .padding(.vertical, VKSpace.xxs)
                            .background(VKSurface.subtle, in: Capsule())
                            .accessibilityElement(children: .combine)
                        }
                        .vkCard()
                    }

                    // Paired Devices Card
                    VStack(alignment: .leading, spacing: VKSpace.sm) {
                        VKSectionHeader(title: "Paired Devices", systemImage: "laptopcomputer.and.iphone")

                        VStack(alignment: .leading, spacing: VKSpace.md) {
                            if model.sync.pairedDevices.isEmpty {
                                VStack(spacing: VKSpace.sm) {
                                    Image(systemName: "arrow.triangle.2.circlepath.circle")
                                        .font(.system(size: VKLayout.emptyStateIconSize, weight: .light))
                                        .foregroundStyle(.tertiary)
                                        .accessibilityHidden(true)
                                    Text("No paired devices yet")
                                        .font(.headline)
                                    Text("Pair your iPhone, iPad, or another Mac to keep your vault automatically in sync whenever VaultKeep is open on both.")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: VKLayout.emptyStateMaxWidth)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, VKSpace.sm)
                            } else {
                                VStack(spacing: 0) {
                                    ForEach(Array(model.sync.pairedDevices.enumerated()), id: \.element.id) { index, device in
                                        if index > 0 { Divider() }
                                        HStack(spacing: VKSpace.sm) {
                                            DeviceRow(device: device, status: model.sync.peers[device.id])
                                            Button("Unpair", role: .destructive) {
                                                pendingUnpair = device
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .accessibilityLabel("Unpair \(device.name)")
                                        }
                                        .padding(.vertical, VKSpace.xs)
                                        .contextMenu {
                                            Button("Unpair", systemImage: "minus.circle", role: .destructive) {
                                                pendingUnpair = device
                                            }
                                            .accessibilityLabel("Unpair \(device.name)")
                                        }
                                    }
                                }
                            }

                            Divider()

                            HStack(spacing: VKSpace.sm) {
                                Button {
                                    sheet = .host
                                } label: {
                                    Label("Pair a new device", systemImage: "qrcode")
                                }
                                .buttonStyle(.borderedProminent)

                                Button {
                                    sheet = .join
                                } label: {
                                    Label("Join another device", systemImage: "qrcode.viewfinder")
                                }
                                .buttonStyle(.bordered)

                                Spacer()
                            }
                        }
                        .vkCard()
                    }
                }
                .padding(VKSpace.xl)
                .frame(maxWidth: VKLayout.detailMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
    }
    #endif

    private var iosBody: some View {
        NavigationStack {
            Form {
                if let storageError = model.sync.storageError {
                    Section {
                        Label("Pairing data could not be read or saved: \(storageError)",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    if model.sync.pairedDevices.isEmpty {
                        Text("No devices yet. Pair one to keep your vault in sync, directly over Wi-Fi or Bluetooth.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.sync.pairedDevices, id: \.id) { device in
                        DeviceRow(device: device, status: model.sync.peers[device.id])
                            .contextMenu {
                                Button("Unpair", systemImage: "minus.circle", role: .destructive) {
                                    pendingUnpair = device
                                }
                                .accessibilityLabel("Unpair \(device.name)")
                            }
                            .swipeActions {
                                Button("Unpair", role: .destructive) { pendingUnpair = device }
                                    .accessibilityLabel("Unpair \(device.name)")
                            }
                    }
                } header: {
                    Text("Paired devices")
                }
                Section {
                    Button {
                        sheet = .host
                    } label: {
                        Label("Pair a new device", systemImage: "qrcode")
                    }
                    Button {
                        sheet = .join
                    } label: {
                        Label("Join another device", systemImage: "qrcode.viewfinder")
                    }
                } footer: {
                    Text("Devices sync whenever VaultKeep is open on both. Nothing passes through a server.")
                }
                Section("This device") {
                    LabeledContent("Name", value: model.sync.device.name)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Devices")
        }
    }
}

struct DeviceRow: View {
    let device: PairedDevice
    let status: SyncCoordinator.PeerStatus?

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xxs) {
            HStack {
                Circle()
                    .fill(status?.isConnected == true ? Color.green : Color.secondary)
                    .frame(width: VKLayout.statusDotSize, height: VKLayout.statusDotSize)
                    .accessibilityHidden(true)
                Text(device.name).font(.headline)
                Spacer()
                Text(status?.isConnected == true ? "Connected" : "Not nearby")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Group {
                if let lastSync = status?.lastSync {
                    Text("Last synced \(lastSync.formatted(.relative(presentation: .named)))")
                } else {
                    Text("Paired \(device.pairedAt.formatted(date: .abbreviated, time: .omitted)), not synced since this app started")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let error = status?.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

enum PairingMode { case host, join }

struct PairingSheet: View {
    let model: AppModel
    let mode: PairingMode
    @Environment(\.dismiss) private var dismiss

    private var isVaultLocked: Bool {
        if case .locked = model.session.state { true } else { false }
    }

    var body: some View {
        NavigationStack {
            Form {
                PairingContent(model: model, mode: mode)
            }
            .formStyle(.grouped)
            .navigationTitle(mode == .host ? "Pair a new device" : "Join another device")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onChange(of: isVaultLocked) { _, locked in
            if locked && mode == .host {
                dismiss()
            }
        }
        .onDisappear { model.sync.cancelPairing() }
        #if os(macOS)
        .frame(minWidth: VKLayout.pairingSheetMinWidth, minHeight: VKLayout.pairingSheetMinHeight)
        #endif
    }
}

/// Form sections driven by `SyncCoordinator.pairingStatus`: the QR code while hosting, the code entry and
/// scanner while joining, then progress and the outcome.
struct PairingContent: View {
    let model: AppModel
    let mode: PairingMode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var code = ""
    @State private var showScanner = false
    @State private var isInviteExpired = false
    @State private var errorMessage: String?

    private var isVaultLocked: Bool {
        if case .locked = model.session.state { true } else { false }
    }

    var body: some View {
        Group {
            switch model.sync.pairingStatus {
            case .idle:
                if mode == .join { joinForm } else { startHosting }
            case .hosting(let invite):
                hosting(invite)
            case .joining(let name):
                Section {
                    HStack(spacing: VKSpace.sm) {
                        ProgressView().controlSize(.small)
                        Text("Connecting to \(name)…")
                    }
                    Button("Cancel", role: .cancel) { cancelPairing() }
                } footer: {
                    Text("Keep VaultKeep open on both devices, close to each other or on the same Wi-Fi.")
                }
            case .paired(let name):
                Section {
                    Label("Paired with \(name). Your vault now syncs between the two devices.",
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            case .failed(let message):
                Section {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Button("Try again") {
                        cancelPairing()
                        if mode == .host { host() }
                    }
                }
            }
        }
        .onAppear {
            if mode == .host, model.sync.pairingStatus == .idle { host() }
        }
        .onDisappear {
            code = ""
            showScanner = false
            isInviteExpired = false
        }
        .onChange(of: isVaultLocked) { _, locked in
            if locked {
                code = ""
                showScanner = false
            }
        }
        .onChange(of: errorMessage) { oldValue, newValue in
            if oldValue != nil, newValue == nil {
                code = ""
            }
        }
        .errorAlert($errorMessage)
    }

    private var startHosting: some View {
        Section {
            Button("Show pairing code", action: host)
        }
    }

    private var expiredInviteView: some View {
        VStack(spacing: VKSpace.sm) {
            Image(systemName: "clock.badge.exclamationmark")
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("This pairing code expired.")
                .font(.headline)
            Text("Generate a new code to pair your device.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("New code", action: host)
                .buttonStyle(.borderedProminent)
        }
        .padding(.vertical, VKSpace.xs)
    }

    @ViewBuilder
    private func hosting(_ invite: PairingInvite) -> some View {
        let expired = isInviteExpired || Date() >= invite.expires
        Section {
            VStack(spacing: VKSpace.sm) {
                if expired {
                    expiredInviteView
                } else {
                    QRCodeView(text: invite.encoded)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = Int(invite.expires.timeIntervalSince(context.date).rounded(.up))
                        if isInviteExpired || context.date >= invite.expires || remaining <= 0 {
                            expiredInviteView
                        } else {
                            Label("Expires in \(Duration.seconds(remaining).formatted(.time(pattern: .minuteSecond)))",
                                  systemImage: "clock")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText(countsDown: true))
                                .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: remaining)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, VKSpace.xs)
        } footer: {
            if !expired {
                Text("On the new device, open VaultKeep and choose “Join from another device” (or Devices › Join another device), then scan this code. Each code works once.")
            }
        }
        .task(id: invite.encoded) {
            if Date() >= invite.expires {
                isInviteExpired = true
                return
            }
            isInviteExpired = false
            let remaining = invite.expires.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            if !Task.isCancelled {
                isInviteExpired = true
            }
        }

        if !expired {
            Section("Or enter the code by hand") {
                Text(invite.encoded)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .padding(.vertical, VKSpace.xxs)
                CopyActionPill(title: "Copy code", systemImage: "document.on.document") {
                    model.copy(invite.encoded)
                }
                .id(invite.encoded)
            }
        }
    }

    @ViewBuilder
    private var joinForm: some View {
        #if os(iOS)
        Section {
            Button {
                showScanner = true
            } label: {
                Label("Scan QR code", systemImage: "qrcode.viewfinder")
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { scanned in
                    showScanner = false
                    join(scanned)
                }
                .privacyCover()
            }
        }
        #endif
        Section {
            TextField("vaultkeep-pair:…", text: $code, axis: .vertical)
                .font(.body.monospaced())
                .plainTextEntry()
                .lineLimit(1...4)
            HStack {
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in code = strings.first ?? "" }
                }
                Spacer()
                Button("Join") { join(code) }
                    .buttonStyle(.borderedProminent)
                    .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            Text("Pairing code")
        } footer: {
            Text("Copy the code shown under the QR code on the other device and paste it here.")
        }
    }

    private func host() {
        reportingErrors(to: $errorMessage) {
            try model.sync.beginHosting()
            isInviteExpired = false
        }
        model.session.noteActivity()
    }

    private func join(_ text: String) {
        reportingErrors(to: $errorMessage) {
            try model.sync.join(scannedText: text.trimmingCharacters(in: .whitespacesAndNewlines))
            code = ""
        }
        model.session.noteActivity()
    }

    private func cancelPairing() {
        code = ""
        model.sync.cancelPairing()
    }
}

/// A QR code rendered with Core Image, drawn without smoothing so it stays sharp at any size.
struct QRCodeView: View {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let qrScale: CGFloat = 8

    let text: String
    @State private var renderedImage: CGImage?

    init(text: String) {
        self.text = text
        _renderedImage = State(initialValue: Self.render(text))
    }

    var body: some View {
        Group {
            if let renderedImage {
                Image(renderedImage, scale: 1, label: Text("Pairing QR code"))
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: VKLayout.pairingQRSize, maxHeight: VKLayout.pairingQRSize)
                    .padding(VKSpace.md)
                    // Physical QR scanners require a high-contrast white quiet zone even in Dark Mode.
                    .background(.white, in: RoundedRectangle(cornerRadius: VKRadius.md))
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.md)
                            .strokeBorder(VKSurface.hairline, lineWidth: 1)
                    }
            } else {
                Label("The QR code could not be drawn. Use the code below instead.",
                      systemImage: "exclamationmark.triangle")
            }
        }
        .onChange(of: text) { _, newText in
            renderedImage = Self.render(newText)
        }
    }

    static func render(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(
            by: CGAffineTransform(scaleX: Self.qrScale, y: Self.qrScale)
        ) else { return nil }
        return Self.context.createCGImage(output, from: output.extent)
    }
}
