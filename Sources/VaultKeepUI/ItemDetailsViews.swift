import SwiftUI
import VaultCore

// MARK: - Shared Detail Row Helpers

private struct PlainDetailRow: View {
    let label: String
    let value: String
    let copyLabel: String
    var monospaced: Bool = false
    let onCopy: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: VKSpace.sm) {
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(monospaced ? .body.monospaced() : .body)
                    .textSelection(.enabled)
            }
            Spacer(minLength: VKSpace.xs)
            CopyFeedbackButton(label: copyLabel, action: onCopy)
        }
        .padding(.vertical, VKSpace.sm)
    }
}

private struct SecretDetailRow: View {
    let label: String
    let value: String
    let copyLabel: String
    @Binding var revealed: Bool
    var showStrengthMeter: Bool = false
    let onActivity: () -> Void
    let onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            HStack(alignment: .center, spacing: VKSpace.sm) {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    SecretText(value: value, revealed: revealed)
                }
                Spacer(minLength: VKSpace.xs)
                Button {
                    revealed.toggle()
                    onActivity()
                } label: {
                    Label(revealed ? "Hide \(copyLabel)" : "Show \(copyLabel)",
                          systemImage: revealed ? "eye.slash" : "eye")
                        .labelStyle(.iconOnly)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .vkHoverFill(cornerRadius: VKRadius.xs)
                .help(revealed ? "Hide \(copyLabel)" : "Show \(copyLabel)")

                CopyFeedbackButton(label: copyLabel, action: onCopy)
            }

            if showStrengthMeter && revealed {
                StrengthMeter(password: value)
            }
        }
        .padding(.vertical, VKSpace.sm)
    }
}

// MARK: - Item Kind & Expiry Badges

struct ItemKindPill: View {
    let kind: ItemKind

    var body: some View {
        Label(kind.displayName, systemImage: kind.systemImage)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, VKSpace.xs)
            .padding(.vertical, VKSpace.xxs)
            .background(VKSurface.subtle, in: Capsule())
            .overlay {
                Capsule().strokeBorder(VKSurface.hairline, lineWidth: 1)
            }
    }
}

struct ExpiryBadgeView: View {
    let expiresAt: Date
    var now: Date = Date()

    private var status: ExpiryStatus {
        ExpiryStatus.evaluate(expiresAt, now: now)
    }

    private var labelText: String {
        switch status {
        case .expired(let days):
            if days == 0 { return "Expired today" }
            return days == 1 ? "Expired 1 day ago" : "Expired \(days) days ago"
        case .expiringSoon(let days):
            return days == 1 ? "Expires in 1 day" : "Expires in \(days) days"
        case .valid:
            return "Expires \(expiresAt.formatted(date: .abbreviated, time: .omitted))"
        }
    }

    private var symbol: String {
        switch status {
        case .expired: "exclamationmark.triangle.fill"
        case .expiringSoon: "calendar.badge.exclamationmark"
        case .valid: "calendar"
        }
    }

