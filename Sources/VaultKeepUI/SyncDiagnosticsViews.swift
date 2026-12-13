import SwiftUI
import VaultCore
import VaultPlatform
import VaultSync

/// Live status capsule reflecting `MultipeerTransport` advertising, browsing, and connection state.
struct TransportHealthBadge: View {
    let health: TransportHealth

    private var dotColor: Color {
        switch health.status {
        case .active: VKAccent.matching("emerald").accentTextColor
        case .degraded: VKAccent.matching("amber").accentTextColor
        case .stopped: .secondary
        }
    }

    private var fillColor: Color {
        switch health.status {
        case .active: VKSurface.successFill
        case .degraded: VKSurface.warningFill
        case .stopped: VKSurface.subtle
        }
    }

    private var borderColor: Color {
        switch health.status {
        case .degraded: VKSurface.warningBorder
        case .active, .stopped: VKSurface.hairline
        }
    }

    private var labelText: String {
        switch health.status {
        case .active: "Active"
        case .degraded: "Attention"
        case .stopped: "Stopped"
        }
    }

    private var accessibilitySummary: String {
        switch health.status {
        case .active:
            "Sync transport active, \(health.connectedPeerCount) connected, \(health.discoveredPeerCount) nearby"
        case .degraded:
            "Sync transport needs attention"
        case .stopped:
            "Sync transport stopped"
        }
    }

