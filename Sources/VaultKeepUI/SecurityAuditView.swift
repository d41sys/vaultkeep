import SwiftUI
import VaultCore

/// Offline, on-device security health overview for all live vault credentials.
/// Evaluates in memory without displaying plaintext passwords or writing reports to disk.
struct SecurityAuditView: View {
    let model: AppModel

    private enum Category: String, CaseIterable, Identifiable {
        case weak
        case reused
        case insecureHTTP
        case stale
        case missingTOTP

        var id: String { rawValue }

        var title: String {
            switch self {
            case .weak: "Weak Passwords"
            case .reused: "Reused Passwords"
            case .insecureHTTP: "Insecure HTTP"
            case .stale: "Old Passwords"
            case .missingTOTP: "No 2FA"
            }
        }

        var shortTitle: String {
            switch self {
            case .weak: "Weak"
            case .reused: "Reused"
            case .insecureHTTP: "HTTP"
            case .stale: "Old"
            case .missingTOTP: "No 2FA"
            }
        }

        var systemImage: String {
            switch self {
            case .weak: "exclamationmark.shield.fill"
            case .reused: "doc.on.doc.fill"
            case .insecureHTTP: "lock.open.fill"
            case .stale: "clock.badge.exclamationmark"
            case .missingTOTP: "key.radiowaves.forward"
            }
        }

        var isHighPriority: Bool {
            switch self {
            case .weak, .reused, .insecureHTTP: true
            case .stale, .missingTOTP: false
            }
        }

        var tint: Color {
            switch self {
            case .weak, .insecureHTTP: VKPalette.danger
            case .reused: VKPalette.warning
            case .stale, .missingTOTP: VKPalette.caution
            }
        }
    }

