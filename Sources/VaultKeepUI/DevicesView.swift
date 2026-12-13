import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import VaultCore
import VaultPlatform
import VaultSync

struct DevicesView: View {
    let model: AppModel

    private enum Sheet: String, Identifiable {
        case host, join, diagnostics
        var id: String { rawValue }
    }

    @State private var sheet: Sheet?
    @State private var pendingUnpair: PairedDevice?

    var body: some View {
        #if os(macOS)
        macBody
            .navigationTitle("Devices & Sync")
            .sheet(item: $sheet) { sheet in
                sheetContent(for: sheet)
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
        #else
        iosBody
        #endif
    }

    @ViewBuilder
    private func sheetContent(for sheet: Sheet) -> some View {
        switch sheet {
        case .host:
            PairingSheet(model: model, mode: .host)
                .privacyCover()
        case .join:
            PairingSheet(model: model, mode: .join)
                .privacyCover()
        case .diagnostics:
            SyncDiagnosticsSheet(model: model)
                .privacyCover()
        }
    }

    private var transportSubtitle: String {
        switch model.sync.transportHealth.status {
        case .active: "Ready for peer-to-peer sync"
        case .degraded: "Local network access needs attention"
        case .stopped: "Sync transport paused"
        }
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: VKSpace.md) {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Devices & Sync")
                        .font(.title2.bold())
                    Text("End-to-end encrypted sync directly over Wi-Fi and Bluetooth. Nothing passes through a server.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: VKSpace.xs) {
                    Button {
                        model.sync.syncNow()
                        model.session.noteActivity()
                    } label: {
                        HStack(spacing: VKSpace.xxs) {
                            if model.sync.isManualSyncing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(model.sync.isManualSyncing ? "Syncing…" : "Sync Now")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.sync.isManualSyncing)

                    Button {
                        sheet = .diagnostics
                    } label: {
                        Label("Diagnostics…", systemImage: "waveform.path.ecg")
                    }
                    .buttonStyle(.bordered)
                }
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
                            .foregroundStyle(VKAccent.matching("rose").accentTextColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .vkCard()
                    }

                    // This Device Card
                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        VKSectionHeader(title: "This Device", systemImage: "laptopcomputer")
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            HStack(spacing: VKSpace.md) {
                                Image(systemName: "laptopcomputer")
                                    .font(.title2)
                                    .foregroundStyle(.tint)
                                    .frame(width: VKSpace.xl + VKSpace.lg, height: VKSpace.xl + VKSpace.lg)
                                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.row))
                                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                                    Text(model.sync.device.name)
                                        .font(.headline)
                                    Text(transportSubtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                TransportHealthBadge(health: model.sync.transportHealth)
                            }
                            if let guidance = model.sync.transportHealth.localNetworkGuidance {
                                Label(guidance, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(VKAccent.matching("amber").accentTextColor)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(VKSpace.sm)
                                    .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: VKRadius.sm)
                                            .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
                                    }
                            }
                        }
                        .vkCard()
                    }

                    // Paired Devices Card
                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        VKSectionHeader(title: "Paired Devices", systemImage: "laptopcomputer.and.iphone")

                        VStack(alignment: .leading, spacing: VKSpace.md) {
                            if model.sync.pairedDevices.isEmpty {
                                VStack(spacing: VKSpace.xs) {
                                    Image(systemName: "arrow.triangle.2.circlepath.circle")
                                        .font(.largeTitle)
                                        .foregroundStyle(.tertiary)
                                    Text("No paired devices yet")
                                        .font(.headline)
                                    Text("Pair your iPhone, iPad, or another Mac to keep your vault automatically in sync whenever VaultKeep is open on both.")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: VKLayout.onboardingCardWidth)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, VKSpace.sm)
                            } else {
                                VStack(spacing: 0) {
                                    ForEach(Array(model.sync.pairedDevices.enumerated()), id: \.element.id) { index, device in
                                        if index > 0 { Divider() }
                                        HStack(spacing: VKSpace.sm) {
                                            DeviceRow(
                                                device: device,
                                                status: model.sync.peers[device.id],
                                                fingerprint: model.sync.fingerprint(for: device)
                                            )
                                            Button("Unpair", role: .destructive) {
                                                pendingUnpair = device
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                        .padding(.vertical, VKSpace.xs)
                                        .contextMenu {
                                            Button("Unpair", systemImage: "minus.circle", role: .destructive) {
                                                pendingUnpair = device
                                            }
                                        }
                                    }
                                }
                            }

                            Divider()

                            HStack(spacing: VKSpace.xs) {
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
                        DeviceRow(
                            device: device,
                            status: model.sync.peers[device.id],
                            fingerprint: model.sync.fingerprint(for: device)
                        )
                            .contextMenu {
                                Button("Unpair", systemImage: "minus.circle", role: .destructive) {
                                    pendingUnpair = device
                                }
                            }
                            .swipeActions {
                                Button("Unpair", role: .destructive) { pendingUnpair = device }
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
                    Button {
                        model.sync.syncNow()
                        model.session.noteActivity()
                    } label: {
                        Label(model.sync.isManualSyncing ? "Syncing…" : "Sync Now",
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(model.sync.isManualSyncing)
                    Button {
                        sheet = .diagnostics
                    } label: {
                        Label("Diagnostics…", systemImage: "waveform.path.ecg")
                    }
                } footer: {
                    Text("Devices sync whenever VaultKeep is open on both. Nothing passes through a server.")
                }
                Section("This device") {
                    LabeledContent("Name", value: model.sync.device.name)
                    LabeledContent("Transport") {
                        TransportHealthBadge(health: model.sync.transportHealth)
                    }
                    if let guidance = model.sync.transportHealth.localNetworkGuidance {
                        Label(guidance, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(VKAccent.matching("amber").accentTextColor)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Devices")
            .sheet(item: $sheet) { sheet in
                sheetContent(for: sheet)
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
        }
    }
}

struct DeviceRow: View {
    let device: PairedDevice
    let status: SyncCoordinator.PeerStatus?
    var fingerprint: String = ""

    private var isConnected: Bool { status?.isConnected == true }

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xxs) {
            HStack(spacing: VKSpace.xs) {
                Circle()
                    .fill(isConnected ? VKAccent.matching("emerald").accentTextColor : Color.secondary)
                    .frame(width: VKSpace.xs, height: VKSpace.xs)
                Text(device.name).font(.headline)
                Spacer()
                Text(isConnected ? "Connected" : "Not nearby")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Group {
                if let lastSync = status?.lastSync {
                    if let status, status.lastRecordsSent > 0 || status.lastRecordsReceived > 0 {
                        Text("Last synced \(lastSync.formatted(.relative(presentation: .named))) · Sent \(status.lastRecordsSent), received \(status.lastRecordsReceived)")
                    } else {
                        Text("Last synced \(lastSync.formatted(.relative(presentation: .named)))")
                    }
                } else {
                    Text("Paired \(device.pairedAt.formatted(date: .abbreviated, time: .omitted)), not synced since this app started")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !fingerprint.isEmpty {
                Label("Verification \(fingerprint)", systemImage: "checkmark.shield")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            if let nextRetryAt = status?.nextRetryAt, !isConnected {
                RetryCountdownLabel(nextRetryAt: nextRetryAt, failures: status?.consecutiveFailures ?? 1)
            }
            if let error = status?.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(VKAccent.matching("rose").accentTextColor)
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
        .onDisappear { model.sync.cancelPairing() }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 580)
        #endif
    }
}

/// Form sections driven by `SyncCoordinator.pairingStatus`: the QR code while hosting, the code entry and
/// scanner while joining, then progress and the outcome.
struct PairingContent: View {
    let model: AppModel
    let mode: PairingMode
    @State private var code = ""
    @State private var showScanner = false
    @State private var copiedCode = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            switch model.sync.pairingStatus {
            case .idle:
                if mode == .join { joinForm } else { startHosting }
            case .hosting(let invite):
                hosting(invite)
            case .joining(let name):
                Section {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text("Connecting to \(name)…")
                    }
                    Button("Cancel", role: .cancel) { model.sync.cancelPairing() }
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
                        model.sync.cancelPairing()
                        if mode == .host { host() }
                    }
                }
            }
        }
        .onAppear {
            if mode == .host, model.sync.pairingStatus == .idle { host() }
        }
        .errorAlert($errorMessage)
    }

    private var startHosting: some View {
        Section {
            Button("Show pairing code", action: host)
        }
    }

    @ViewBuilder
    private func hosting(_ invite: PairingInvite) -> some View {
        Section {
            VStack(spacing: 12) {
                QRCodeView(text: invite.encoded)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = Int(invite.expires.timeIntervalSince(context.date).rounded(.up))
                    if remaining > 0 {
                        Label("Expires in \(Duration.seconds(remaining).formatted(.time(pattern: .minuteSecond)))",
                              systemImage: "clock")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("This code expired.")
                            Spacer()
                            Button("New code", action: host)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        } footer: {
            Text("On the new device, open VaultKeep and choose “Join from another device” (or Devices › Join another device), then scan this code. Each code works once.")
        }
        Section("Or enter the code by hand") {
            Text(invite.encoded)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .padding(.vertical, 2)
            Button {
                model.copy(invite.encoded)
                copiedCode = true
                Task {
                    try? await Task.sleep(for: .seconds(1.8))
                    copiedCode = false
                }
            } label: {
                Label(copiedCode ? "Copied code" : "Copy code",
                      systemImage: copiedCode ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copiedCode ? Color.green : Color.accentColor)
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
        reportingErrors(to: $errorMessage) { try model.sync.beginHosting() }
        model.session.noteActivity()
    }

    private func join(_ text: String) {
        reportingErrors(to: $errorMessage) {
            try model.sync.join(scannedText: text.trimmingCharacters(in: .whitespacesAndNewlines))
            code = ""
        }
        model.session.noteActivity()
    }
}

/// A QR code rendered with Core Image, drawn without smoothing so it stays sharp at any size.
struct QRCodeView: View {
    private let image: CGImage?

    init(text: String) {
        image = Self.render(text)
    }

    var body: some View {
        if let image {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 220, maxHeight: 220)
                .padding(14)
                .background(.white, in: RoundedRectangle(cornerRadius: VKRadius.md))
                .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                .accessibilityLabel("Pairing QR code")
        } else {
            Label("The QR code could not be drawn. Use the code below instead.", systemImage: "exclamationmark.triangle")
        }
    }

    static func render(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