    var body: some View {
        let needsAttention = status.needsAttention
        Label(labelText, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(needsAttention ? .primary : .secondary)
            .padding(.horizontal, VKSpace.xs)
            .padding(.vertical, VKSpace.xxs)
            .background(needsAttention ? VKSurface.warningFill : VKSurface.subtle, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(needsAttention ? VKSurface.warningBorder : VKSurface.hairline, lineWidth: 1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(labelText)
    }
}

struct ExpiryReminderBanner: View {
    let summary: ExpirySummary
    var onReview: (() -> Void)?
    let onDismiss: () -> Void

    private var titleText: String {
        if summary.expiredCount > 0 && summary.expiringSoonCount > 0 {
            return "\(summary.expiredCount) expired, \(summary.expiringSoonCount) expiring soon"
        } else if summary.expiredCount > 0 {
            return summary.expiredCount == 1
                ? "1 item has expired"
                : "\(summary.expiredCount) items have expired"
        } else {
            return summary.expiringSoonCount == 1
                ? "1 item expires within 30 days"
                : "\(summary.expiringSoonCount) items expire within 30 days"
        }
    }

    var body: some View {
        if summary.hasAttentionItems {
            HStack(spacing: VKSpace.xs) {
                Image(systemName: summary.expiredCount > 0 ? "exclamationmark.triangle.fill" : "calendar.badge.exclamationmark")
                    .font(.callout)
                    .foregroundStyle(.primary)

                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(titleText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }

                Spacer(minLength: VKSpace.xxs)

                if let onReview {
                    Button("Review", action: onReview)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                Button("Dismiss reminder", systemImage: "xmark") {
                    onDismiss()
                }
                .labelStyle(.iconOnly)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                .contentShape(Rectangle())
                .buttonStyle(.borderless)
                .vkHoverFill(cornerRadius: VKRadius.xs)
                .help("Dismiss expiry reminder")
            }
            .padding(VKSpace.sm)
            .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.md))
            .overlay {
                RoundedRectangle(cornerRadius: VKRadius.md)
                    .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
            }
        }
    }
}

// MARK: - Wi-Fi Detail & QR Code Cards

struct WiFiDetailCard: View {
    let details: WiFiDetails
    let password: String
    let onActivity: () -> Void
    let onCopy: (String) -> Void

    @State private var revealPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Wi-Fi Network", systemImage: "wifi")

            VStack(alignment: .leading, spacing: 0) {
                if !details.ssid.isEmpty {
                    PlainDetailRow(
                        label: "Network Name (SSID)",
                        value: details.ssid,
                        copyLabel: "network name"
                    ) { onCopy(details.ssid) }
                    Divider()
                }

                HStack(alignment: .center, spacing: VKSpace.sm) {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Security")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(details.security.displayName)
                            .font(.body)
                    }
                    Spacer()
                    if details.hidden {
                        Text("Hidden Network")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, VKSpace.xs)
                            .padding(.vertical, VKSpace.xxs)
                            .background(VKSurface.subtle, in: Capsule())
                    }
                }
                .padding(.vertical, VKSpace.sm)

                if !password.isEmpty {
                    Divider()
                    SecretDetailRow(
                        label: "Wi-Fi Password",
                        value: password,
                        copyLabel: "Wi-Fi password",
                        revealed: $revealPassword,
                        showStrengthMeter: true,
                        onActivity: onActivity
                    ) { onCopy(password) }
                }
            }
            .padding(.horizontal, VKSpace.md)
            .padding(.vertical, VKSpace.xxs)
            .vkCard(padding: 0)
        }
    }
}

/// Renders a scannable Wi-Fi QR code via `QRCodeView.render(_:)` behind an explicit reveal toggle.
struct WiFiQRCard: View {
    let details: WiFiDetails
    let password: String
    let onActivity: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showQR = false

    private static let qrCanvasColor: Color = .vkDynamic(
        light: (1.0, 1.0, 1.0, 1.0),
        dark: (0.98, 0.98, 0.98, 1.0),
        highContrastLight: (1.0, 1.0, 1.0, 1.0),
        highContrastDark: (1.0, 1.0, 1.0, 1.0)
    )

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Wi-Fi QR Code", systemImage: "qrcode")