    var body: some View {
        HStack(spacing: VKSpace.xxs) {
            Circle()
                .fill(dotColor)
                .frame(width: VKSpace.xs, height: VKSpace.xs)
            Text(labelText)
                .font(.caption.weight(.medium))
                .foregroundStyle(health.status == .stopped ? AnyShapeStyle(.secondary) : AnyShapeStyle(dotColor))
        }
        .padding(.horizontal, VKSpace.sm)
        .padding(.vertical, VKSpace.xxs)
        .background(fillColor, in: Capsule())
        .overlay {
            Capsule().strokeBorder(borderColor, lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }
}

/// Cross-platform sync diagnostics, peer verification fingerprints, conflict diff inspector, and redacted activity log.
struct SyncDiagnosticsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.lg) {
                    transportSection
                    pairedPeersSection
                    conflictInspectorSection
                    recentEventsSection
                }
                .padding(VKSpace.lg)
                .frame(maxWidth: VKLayout.detailMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Sync Diagnostics")
            .toolbar {
                if !model.sync.recentEvents.isEmpty || !model.sync.recentConflicts.isEmpty {
                    ToolbarItem(placement: .automatic) {
                        Button("Clear Log") {
                            model.sync.clearDiagnostics()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(
            minWidth: VKLayout.editorMinWidth,
            idealWidth: VKLayout.editorIdealWidth,
            minHeight: VKLayout.editorMinHeight,
            idealHeight: VKLayout.editorIdealHeight
        )
        #endif
    }

    private var transportSection: some View {
        let health = model.sync.transportHealth
        return VStack(alignment: .leading, spacing: VKSpace.xs) {
            VKSectionHeader(title: "Transport Health", systemImage: "antenna.radiowaves.left.and.right")
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                HStack(spacing: VKSpace.sm) {
                    TransportHealthBadge(health: health)
                    Spacer()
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
                }

                Divider()

                HStack(spacing: VKSpace.md) {
                    metricTile(title: "Connected", value: health.connectedPeerCount)
                    metricTile(title: "Nearby", value: health.discoveredPeerCount)
                    metricTile(title: "Pending", value: health.pendingLinkCount)
                }

                if health.advertisingError != nil || health.browsingError != nil {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        if let advertisingError = health.advertisingError {
                            Label("Advertising: \(advertisingError)", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(VKAccent.matching("amber").accentTextColor)
                        }
                        if let browsingError = health.browsingError {
                            Label("Discovery: \(browsingError)", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(VKAccent.matching("amber").accentTextColor)
                        }
                        if let guidance = health.localNetworkGuidance {
                            Text(guidance)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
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
    }

    private func metricTile(title: String, value: Int) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.xxs) {
            Text("\(value)")
                .font(.title3.weight(.semibold).monospacedDigit())
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(VKSpace.sm)
        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
        .accessibilityElement(children: .combine)
    }

    private var pairedPeersSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            VKSectionHeader(title: "Peer Verification", systemImage: "checkmark.shield")
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                Text("Compare verification codes on both devices to confirm your pairing keys match.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if model.sync.pairedDevices.isEmpty {
                    Text("No paired devices configured.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.sync.pairedDevices.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { Divider() }
                        peerDiagnosticRow(device: device)
                    }
                }
            }
            .vkCard()
        }
    }

    private func peerDiagnosticRow(device: PairedDevice) -> some View {
        let status = model.sync.peers[device.id]
        let code = model.sync.fingerprint(for: device)
        let isConnected = status?.isConnected == true

        return VStack(alignment: .leading, spacing: VKSpace.xxs) {
            HStack(spacing: VKSpace.xs) {
                Circle()
                    .fill(isConnected ? VKAccent.matching("emerald").accentTextColor : Color.secondary)
                    .frame(width: VKSpace.xs, height: VKSpace.xs)
                Text(device.name)
                    .font(.headline)
                Spacer()
                Text(code)
                    .font(.caption.monospaced().weight(.medium))
                    .padding(.horizontal, VKSpace.xs)
                    .padding(.vertical, VKSpace.xxs)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.xs))
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.xs)
                            .strokeBorder(VKSurface.hairline, lineWidth: 1)
                    }
            }

            HStack(spacing: VKSpace.sm) {
                if let lastSync = status?.lastSync {
                    Text("Synced \(lastSync.formatted(.relative(presentation: .named)))")
                } else {
                    Text(isConnected ? "Connected" : "Not nearby")
                }
                if let status, status.lastRecordsSent > 0 || status.lastRecordsReceived > 0 {
                    Text("Sent \(status.lastRecordsSent) · Received \(status.lastRecordsReceived)")
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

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

    private var conflictInspectorSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            VKSectionHeader(title: "Conflict Diff Inspector", systemImage: "clock.arrow.circlepath")
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                Text("When two devices edit the same login password concurrently, the winning password stays current and competing revisions are archived in Password History.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if model.sync.recentConflicts.isEmpty {
                    Text("No password conflicts recorded since the vault was unlocked.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.sync.recentConflicts.enumerated()), id: \.element.id) { index, conflict in
                        if index > 0 { Divider() }
                        conflictRow(conflict)
                    }
                }
            }
            .vkCard()
        }
    }

    private func conflictRow(_ conflict: SyncConflictSnapshot) -> some View {
        let title = model.credential(conflict.credentialID)?.displayTitle ?? "Login"
        let peerTag = String(conflict.peerID.uuidString.prefix(8))
        return VStack(alignment: .leading, spacing: VKSpace.xxs) {
            HStack(spacing: VKSpace.xs) {
                Image(systemName: "clock.badge.exclamationmark")
                    .foregroundStyle(VKAccent.matching("amber").accentTextColor)
                Text(title)
                    .font(.callout.weight(.medium))
                Spacer()
                Text(conflict.timestamp.formatted(.relative(presentation: .named)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text("Archived \(conflict.addedHistoryEntries) previous password\(conflict.addedHistoryEntries == 1 ? "" : "s") (history total: \(conflict.totalHistoryEntries)) · Peer \(peerTag)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var recentEventsSection: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            VKSectionHeader(title: "Recent Activity", systemImage: "list.bullet.rectangle")
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                Text("Stores up to \(SyncEventLog.defaultCapacity) redacted transport events in memory. Secret values, login titles, device names, and network addresses are never recorded. Cleared automatically when the vault locks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if model.sync.recentEvents.isEmpty {
                    Text("No recent sync activity.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.sync.recentEvents.enumerated()), id: \.element.id) { index, event in
                        if index > 0 { Divider() }
                        eventRow(event)
                    }
                }
            }
            .vkCard()
        }
    }

    private func eventRow(_ event: SyncEvent) -> some View {
        HStack(alignment: .top, spacing: VKSpace.xs) {
            Image(systemName: eventSymbol(event.kind))
                .font(.caption)
                .foregroundStyle(eventTint(event.kind))
                .frame(width: VKSpace.md, alignment: .center)
            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                HStack(spacing: VKSpace.xs) {
                    Text(event.detail)
                        .font(.caption)
                    Spacer()
                    Text(event.timestamp.formatted(date: .omitted, time: .standard))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let peerTag = event.peerTag {
                    Text("Peer \(peerTag)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func eventSymbol(_ kind: SyncEvent.Kind) -> String {
        switch kind {
        case .transportStarted: "antenna.radiowaves.left.and.right"
        case .transportStopped: "antenna.radiowaves.left.and.right.slash"
        case .transportError: "exclamationmark.triangle.fill"
        case .peerConnected: "link"
        case .peerDisconnected: "link.badge.plus"
        case .syncSucceeded: "checkmark.circle.fill"
        case .syncFailed: "xmark.circle.fill"
        case .retryScheduled: "clock.arrow.circlepath"
        case .conflictArchived: "clock.badge.exclamationmark"
        case .manualSyncRequested: "arrow.triangle.2.circlepath"
        }
    }

    private func eventTint(_ kind: SyncEvent.Kind) -> Color {
        switch kind {
        case .transportStarted, .peerConnected, .syncSucceeded:
            VKAccent.matching("emerald").accentTextColor
        case .transportError, .retryScheduled, .conflictArchived:
            VKAccent.matching("amber").accentTextColor
        case .syncFailed:
            VKAccent.matching("rose").accentTextColor
        case .transportStopped, .peerDisconnected, .manualSyncRequested:
            .secondary
        }
    }
}

/// Live countdown shown when a peer reconnect attempt is waiting on exponential backoff.
struct RetryCountdownLabel: View {
    let nextRetryAt: Date
    let failures: Int

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = Int(nextRetryAt.timeIntervalSince(context.date).rounded(.up))
            if remaining > 0 {
                Label("Retrying in \(remaining)s (attempt \(max(1, failures)))", systemImage: "clock.arrow.circlepath")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(VKAccent.matching("amber").accentTextColor)
            }
        }
    }
}