    @State private var selectedCategory: Category?
    @State private var editingCredential: Credential?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.vkAccent) private var accent

    var body: some View {
        let credentials = model.credentials
        let audit = VaultSecurityAudit.analyze(credentials)
        let credentialsByID = Dictionary(uniqueKeysWithValues: credentials.map { ($0.id, $0) })

        #if os(macOS)
        macBody(audit: audit, credentialsByID: credentialsByID)
            .navigationTitle("Security Health")
            .navigationSubtitle(subtitleText(for: audit))
            .sheet(item: $editingCredential) { credential in
                CredentialEditorView(model: model, existing: credential) { _ in }
                    .privacyCover()
            }
        #else
        iosBody(audit: audit, credentialsByID: credentialsByID)
            .navigationTitle("Security Health")
            .sheet(item: $editingCredential) { credential in
                CredentialEditorView(model: model, existing: credential) { _ in }
                    .privacyCover()
            }
        #endif
    }

    // MARK: - Platform Layouts

    #if os(macOS)
    private func macBody(audit: VaultSecurityAudit, credentialsByID: [UUID: Credential]) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: VKSpace.md) {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Security Health")
                        .font(.title2.bold())
                    Text("Offline check of password strength, reuse, unencrypted HTTP links, age, and two-factor coverage.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, VKSpace.xl)
            .padding(.vertical, VKSpace.md)

            Divider()

            ScrollView {
                auditContent(audit: audit, credentialsByID: credentialsByID)
                    .padding(VKSpace.xl)
                    .frame(maxWidth: VKLayout.workspaceMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
            }
        }
    }
    #endif

    #if os(iOS)
    private func iosBody(audit: VaultSecurityAudit, credentialsByID: [UUID: Credential]) -> some View {
        ScrollView {
            auditContent(audit: audit, credentialsByID: credentialsByID)
                .padding(VKSpace.md)
                .frame(maxWidth: VKLayout.workspaceMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
    }
    #endif

    // MARK: - Main Content

    @ViewBuilder
    private func auditContent(audit: VaultSecurityAudit, credentialsByID: [UUID: Credential]) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.lg) {
            summaryCard(audit: audit)

            if audit.totalCredentials > 0 {
                categoryFilterBar(audit: audit)
            }

            if audit.totalCredentials == 0 {
                emptyVaultCard
            } else if audit.highPriorityIssueCount == 0 && audit.advisoryIssueCount == 0 {
                allClearCard(total: audit.totalCredentials)
            } else {
                findingsSections(audit: audit, credentialsByID: credentialsByID)
            }
        }
    }

    // MARK: - Summary Score Card

    private func summaryCard(audit: VaultSecurityAudit) -> some View {
        let color = scoreColor(for: audit)
        let status = statusLabel(for: audit)
        let progress = max(0.0, min(1.0, Double(audit.score) / 100.0))

        return VStack(alignment: .leading, spacing: VKSpace.md) {
            HStack(alignment: .center, spacing: VKSpace.lg) {
                ZStack {
                    Circle()
                        .stroke(VKSurface.subtle, lineWidth: 8)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(color, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: audit.score)

                    VStack(spacing: 0) {
                        Text("\(audit.score)")
                            .font(.title.bold().monospacedDigit())
                            .contentTransition(.numericText())
                            .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: audit.score)
                        Text("/ 100")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 76, height: 76)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Security score \(audit.score) out of 100, \(status)")

                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    HStack(spacing: VKSpace.xs) {
                        Text(status)
                            .font(.headline)
                        Text(audit.highPriorityIssueCount == 0 ? "Protected" : "Action Recommended")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(color)
                            .padding(.horizontal, VKSpace.xs)
                            .padding(.vertical, VKSpace.xxs)
                            .background(color.opacity(0.14), in: Capsule())
                    }

                    Text(summaryDescription(for: audit))
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    HStack(spacing: VKSpace.md) {
                        metricBadge(
                            title: "High Priority",
                            count: audit.highPriorityIssueCount,
                            tint: audit.highPriorityIssueCount > 0 ? VKPalette.danger : VKPalette.success
                        )
                        metricBadge(
                            title: "Advisory",
                            count: audit.advisoryIssueCount,
                            tint: audit.advisoryIssueCount > 0 ? VKPalette.caution : VKPalette.success
                        )
                    }
                    .padding(.top, VKSpace.xxs)
                }

                Spacer(minLength: 0)
            }

            Divider()

            Label("Evaluated offline on this device. Audit results are never stored or shared.",
                  systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .vkCard(padding: VKSpace.lg)
    }

    private func metricBadge(title: String, count: Int, tint: Color) -> some View {
        HStack(spacing: VKSpace.xxs) {
            Circle()
                .fill(tint)
                .frame(width: VKSpace.xs, height: VKSpace.xs)
            Text("\(count)")
                .font(.callout.weight(.semibold).monospacedDigit())
                .contentTransition(.numericText())
                .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: count)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Category Filter Pills

    private func categoryFilterBar(audit: VaultSecurityAudit) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: VKSpace.xs) {
                filterPill(
                    title: "All Issues",
                    count: audit.highPriorityIssueCount + audit.advisoryIssueCount,
                    tint: accent.accentTextColor,
                    isSelected: selectedCategory == nil
                ) {
                    selectCategory(nil)
                }

                ForEach(Category.allCases) { category in
                    let count = count(for: category, in: audit)
                    filterPill(
                        title: category.shortTitle,
                        count: count,
                        tint: count > 0 ? category.tint : Color.secondary,
                        isSelected: selectedCategory == category
                    ) {
                        selectCategory(selectedCategory == category ? nil : category)
                    }
                }
            }
            .padding(.vertical, VKSpace.xxs)
        }
    }

    private func filterPill(
        title: String,
        count: Int,
        tint: Color,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: VKSpace.xs) {
                Text(title)
                    .font(.callout.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? accent.accentTextColor : Color.primary)
                Text("\(count)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .contentTransition(.numericText())
                    .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: count)
                    .foregroundStyle(isSelected ? accent.accentTextColor : tint)
                    .padding(.horizontal, VKSpace.xs)
                    .padding(.vertical, VKSpace.xxs)
                    .background(
                        isSelected ? accent.swatchColor.opacity(0.16) : VKSurface.subtle,
                        in: Capsule()
                    )
            }
            .padding(.horizontal, VKSpace.sm)
            .padding(.vertical, VKSpace.xs)
            .background(
                isSelected ? accent.swatchColor.opacity(0.12) : VKSurface.card,
                in: RoundedRectangle(cornerRadius: VKRadius.sm)
            )
            .overlay {
                RoundedRectangle(cornerRadius: VKRadius.sm)
                    .strokeBorder(isSelected ? accent.swatchColor.opacity(0.45) : VKSurface.hairline, lineWidth: 1)
            }
            .vkHoverFill(cornerRadius: VKRadius.sm, isInteractive: !isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func selectCategory(_ category: Category?) {
        model.session.noteActivity()
        withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
            selectedCategory = category
        }
    }

    // MARK: - Findings Sections

    @ViewBuilder
    private func findingsSections(audit: VaultSecurityAudit, credentialsByID: [UUID: Credential]) -> some View {
        let showHighPriority = selectedCategory == nil || (selectedCategory?.isHighPriority == true)
        let showAdvisory = selectedCategory == nil || (selectedCategory?.isHighPriority == false)

        if showHighPriority {
            highPrioritySection(audit: audit, credentialsByID: credentialsByID)
        }

        if showAdvisory {
            advisorySection(audit: audit, credentialsByID: credentialsByID)
        }
    }

    @ViewBuilder
    private func highPrioritySection(audit: VaultSecurityAudit, credentialsByID: [UUID: Credential]) -> some View {
        let showWeak = selectedCategory == nil || selectedCategory == .weak
        let showReused = selectedCategory == nil || selectedCategory == .reused
        let showHTTP = selectedCategory == nil || selectedCategory == .insecureHTTP

        let hasAnyVisible = (showWeak && !audit.weakCredentialIDs.isEmpty)
            || (showReused && !audit.reusedGroups.isEmpty)
            || (showHTTP && !audit.insecureHTTPCredentialIDs.isEmpty)

        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKSectionHeader(title: "High Priority", systemImage: "exclamationmark.triangle.fill")

            if !hasAnyVisible {
                categoryClearCard(
                    title: selectedCategory.map { "No \($0.title.lowercased()) found" } ?? "No high-priority issues",
                    detail: "None of your logins currently have findings in this section."
                )
            } else {
                if showWeak && !audit.weakCredentialIDs.isEmpty {
                    let creds = resolvedCredentials(audit.weakCredentialIDs, map: credentialsByID)
                    findingCard(category: .weak, count: creds.count) {
                        ForEach(Array(creds.enumerated()), id: \.element.id) { index, credential in
                            if index > 0 { Divider() }
                            let strength = PasswordStrength(credential.password.value)
                            let detail = credential.password.value.count < 10
                                ? "\(strength.label) · \(credential.password.value.count) characters"
                                : "\(strength.label) · \(Int(strength.bits)) bits"
                            credentialFindingRow(credential: credential, detail: detail, badgeColor: VKPalette.danger)
                        }
                    }
                }

                if showReused && !audit.reusedGroups.isEmpty {
                    findingCard(category: .reused, count: audit.reusedCredentialIDs.count) {
                        ForEach(Array(audit.reusedGroups.enumerated()), id: \.element.id) { groupIndex, group in
                            let creds = resolvedCredentials(group.credentialIDs, map: credentialsByID)
                            if !creds.isEmpty {
                                if groupIndex > 0 { Divider() }
                                VStack(alignment: .leading, spacing: VKSpace.xs) {
                                    HStack(spacing: VKSpace.xs) {
                                        Text("Shared password group \(groupIndex + 1)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(VKPalette.warning)
                                        Text("· \(creds.count) logins")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.top, groupIndex > 0 ? VKSpace.xs : 0)

                                    ForEach(creds) { credential in
                                        credentialFindingRow(
                                            credential: credential,
                                            detail: "Uses the same password as \(creds.count - 1) other \(creds.count - 1 == 1 ? "login" : "logins")",
                                            badgeColor: VKPalette.warning
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                if showHTTP && !audit.insecureHTTPCredentialIDs.isEmpty {
                    let creds = resolvedCredentials(audit.insecureHTTPCredentialIDs, map: credentialsByID)
                    findingCard(category: .insecureHTTP, count: creds.count) {
                        ForEach(Array(creds.enumerated()), id: \.element.id) { index, credential in
                            if index > 0 { Divider() }
                            let hosts = VaultSecurityAudit.insecureHTTPHosts(for: credential)
                            let detail = hosts.isEmpty
                                ? "Unencrypted HTTP address"
                                : "HTTP only: \(hosts.joined(separator: ", "))"
                            credentialFindingRow(credential: credential, detail: detail, badgeColor: VKPalette.danger)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func advisorySection(audit: VaultSecurityAudit, credentialsByID: [UUID: Credential]) -> some View {
        let showStale = selectedCategory == nil || selectedCategory == .stale
        let showMissingTOTP = selectedCategory == nil || selectedCategory == .missingTOTP

        let hasAnyVisible = (showStale && !audit.staleCredentialIDs.isEmpty)
            || (showMissingTOTP && !audit.missingTOTPCredentialIDs.isEmpty)

        VStack(alignment: .leading, spacing: VKSpace.md) {
            VKSectionHeader(title: "Advisory", systemImage: "info.circle")

            if !hasAnyVisible {
                categoryClearCard(
                    title: selectedCategory.map { "No \($0.title.lowercased()) findings" } ?? "No advisory suggestions",
                    detail: "All passwords are up to date and protected where applicable."
                )
            } else {
                if showStale && !audit.staleCredentialIDs.isEmpty {
                    let creds = resolvedCredentials(audit.staleCredentialIDs, map: credentialsByID)
                    findingCard(category: .stale, count: creds.count) {
                        ForEach(Array(creds.enumerated()), id: \.element.id) { index, credential in
                            if index > 0 { Divider() }
                            let days = max(0, Int(Date().timeIntervalSince(credential.password.stamp.date) / 86_400))
                            credentialFindingRow(
                                credential: credential,
                                detail: "Password unchanged for \(days) days",
                                badgeColor: VKPalette.caution
                            )
                        }
                    }
                }

                if showMissingTOTP && !audit.missingTOTPCredentialIDs.isEmpty {
                    let creds = resolvedCredentials(audit.missingTOTPCredentialIDs, map: credentialsByID)
                    findingCard(category: .missingTOTP, count: creds.count) {
                        ForEach(Array(creds.enumerated()), id: \.element.id) { index, credential in
                            if index > 0 { Divider() }
                            let detail = credential.primaryHost.map { "No one-time code saved for \($0)" }
                                ?? "No one-time code saved"
                            credentialFindingRow(
                                credential: credential,
                                detail: detail,
                                badgeColor: VKPalette.caution
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Reusable Building Blocks

    private func findingCard<Content: View>(
        category: Category,
        count: Int,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            HStack(spacing: VKSpace.xs) {
                Image(systemName: category.systemImage)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(category.tint)
                Text(category.title)
                    .font(.headline)
                Spacer()
                Text("\(count)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .contentTransition(.numericText())
                    .animation(VKMotion.numberRoll(reduceMotion: reduceMotion), value: count)
                    .foregroundStyle(category.tint)
                    .padding(.horizontal, VKSpace.xs)
                    .padding(.vertical, VKSpace.xxs)
                    .background(category.tint.opacity(0.14), in: Capsule())
            }

            Divider()

            VStack(alignment: .leading, spacing: VKSpace.xs) {
                content()
            }
        }
        .vkCard(padding: VKSpace.md)
    }

    private func credentialFindingRow(credential: Credential, detail: String, badgeColor: Color) -> some View {
        HStack(spacing: VKSpace.sm) {
            MonogramAvatar(title: credential.displayTitle, seed: credential.avatarSeed, size: .medium)

            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                HStack(spacing: VKSpace.xs) {
                    Text(credential.displayTitle)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if !credential.username.value.isEmpty {
                        Text(credential.username.value)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(badgeColor)
                    .lineLimit(1)
            }

            Spacer(minLength: VKSpace.xs)

            Button {
                model.session.noteActivity()
                editingCredential = credential
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Edit \(credential.displayTitle)")
        }
        .padding(.vertical, VKSpace.xxs)
        .padding(.horizontal, VKSpace.xs)
        .vkHoverFill(cornerRadius: VKRadius.concentric(outer: VKRadius.md, inset: VKSpace.xs))
    }

    private var emptyVaultCard: some View {
        VStack(spacing: VKSpace.sm) {
            Image(systemName: "checkmark.shield")
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            Text("No logins to check yet")
                .font(.headline)
            Text("Add logins to your vault to review password strength, reuse, and two-factor coverage.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .vkCard(padding: VKSpace.xl)
    }

    private func allClearCard(total: Int) -> some View {
        HStack(spacing: VKSpace.md) {
            Image(systemName: "checkmark.seal.fill")
                .font(.title2)
                .foregroundStyle(VKPalette.success)
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text("All \(total) \(total == 1 ? "login looks" : "logins look") healthy")
                    .font(.headline)
                Text("No weak, reused, insecure HTTP, stale, or unprotected logins were detected.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(VKSpace.md)
        .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.md))
        .overlay {
            RoundedRectangle(cornerRadius: VKRadius.md)
                .strokeBorder(VKSurface.hairline, lineWidth: 1)
        }
    }

    private func categoryClearCard(title: String, detail: String) -> some View {
        HStack(spacing: VKSpace.sm) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(VKPalette.success)
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                Text(title)
                    .font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .vkCard(padding: VKSpace.md)
    }

    // MARK: - Helpers

    private func resolvedCredentials(_ ids: [UUID], map: [UUID: Credential]) -> [Credential] {
        ids.compactMap { map[$0] }
            .sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
    }

    private func count(for category: Category, in audit: VaultSecurityAudit) -> Int {
        switch category {
        case .weak: audit.weakCredentialIDs.count
        case .reused: audit.reusedCredentialIDs.count
        case .insecureHTTP: audit.insecureHTTPCredentialIDs.count
        case .stale: audit.staleCredentialIDs.count
        case .missingTOTP: audit.missingTOTPCredentialIDs.count
        }
    }

    private func scoreColor(for audit: VaultSecurityAudit) -> Color {
        if audit.totalCredentials == 0 { return accent.accentTextColor }
        if audit.highPriorityIssueCount == 0 && audit.score >= 85 { return VKPalette.success }
        switch audit.score {
        case 80...100: return VKPalette.caution
        case 50..<80: return VKPalette.warning
        default: return VKPalette.danger
        }
    }

    private func statusLabel(for audit: VaultSecurityAudit) -> String {
        if audit.totalCredentials == 0 { return "Ready" }
        if audit.highPriorityIssueCount == 0 && audit.advisoryIssueCount == 0 { return "Excellent" }
        if audit.highPriorityIssueCount == 0 { return "Good" }
        switch audit.score {
        case 80...100: return "Good"
        case 60..<80: return "Fair"
        case 40..<60: return "Needs Attention"
        default: return "At Risk"
        }
    }

    private func summaryDescription(for audit: VaultSecurityAudit) -> String {
        guard audit.totalCredentials > 0 else {
            return "Your vault is empty. Security checks run automatically as you add logins."
        }
        if audit.highPriorityIssueCount == 0 && audit.advisoryIssueCount == 0 {
            return "Every login across \(audit.totalCredentials) \(audit.totalCredentials == 1 ? "entry" : "entries") passed all security checks."
        }
        if audit.highPriorityIssueCount > 0 {
            let plural = audit.highPriorityIssueCount == 1 ? "login needs" : "logins need"
            return "\(audit.highPriorityIssueCount) \(plural) attention out of \(audit.totalCredentials) \(audit.totalCredentials == 1 ? "login" : "logins")."
        }
        let plural = audit.advisoryIssueCount == 1 ? "advisory suggestion" : "advisory suggestions"
        return "No high-priority issues. \(audit.advisoryIssueCount) \(plural) available to harden your vault."
    }

    private func subtitleText(for audit: VaultSecurityAudit) -> String {
        if audit.totalCredentials == 0 { return "No logins" }
        if audit.highPriorityIssueCount == 0 { return "Score \(audit.score)/100" }
        return "\(audit.highPriorityIssueCount) high-priority \(audit.highPriorityIssueCount == 1 ? "issue" : "issues")"
    }
}