            VStack(alignment: .leading, spacing: VKSpace.md) {
                HStack(spacing: VKSpace.sm) {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text("Join with camera")
                            .font(.body.weight(.medium))
                        Text("Reveal a QR code containing the network name and passphrase for quick device setup.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: VKSpace.xs)
                    Button {
                        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                            showQR.toggle()
                        }
                        onActivity()
                    } label: {
                        Label(
                            showQR ? "Hide Wi-Fi QR Code" : "Show Wi-Fi QR Code",
                            systemImage: showQR ? "eye.slash" : "qrcode"
                        )
                    }
                    .buttonStyle(.bordered)
                }

                if showQR {
                    let payload = WiFiQRCode.payload(for: details, password: password)
                    Divider()
                    VStack(spacing: VKSpace.sm) {
                        if let image = QRCodeView.render(payload) {
                            Image(decorative: image, scale: 1)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 200, maxHeight: 200)
                                .padding(VKSpace.md)
                                .background(Self.qrCanvasColor, in: RoundedRectangle(cornerRadius: VKRadius.md))
                                .overlay {
                                    RoundedRectangle(cornerRadius: VKRadius.md)
                                        .strokeBorder(VKSurface.hairline, lineWidth: 1)
                                }
                                .accessibilityLabel("Wi-Fi QR code for \(details.ssid)")

                            Text("Scan with a phone or tablet camera to join “\(details.ssid)”.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        } else {
                            Label(
                                "The Wi-Fi QR code could not be rendered. Copy the network name and password above instead.",
                                systemImage: "exclamationmark.triangle"
                            )
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .vkCard()
        }
    }
}

// MARK: - Safe Read-Only Markdown Note Card

struct MarkdownNoteCard: View {
    let notes: String
    var title: String = "Notes"
    let onCopy: () -> Void

    @State private var showRaw = false

    private var renderedMarkdown: AttributedString? {
        try? AttributedString(
            markdown: notes,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            HStack(spacing: VKSpace.xs) {
                VKSectionHeader(title: title, systemImage: "note.text")
                Spacer()
                Picker("Note display format", selection: $showRaw) {
                    Text("Formatted").tag(false)
                    Text("Raw").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                CopyFeedbackButton(label: "notes", action: onCopy)
            }

            Group {
                if showRaw {
                    Text(notes)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let rendered = renderedMarkdown {
                    Text(rendered)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .environment(\.openURL, OpenURLAction { url in
                            let s = url.scheme?.lowercased()
                            return (s == "http" || s == "https") ? .systemAction : .discarded
                        })
                } else {
                    Text(notes)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .vkCard()
        }
    }
}

// MARK: - Card, Identity & Bank Account Detail Cards

struct CardDetailCard: View {
    let card: CardDetails
    let onActivity: () -> Void
    let onCopy: (String) -> Void

    @State private var revealNumber = false
    @State private var revealCVV = false

    private var formattedExpiry: String? {
        switch (card.expiryMonth, card.expiryYear) {
        case let (month?, year?):
            return String(format: "%02d / %d", month, year)
        case let (month?, nil):
            return String(format: "%02d", month)
        case let (nil, year?):
            return "\(year)"
        case (nil, nil):
            return nil
        }
    }

    var body: some View {
        let rows = buildRows()
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                VKSectionHeader(title: "Card Details", systemImage: "creditcard.fill")

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider() }
                        row
                    }
                }
                .padding(.horizontal, VKSpace.md)
                .padding(.vertical, VKSpace.xxs)
                .vkCard(padding: 0)
            }
        }
    }

    private func buildRows() -> [AnyView] {
        var views: [AnyView] = []
        if !card.cardholderName.isEmpty {
            views.append(AnyView(PlainDetailRow(
                label: "Cardholder Name",
                value: card.cardholderName,
                copyLabel: "cardholder name"
            ) { onCopy(card.cardholderName) }))
        }
        if !card.brand.isEmpty {
            views.append(AnyView(PlainDetailRow(
                label: "Brand",
                value: card.brand,
                copyLabel: "card brand"
            ) { onCopy(card.brand) }))
        }
        if !card.number.isEmpty {
            views.append(AnyView(SecretDetailRow(
                label: "Card Number",
                value: card.number,
                copyLabel: "card number",
                revealed: $revealNumber,
                onActivity: onActivity
            ) { onCopy(card.number) }))
        }
        if let expiry = formattedExpiry {
            views.append(AnyView(PlainDetailRow(
                label: "Expiration",
                value: expiry,
                copyLabel: "expiration date",
                monospaced: true
            ) { onCopy(expiry) }))
        }
        if !card.cvv.isEmpty {
            views.append(AnyView(SecretDetailRow(
                label: "Security Code (CVV)",
                value: card.cvv,
                copyLabel: "CVV",
                revealed: $revealCVV,
                onActivity: onActivity
            ) { onCopy(card.cvv) }))
        }
        return views
    }
}

struct IdentityDetailCard: View {
    let identity: IdentityDetails
    let onActivity: () -> Void
    let onCopy: (String) -> Void

    @State private var revealDocument = false

