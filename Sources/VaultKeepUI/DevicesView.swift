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

    @State private var sheet: Sheet?
    @State private var pendingUnpair: PairedDevice?

    private var isSyncOn: Binding<Bool> {
        Binding(get: { model.sync.isEnabled }, set: {
            model.sync.isEnabled = $0
            model.session.noteActivity()
        })
    }

    private var syncStateText: String {
        model.sync.isEnabled
            ? "Nearby devices running VaultKeep can find this device."
            : "This device does not show itself to others or look for them."
    }

    var body: some View {
        #if os(macOS)
        macBody
            .navigationTitle("Devices & Sync")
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
        #else
        iosBody
        #endif
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: VKSpace.xs) {
                        Text("Devices & Sync")
                            .font(.title2.bold())
                        ExperimentalPill()
                    }
                    Text("End-to-end encrypted sync directly between your devices nearby. Nothing passes through a server.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let storageError = model.sync.storageError {
                        Label("Pairing data could not be read or saved: \(storageError)",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .vkCard()
                    }

                    // This Device Card
                    VStack(alignment: .leading, spacing: 10) {
                        VKSectionHeader(title: "This Device", systemImage: "laptopcomputer")
                        HStack(spacing: 14) {
                            Image(systemName: "laptopcomputer")
                                .font(.title2)
                                .foregroundStyle(.tint)
                                .frame(width: 44, height: 44)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: VKRadius.row))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.sync.device.name)
                                    .font(.headline)
                                Text(syncStateText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("Sync", isOn: isSyncOn)
                                .toggleStyle(.switch)
                        }
                        .vkCard()
                        if !model.sync.keepsPairings { UnkeptPairingsNote() }
                    }

                    // Paired Devices Card
                    VStack(alignment: .leading, spacing: 10) {
                        VKSectionHeader(title: "Paired Devices", systemImage: "laptopcomputer.and.iphone")

                        VStack(alignment: .leading, spacing: 14) {
                            if model.sync.pairedDevices.isEmpty {
                                VStack(spacing: 10) {
                                    Image(systemName: "arrow.triangle.2.circlepath.circle")
                                        .font(.system(size: 32, weight: .light))
                                        .foregroundStyle(.tertiary)
                                    Text("No paired devices yet")
                                        .font(.headline)
                                    Text("Turn on sync and pair your iPhone, iPad, or another Mac to keep your vault in sync whenever VaultKeep is open on both.")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: 420)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                            } else {
                                VStack(spacing: 0) {
                                    ForEach(Array(model.sync.pairedDevices.enumerated()), id: \.element.id) { index, device in
                                        if index > 0 { Divider() }
                                        HStack(spacing: 12) {
                                            DeviceRow(device: device, status: model.sync.peers[device.id],
                                                      isSyncOn: model.sync.isEnabled)
                                            Button("Unpair", role: .destructive) {
                                                pendingUnpair = device
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                        .padding(.vertical, 8)
                                        .contextMenu {
                                            Button("Unpair", systemImage: "minus.circle", role: .destructive) {
                                                pendingUnpair = device
                                            }
                                        }
                                    }
                                }
                            }

                            Divider()

                            HStack(spacing: 10) {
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
                            .disabled(!model.sync.isEnabled)
                        }
                        .vkCard()
                    }
                }
                .padding(24)
                .frame(maxWidth: 680, alignment: .leading)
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
                    Toggle("Sync", isOn: isSyncOn)
                    if !model.sync.keepsPairings { UnkeptPairingsNote() }
                } header: {
                    HStack(spacing: VKSpace.xs) {
                        Text("Device sync")
                        ExperimentalPill()
                    }
                } footer: {
                    Text(syncStateText)
                }
                Section {
                    if model.sync.pairedDevices.isEmpty {
                        Text("No devices yet. Pair one to keep your vault in sync, directly over Wi-Fi or Bluetooth.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.sync.pairedDevices, id: \.id) { device in
                        DeviceRow(device: device, status: model.sync.peers[device.id], isSyncOn: model.sync.isEnabled)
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
                } footer: {
                    Text("With sync on, devices sync whenever VaultKeep is open on both. Nothing passes through a server.")
                }
                .disabled(!model.sync.isEnabled)
                Section("This device") {
                    LabeledContent("Name", value: model.sync.device.name)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Devices")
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
        }
    }
}

/// Shown when `SyncCoordinator.keepsPairings` is false.
struct UnkeptPairingsNote: View {
    var body: some View {
        Label("This build is not signed, so the system does not let it store pairings. They last until VaultKeep quits.",
              systemImage: "info.circle")
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

struct DeviceRow: View {
    let device: PairedDevice
    let status: SyncCoordinator.PeerStatus?
    let isSyncOn: Bool

    private var connectionText: String {
        guard isSyncOn else { return "Sync is off" }
        return status?.isConnected == true ? "Connected" : "Not nearby"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle()
                    .fill(isSyncOn && status?.isConnected == true ? Color.green : Color.secondary)
                    .frame(width: 8, height: 8)
                Text(device.name).font(.headline)
                Spacer()
                Text(connectionText)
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
            Text("On the new device, open VaultKeep and choose “Join from another device” (or turn on sync in Devices and choose “Join another device”), then scan this code. Each code works once.")
        }
        Section("Or enter the code by hand") {
            Text(invite.encoded)
                .font(.caption.monospaced())
                .padding(.vertical, 2)
            Button {
                guard model.copy(invite.encoded) else { return }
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
            Text("Enter the code shown under the QR code on the other device. A code copied there stays on that device.")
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
