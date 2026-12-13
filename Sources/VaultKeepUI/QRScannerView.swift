#if os(iOS)
import SwiftUI
import VaultCore
import VaultSync
import Vision
import VisionKit

/// Camera sheet that returns the first matching QR code it sees (device pairing or 2FA TOTP setup).
struct QRScannerSheet: View {
    enum Mode: Sendable {
        case pairing
        case totp
    }

    let mode: Mode
    let onScan: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?

    init(mode: Mode = .pairing, onScan: @escaping (String) -> Void) {
        self.mode = mode
        self.onScan = onScan
    }

    private var titleText: String {
        switch mode {
        case .pairing: "Scan pairing code"
        case .totp: "Scan 2FA QR code"
        }
    }

    private var unavailableDescription: String {
        switch mode {
        case .pairing:
            "Allow camera access for VaultKeep in Settings, or paste the pairing code instead."
        case .totp:
            "Allow camera access for VaultKeep in Settings, or scan a QR code image instead."
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    QRScannerView(mode: mode, onScan: onScan) { errorMessage = $0 }
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ContentUnavailableView(
                        "Camera unavailable", systemImage: "camera",
                        description: Text(unavailableDescription))
                }
            }
            .navigationTitle(titleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .errorAlert($errorMessage)
        }
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    let mode: QRScannerSheet.Mode
    let onScan: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                qualityLevel: .balanced, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        guard !scanner.isScanning, !context.coordinator.delivered else { return }
        do {
            try scanner.startScanning()
        } catch {
            onError("The camera could not start: \(error.localizedDescription)")
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(mode: mode, onScan: onScan)
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let mode: QRScannerSheet.Mode
        let onScan: (String) -> Void
        var delivered = false

        init(mode: QRScannerSheet.Mode, onScan: @escaping (String) -> Void) {
            self.mode = mode
            self.onScan = onScan
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            guard !delivered else { return }
            for item in addedItems {
                guard case .barcode(let barcode) = item, let text = barcode.payloadStringValue else { continue }
                guard let matched = acceptedPayload(from: text) else { continue }
                delivered = true
                dataScanner.stopScanning()
                onScan(matched)
                return
            }
        }

        private func acceptedPayload(from text: String) -> String? {
            switch mode {
            case .pairing:
                return text.hasPrefix(PairingInvite.scheme) ? text : nil
            case .totp:
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = trimmed.lowercased()
                guard lower.hasPrefix("otpauth://") || lower.hasPrefix("steam://"),
                      let totp = TOTP(trimmed), !totp.secret.isEmpty else {
                    return nil
                }
                return trimmed
            }
        }
    }
}
#endif
