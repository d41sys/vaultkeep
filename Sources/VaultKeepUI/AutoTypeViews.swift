#if os(macOS)
import SwiftUI
import VaultCore
import VaultPlatform

/// Compact Auto-Type status and live Escape-cancel strip rendered inside `QuickSearchView`.
struct AutoTypeStatusStrip: View {
    let autoType: MacAutoTypeService
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch autoType.status {
            case .idle:
                EmptyView()

            case .typing(let targetAppName):
                HStack(spacing: VKSpace.xs) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Typing into \(targetAppName)…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: VKSpace.xxs)
                    Button("Stop") {
                        autoType.cancel(reason: "Cancelled")
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Cancel Auto-Type (Esc)")
                }
                .padding(.horizontal, VKSpace.sm)
                .padding(.vertical, VKSpace.xxs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.xs)
                        .strokeBorder(VKSurface.hairline, lineWidth: 1)
                }

            case .completed(let targetAppName):
                HStack(spacing: VKSpace.xs) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(accent.accentTextColor)
                    Text("Typed into \(targetAppName)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, VKSpace.sm)
                .padding(.vertical, VKSpace.xxs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VKSurface.successFill, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.xs)
                        .strokeBorder(VKSurface.hairline, lineWidth: 1)
                }

            case .cancelled(let reason):
                HStack(spacing: VKSpace.xs) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                    Text("Auto-Type stopped: \(reason)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, VKSpace.sm)
                .padding(.vertical, VKSpace.xxs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.xs)
                        .strokeBorder(VKSurface.hairline, lineWidth: 1)
                }

            case .failed(let message):
                HStack(spacing: VKSpace.xs) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                    Text(message)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, VKSpace.sm)
                .padding(.vertical, VKSpace.xxs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.xs)
                        .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
                }
            }
        }
        .animation(VKMotion.quick(reduceMotion: reduceMotion), value: autoType.status)
    }
}

/// Compact Auto-Type configuration section for the macOS Settings Shortcuts tab.
struct AutoTypeSettingsSection: View {
    let autoType: MacAutoTypeService
    @Environment(\.vkAccent) private var accent
    @State private var selectedPreset: SequencePreset = .standard
    @State private var customDraft: String = AutoTypeSequence.defaultSequence
    @State private var validationError: String?

    private enum SequencePreset: String, CaseIterable, Identifiable {
        case standard = "{USERNAME}{TAB}{PASSWORD}{ENTER}"
        case noSubmit = "{USERNAME}{TAB}{PASSWORD}"
        case passwordOnly = "{PASSWORD}{ENTER}"
        case withTOTP = "{USERNAME}{TAB}{PASSWORD}{ENTER}{DELAY 1000}{TOTP}{ENTER}"
        case custom = "custom"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .standard: "Username, Tab, Password, Enter"
            case .noSubmit: "Username, Tab, Password"
            case .passwordOnly: "Password, Enter"
            case .withTOTP: "Username, Password, Delay, TOTP"
            case .custom: "Custom…"
            }
        }

        static func matching(_ sequence: String) -> SequencePreset {
            allCases.first { $0 != .custom && $0.rawValue == sequence } ?? .custom
        }
    }

    var body: some View {
        Section {
            if autoType.availability == .unavailableInSandbox {
                LabeledContent("Availability") {
                    Text("Unavailable in sandboxed builds")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                Toggle("Enable Accessibility Auto-Type", isOn: Binding(
                    get: { autoType.isEnabled },
                    set: { autoType.isEnabled = $0 }
                ))
                .controlSize(.mini)

                LabeledContent("Accessibility") {
                    if autoType.availability == .ready {
                        Label("Granted", systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(accent.accentTextColor)
                    } else {
                        HStack(spacing: VKSpace.xs) {
                            Button("Grant Access…") {
                                autoType.requestAccessibilityPermission()
                            }
                            .controlSize(.small)
                            Button("Open Settings") {
                                autoType.openAccessibilitySettings()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                Picker("Default sequence", selection: $selectedPreset) {
                    ForEach(SequencePreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .onChange(of: selectedPreset) { _, newValue in
                    guard newValue != .custom else {
                        customDraft = autoType.defaultSequence
                        return
                    }
                    validationError = nil
                    customDraft = newValue.rawValue
                    try? autoType.setDefaultSequence(newValue.rawValue)
                }

                if selectedPreset == .custom {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        HStack(spacing: VKSpace.xs) {
                            TextField(
                                "Sequence",
                                text: $customDraft,
                                prompt: Text(AutoTypeSequence.defaultSequence)
                            )
                            .font(.callout.monospaced())
                            .autocorrectionDisabled()
                            .onSubmit(applyCustomSequence)
                            Button("Apply", action: applyCustomSequence)
                                .controlSize(.small)
                        }
                        if let validationError {
                            Text(validationError)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .padding(.horizontal, VKSpace.xs)
                                .padding(.vertical, VKSpace.xxs)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                                .overlay {
                                    RoundedRectangle(cornerRadius: VKRadius.xs)
                                        .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
                                }
                        }
                    }
                }
            }
        } header: {
            Label("Auto-Type", systemImage: "keyboard.badge.ellipsis")
        } footer: {
            Text("Types logins directly into the previous app without using the clipboard. Press Esc anytime to cancel. Override per login with an “\(AutoTypeSequence.customFieldName)” custom field.")
        }
        .onAppear {
            autoType.refreshAccessibilityStatus()
            syncFromService()
        }
    }

    private func syncFromService() {
        let current = autoType.defaultSequence
        selectedPreset = SequencePreset.matching(current)
        customDraft = current
        validationError = nil
    }

    private func applyCustomSequence() {
        let trimmed = customDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try autoType.setDefaultSequence(trimmed)
            validationError = nil
            selectedPreset = SequencePreset.matching(trimmed)
        } catch {
            validationError = error.localizedDescription
        }
    }
}
#endif
