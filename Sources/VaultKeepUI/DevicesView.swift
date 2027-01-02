import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import VaultCore
import VaultPlatform
import VaultSync

struct DevicesView: View {
    let model: AppModel
    #if os(macOS)
    let onBack: () -> Void
    /// Whether the pairing sheet is open. Leaving the page then would end the pairing.
    @Binding var isPairing: Bool
    #endif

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

    private var problems: [String] {
        var problems: [String] = []
        if let error = model.sync.storageError { problems.append("Pairing data could not be read or saved: \(error)") }
        if model.sync.cannotSearch { problems.append(SyncCoordinator.searchFailed) }
        return problems
    }

    private var syncStateText: String {
        model.sync.isEnabled
            ? "Nearby devices running VaultKeep can find this device."
            : "This device does not show itself to others or look for them."
    }

    var body: some View {
        #if os(macOS)
        macBody
            .sheet(item: $sheet) { sheet in
                PairingSheet(model: model, mode: sheet == .host ? .host : .join)
                    .privacyCover()
            }
            .onChange(of: sheet) { isPairing = sheet != nil }
            .confirmationDialog("Unpair “\(pendingUnpair?.name ?? "")”?",
                                isPresented: Binding(get: { pendingUnpair != nil },
                                                     set: { if !$0 { pendingUnpair = nil } }),
                                titleVisibility: .visible, presenting: pendingUnpair) { device in
                Button("Unpair", role: .destructive) {
                    model.sync.unpair(device.id)
                    model.session.noteActivity()
                }
            } message: { _ in
                Text("The devices stop syncing. Items already on that device stay there.")
            }
        #else
        iosBody
        #endif
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            VKPageHeader(title: VaultTool.devices.title, isExperimental: true, onBack: onBack) {}
            VKPageScroll {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(problems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(VKTextColor.danger)
                            .padding(VKSpace.sm)
                    }
                    VKMetadataRow(label: model.sync.device.name, detail: syncStateText) {
                        Toggle("Sync", isOn: isSyncOn)
                            .toggleStyle(.switch)
                    }
                    if !model.sync.keepsPairings {
                        UnkeptPairingsNote()
                            .padding(.horizontal, VKSpace.sm)
                            .padding(.vertical, VKSpace.inset)
                    }
                    VKRowDivider()
                    if model.sync.pairedDevices.isEmpty {
                        VKMessage(title: "No paired devices yet",
                                  message: "Turn on sync, then pair your iPhone, iPad or another Mac. They sync whenever VaultKeep is open on both.",
                                  systemImage: VaultTool.devices.systemImage)
                            .frame(maxWidth: .infinity)
                            .padding(.top, VKSpace.xxl)
                    }
                    ForEach(model.sync.pairedDevices, id: \.id) { device in
                        HStack(spacing: VKSpace.sm) {
                            DeviceRow(device: device, status: model.sync.peers[device.id], isSyncOn: model.sync.isEnabled)
                            VKIconButton(title: "Unpair \(device.name)", systemImage: "minus.circle") {
                                pendingUnpair = device
                            }
                        }
                        .padding(.leading, VKSpace.sm)
                        .padding(.trailing, VKSpace.inset)
                        .padding(.vertical, VKSpace.inset)
                        .vkHoverFill(cornerRadius: VKRadius.md)
                        .contextMenu {
                            Button("Unpair", systemImage: "minus.circle", role: .destructive) { pendingUnpair = device }
                        }
                    }
                }
                .padding(VKSpace.inset)
                .vkPageWidth()
            }
            .vkBelowHeader()
            VKActionBar(actions: [
                VKAction(title: "Pair a New Device", systemImage: "qrcode", isEnabled: model.sync.isEnabled,
                         perform: { sheet = .host }),
                VKAction(title: "Join Another Device", systemImage: "qrcode.viewfinder", isEnabled: model.sync.isEnabled,
                         perform: { sheet = .join }),
            ]) {
                VKBarTitle(title: "End-to-end encrypted, no server", systemImage: "lock.fill")
            }
        }
    }
    #endif

    private var iosBody: some View {
        NavigationStack {
            Form {
                if !problems.isEmpty {
                    Section {
                        ForEach(problems, id: \.self) { problem in
                            Label(problem, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(VKTextColor.danger)
                        }
                    }
                }
                Section {
                    Toggle("Sync", isOn: isSyncOn)
                    if !model.sync.keepsPairings { UnkeptPairingsNote() }
                } header: {
                    HStack(spacing: VKSpace.xs) {
                        Text("Device sync").accessibilityAddTraits(.isHeader)
                        ExperimentalPill()
                    }
                } footer: {
                    Text(syncStateText)
                        .vkFooter()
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
                        .vkFooter()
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
                Text("The devices stop syncing. Items already on that device stay there.")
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
        HStack(alignment: .firstTextBaseline, spacing: VKSpace.xs) {
            // A symbol, which stays centered on the line of the name at every text size.
            Image(systemName: "circle.fill")
                .font(.headline)
                .imageScale(.small)
                .foregroundStyle(isSyncOn && status?.isConnected == true ? Color.green : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                HStack(alignment: .firstTextBaseline) {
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
                        .foregroundStyle(VKTextColor.danger)
                }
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
                    HStack(spacing: VKSpace.sm) {
                        ProgressView().controlSize(.small)
                        Text("Connecting to \(name)…")
                    }
                    Button("Cancel", role: .cancel) { model.sync.cancelPairing() }
                } footer: {
                    Text("Keep VaultKeep open on both devices, close to each other or on the same Wi-Fi.")
                        .vkFooter()
                }
            case .paired(let name):
                Section {
                    Label(Self.pairedText(name), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(VKTextColor.success)
                }
            case .failed(let message):
                Section {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(VKTextColor.danger)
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
        .onChange(of: model.sync.pairingStatus) {
            switch model.sync.pairingStatus {
            case .paired(let name): announce(Self.pairedText(name))
            case .failed(let message): announce(message)
            case .idle, .hosting, .joining: break
            }
        }
        .onChange(of: model.sync.hasMetOtherVersion) { _, met in
            if met { announce(SyncCoordinator.differentVersions) }
        }
        .errorAlert($errorMessage)
    }

    private static func pairedText(_ name: String) -> String {
        "Paired with \(name). Your vault now syncs between the two devices."
    }

    private var startHosting: some View {
        Section {
            Button("Show pairing code", action: host)
        }
    }

    @ViewBuilder
    private func hosting(_ invite: PairingInvite) -> some View {
        if model.sync.hasMetOtherVersion {
            Section {
                Label(SyncCoordinator.differentVersions, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(VKTextColor.warning)
            }
        }
        Section {
            VStack(spacing: VKSpace.sm) {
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
            .padding(.vertical, VKSpace.inset)
        } footer: {
            Text("On the new device, open VaultKeep and choose “Join from another device” (or turn on sync in Devices & Sync, called Devices on iPhone and iPad, and choose “Join another device”), then scan this code. Each code works once.")
                .vkFooter()
        }
        Section("Or enter the code by hand") {
            Text(invite.encoded)
                .font(.caption.monospaced())
                .padding(.vertical, VKSpace.hair)
            Button {
                copiedCode = model.copy(invite.encoded)
                Task {
                    try? await Task.sleep(for: .seconds(1.8))
                    copiedCode = false
                }
            } label: {
                Label(copiedCode ? "Copied code" : "Copy code",
                      systemImage: copiedCode ? "checkmark" : "document.on.document")
                    .foregroundStyle(copiedCode ? VKTextColor.success : Color.accentColor)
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
            TextField("Pairing code", text: $code, prompt: Text(verbatim: "vaultkeep-pair:…"), axis: .vertical)
                .labelsHidden()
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
                .vkFooter()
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
    private let label: String

    init(text: String, label: String = "Pairing QR code") {
        self.label = label
        image = Self.render(text)
    }

    var body: some View {
        if let image {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 220, maxHeight: 220)
                .padding(VKSpace.md)
                .background(.white, in: RoundedRectangle(cornerRadius: VKRadius.md))
                .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                .accessibilityLabel(label)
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