    var body: some View {
        let rows = buildRows()
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                VKSectionHeader(title: "Identity Details", systemImage: "person.text.rectangle.fill")

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider() }
                        row
                    }
                }
                .padding(.horizontal, VKSpace.md)
                .padding(.vertical, VKSpace.xxs)
                .vkCard(padding: 0)
            }
        }
    }

    private func buildRows() -> [AnyView] {
        var views: [AnyView] = []
        if !identity.fullName.isEmpty {
            views.append(AnyView(PlainDetailRow(
                label: "Full Name",
                value: identity.fullName,
                copyLabel: "full name"
            ) { onCopy(identity.fullName) }))
        }
        if !identity.email.isEmpty {
            views.append(AnyView(PlainDetailRow(
                label: "Email",
                value: identity.email,
                copyLabel: "email"
            ) { onCopy(identity.email) }))
        }
        if !identity.phone.isEmpty {
            views.append(AnyView(PlainDetailRow(
                label: "Phone",
                value: identity.phone,
                copyLabel: "phone number"
            ) { onCopy(identity.phone) }))
        }
        if !identity.address.isEmpty {
            views.append(AnyView(PlainDetailRow(
                label: "Address",
                value: identity.address,
                copyLabel: "address"
            ) { onCopy(identity.address) }))
        }
        if !identity.documentNumber.isEmpty {
            views.append(AnyView(SecretDetailRow(
                label: "Document Number",
                value: identity.documentNumber,
                copyLabel: "document number",
                revealed: $revealDocument,
                onActivity: onActivity
            ) { onCopy(identity.documentNumber) }))
        }
        return views
    }
}

struct BankAccountDetailCard: View {
    let bank: BankAccountDetails
    let onActivity: () -> Void
    let onCopy: (String) -> Void

    @State private var revealAccountNumber = false
    @State private var revealIBAN = false

    var body: some View {
        let rows = buildRows()
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                VKSectionHeader(title: "Bank Account Details", systemImage: "building.columns.fill")

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider() }
                        row
                    }
                }
                .padding(.horizontal, VKSpace.md)
                .padding(.vertical, VKSpace.xxs)
                .vkCard(padding: 0)
            }
        }
    }

    private func buildRows() -> [AnyView] {
        var views: [AnyView] = []
        if !bank.bankName.isEmpty {
            views.append(AnyView(PlainDetailRow(
                label: "Bank Name",
                value: bank.bankName,
                copyLabel: "bank name"
            ) { onCopy(bank.bankName) }))
        }
        if !bank.accountHolder.isEmpty {
            views.append(AnyView(PlainDetailRow(
                label: "Account Holder",
                value: bank.accountHolder,
                copyLabel: "account holder"
            ) { onCopy(bank.accountHolder) }))
        }
        if !bank.accountNumber.isEmpty {
            views.append(AnyView(SecretDetailRow(
                label: "Account Number",
                value: bank.accountNumber,
                copyLabel: "account number",
                revealed: $revealAccountNumber,
                onActivity: onActivity
            ) { onCopy(bank.accountNumber) }))
        }
        if !bank.routingNumber.isEmpty {
            views.append(AnyView(PlainDetailRow(
                label: "Routing Number",
                value: bank.routingNumber,
                copyLabel: "routing number",
                monospaced: true
            ) { onCopy(bank.routingNumber) }))
        }
        if !bank.iban.isEmpty {
            views.append(AnyView(SecretDetailRow(
                label: "IBAN",
                value: bank.iban,
                copyLabel: "IBAN",
                revealed: $revealIBAN,
                onActivity: onActivity
            ) { onCopy(bank.iban) }))
        }
        if !bank.swiftBIC.isEmpty {
            views.append(AnyView(PlainDetailRow(
                label: "SWIFT / BIC",
                value: bank.swiftBIC,
                copyLabel: "SWIFT / BIC",
                monospaced: true
            ) { onCopy(bank.swiftBIC) }))
        }
        return views
    }
}

// MARK: - Kind-Specific Editor Field Groups

struct WiFiEditorFields: View {
    @Binding var details: WiFiDetails
    @Binding var password: String
    let onGeneratePassword: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            editorLabeledField("Network Name (SSID)") {
                TextField("Network Name (SSID)", text: $details.ssid)
                    .plainTextEntry()
            }

            editorLabeledField("Security") {
                Picker("Security", selection: $details.security) {
                    ForEach(WiFiDetails.Security.allCases, id: \.self) { sec in
                        Text(sec.displayName).tag(sec)
                    }
                }
                .labelsHidden()
            }

            Toggle("Hidden network", isOn: $details.hidden)

            if details.security != .nopass {
                editorLabeledField("Wi-Fi Password") {
                    HStack(spacing: VKSpace.xs) {
                        RevealableField(title: "Wi-Fi Password", text: $password)
                        Button {
                            onGeneratePassword()
                        } label: {
                            Label("Generate", systemImage: "wand.and.stars")
                        }
                        .buttonStyle(.bordered)
                        .help("Generate a Wi-Fi password")
                        .accessibilityLabel("Generate a Wi-Fi password")
                    }
                }
                if !password.isEmpty {
                    StrengthMeter(password: password)
                        .padding(.top, VKSpace.xxs)
                }
            }
        }
    }
}

