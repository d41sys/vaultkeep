#if os(macOS)
import SwiftUI
import VaultCore

/// An item for a wireless network, shown as a QR code.
struct WiFiItem: Identifiable {
    let id: UUID
    let title: String
    let network: WiFiNetwork

    init?(_ item: Credential) {
        guard let network = WiFiNetwork(of: item) else { return nil }
        self.network = network
        id = item.id
        title = item.displayTitle
    }
}

/// A sheet with the QR code of a network, for a guest's phone. The name can be corrected here, as a login may have the
/// username of the router instead.
struct WiFiCodeView: View {
    let item: WiFiItem
    /// Empties the sheet at once, before the system has moved it away.
    let isLocked: Bool
    let onActivity: () -> Void
    /// Saves the name in the item. Returns whether that went well.
    let onSaveName: (String) -> Bool
    @State private var name: String
    @State private var savedName: String
    @FocusState private var isNaming: Bool
    @Environment(\.dismiss) private var dismiss

    init(item: WiFiItem, isLocked: Bool, onActivity: @escaping () -> Void, onSaveName: @escaping (String) -> Bool) {
        self.item = item
        self.isLocked = isLocked
        self.onActivity = onActivity
        self.onSaveName = onSaveName
        _name = State(initialValue: item.network.name)
        _savedName = State(initialValue: item.network.name)
    }

    private var network: WiFiNetwork {
        WiFiNetwork(name: name, password: item.network.password, security: item.network.security)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: VKSpace.md) {
                VStack(alignment: .leading, spacing: VKSpace.hair) {
                    Text("Join the Wi-Fi")
                        .font(.title3.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(item.title)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                code
                    .frame(width: VKLayout.wifiCode, height: VKLayout.wifiCode)
                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    LabeledContent("Network") {
                        TextField("Network", text: $name, prompt: Text("Name of the network"))
                            .labelsHidden()
                            .vkField("Name of the network")
                            .autocorrectionDisabled()
                            .focused($isNaming)
                    }
                    LabeledContent("Security", value: security)
                    if let note {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(VKSpace.lg)
            VKActionBar(actions: actions) {
                VKBarTitle(title: "Scan it with the camera", systemImage: LoginCommand.showWiFi.systemImage)
            }
        }
        .frame(width: VKLayout.wifiWidth)
        .onAppear { isNaming = name.isEmpty }
        .onChange(of: name, onActivity)
    }

    @ViewBuilder private var code: some View {
        if isLocked {
            Color.clear
        } else if WiFiNetwork.isName(name) {
            QRCodeView(text: network.text, label: "QR code for the network \(name)")
        } else {
            RoundedRectangle(cornerRadius: VKRadius.md)
                .fill(VKSurface.subtle)
                .overlay {
                    Image(systemName: LoginCommand.showWiFi.systemImage)
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
                .accessibilityHidden(true)
        }
    }

    private var security: String {
        switch item.network.security {
        case .open: "None"
        case .wep: "WEP"
        case .wpa: "WPA"
        }
    }

    private var note: String? {
        if name.isEmpty { return "Type the name of the network, as phones show it." }
        if !WiFiNetwork.isName(name) { return "This name is too long for a network." }
        if !network.hasPossiblePassword {
            let rule = network.security == .wep ? "A WEP key has 5 or 13 letters, digits and signs, or 10 or 26 hexadecimal digits."
                : "A Wi-Fi password has 8 to 63 letters, digits and signs."
            return "\(rule) This one may be for the settings of the router."
        }
        return nil
    }

    private var actions: [VKAction] {
        var actions = [VKAction(title: "Close", systemImage: "xmark", shortcut: .cancelAction) { dismiss() }]
        if WiFiNetwork.isName(name), name != savedName {
            actions.append(VKAction(title: "Save Name", systemImage: "square.and.arrow.down", shortcut: .init("s", modifiers: .command)) {
                if onSaveName(name) { savedName = name }
            })
        }
        return actions
    }
}
#endif
