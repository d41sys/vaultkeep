#if os(macOS)
import AppKit
import ScreenCaptureKit

/// Takes one picture of a window the user picks in the system's own picker. The system hands over that window and
/// nothing else, so the app never asks for the permission to record the screen.
@MainActor
public final class WindowPicker: NSObject {
    public static let shared = WindowPicker()

    public enum Failure: Error {
        case noPicture
    }

    private var waiting: CheckedContinuation<CGImage?, any Error>?

    /// The picture, or nil if the user cancels. It is in memory only.
    public func picture() async throws -> CGImage? {
        // A picker that went away without a word must not block the next one.
        finish(.success(nil))
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = .singleWindow
        configuration.excludedBundleIDs = [Bundle.main.bundleIdentifier].compactMap(\.self)
        picker.defaultConfiguration = configuration
        return try await withCheckedThrowingContinuation { continuation in
            waiting = continuation
            picker.add(self)
            picker.isActive = true
            picker.present(using: .window)
        }
    }

    /// Takes the system's sign of screen sharing out of the menu bar again.
    private func finish(_ result: Result<CGImage?, any Error>) {
        guard let waiting else { return }
        self.waiting = nil
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
        waiting.resume(with: result)
    }
}

extension WindowPicker: SCContentSharingPickerObserver {
    public nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in self.finish(.success(nil)) }
    }

    public nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor in self.finish(.failure(Failure.noPicture)) }
    }

    public nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                                 didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = Int(filter.contentRect.width * scale)
        configuration.height = Int(filter.contentRect.height * scale)
        // It could cover the code.
        configuration.showsCursor = false
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { picture, _ in
            Task { @MainActor in
                self.finish(picture.map { .success($0) } ?? .failure(Failure.noPicture))
            }
        }
    }
}
#endif