struct CardEditorFields: View {
    @Binding var card: CardDetails

    private var yearString: Binding<String> {
        Binding(
            get: { card.expiryYear.map(String.init) ?? "" },
            set: { newValue in
                let digits = String(newValue.filter(\.isNumber).prefix(4))
                card.expiryYear = digits.isEmpty ? nil : Int(digits)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            editorLabeledField("Cardholder Name") {
                TextField("Cardholder Name", text: $card.cardholderName)
            }

            editorLabeledField("Brand") {
                TextField("Brand (e.g. Visa, Mastercard)", text: $card.brand)
            }

            editorLabeledField("Card Number") {
                RevealableField(title: "Card Number", text: $card.number)
            }

            HStack(spacing: VKSpace.sm) {
                editorLabeledField("Expiry Month") {
                    Picker("Expiry Month", selection: $card.expiryMonth) {
                        Text("—").tag(Int?.none)
                        ForEach(1...12, id: \.self) { month in
                            Text(String(format: "%02d", month)).tag(Int?.some(month))
                        }
                    }
                    .labelsHidden()
                }
                editorLabeledField("Expiry Year (YYYY)") {
                    TextField("YYYY", text: yearString)
                        .plainTextEntry()
                }
            }

            editorLabeledField("Security Code (CVV)") {
                RevealableField(title: "CVV", text: $card.cvv)
            }
        }
    }
}

struct IdentityEditorFields: View {
    @Binding var identity: IdentityDetails

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            editorLabeledField("Full Name") {
                TextField("Full Name", text: $identity.fullName)
            }

            editorLabeledField("Email") {
                TextField("Email", text: $identity.email)
                    .plainTextEntry()
            }

            editorLabeledField("Phone") {
                TextField("Phone", text: $identity.phone)
                    .plainTextEntry()
            }

            editorLabeledField("Address") {
                TextField("Address", text: $identity.address, axis: .vertical)
                    .lineLimit(2...5)
            }

            editorLabeledField("Document Number") {
                RevealableField(title: "Document Number", text: $identity.documentNumber)
            }
        }
    }
}

struct BankAccountEditorFields: View {
    @Binding var bank: BankAccountDetails

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            editorLabeledField("Bank Name") {
                TextField("Bank Name", text: $bank.bankName)
            }

            editorLabeledField("Account Holder") {
                TextField("Account Holder", text: $bank.accountHolder)
            }

            editorLabeledField("Account Number") {
                RevealableField(title: "Account Number", text: $bank.accountNumber)
            }

            editorLabeledField("Routing Number") {
                TextField("Routing Number", text: $bank.routingNumber)
                    .plainTextEntry()
            }

            editorLabeledField("IBAN") {
                RevealableField(title: "IBAN", text: $bank.iban)
            }

            editorLabeledField("SWIFT / BIC") {
                TextField("SWIFT / BIC", text: $bank.swiftBIC)
                    .plainTextEntry()
            }
        }
    }
}

struct ExpiryEditorControls: View {
    @Binding var expiresAt: Date?

    private var hasExpiry: Binding<Bool> {
        Binding(
            get: { expiresAt != nil },
            set: { enabled in
                if enabled {
                    let defaultDate = Calendar.current.date(byAdding: .day, value: 90, to: Date()) ?? Date()
                    expiresAt = Date(timeIntervalSince1970: floor(defaultDate.timeIntervalSince1970))
                } else {
                    expiresAt = nil
                }
            }
        )
    }

    private var dateBinding: Binding<Date> {
        Binding(
            get: { expiresAt ?? Date() },
            set: { newDate in
                expiresAt = Date(timeIntervalSince1970: floor(newDate.timeIntervalSince1970))
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            Toggle("Set expiration date", isOn: hasExpiry)
            if expiresAt != nil {
                DatePicker("Expires on", selection: dateBinding, displayedComponents: .date)
                Text("VaultKeep reminds you when an item is expired or expires within 30 days.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

@ViewBuilder
private func editorLabeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
    #if os(macOS)
    VStack(alignment: .leading, spacing: VKSpace.xxs) {
        Text(label)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
        content()
    }
    #else
    content()
    #endif
}
