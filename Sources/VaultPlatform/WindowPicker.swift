#if os(macOS)
import AppKit
import ScreenCaptureKit
import VideoToolbox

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
        WindowFrame { picture in
            Task { @MainActor in self.finish(picture.map { .success($0) } ?? .failure(Failure.noPicture)) }
        }.take(filter)
    }
}

/// The first frame of a stream, which then ends. A single picture, `SCScreenshotManager`, would need the permission to
/// record the screen even for a window the user picked; a stream of that window does not.
private final class WindowFrame: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Everything but `take` runs here.
    private let queue = DispatchQueue(label: "WindowFrame")
    private var stream: SCStream?
    private var answer: ((CGImage?) -> Void)?

    init(_ answer: @escaping @Sendable (CGImage?) -> Void) { self.answer = answer }

    func take(_ filter: SCContentFilter) {
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = Int(filter.contentRect.width * scale)
        configuration.height = Int(filter.contentRect.height * scale)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        // It could cover the code.
        configuration.showsCursor = false
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        do { try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) } catch {
            return queue.async { self.end(with: nil) }
        }
        stream.startCapture { error in
            guard error != nil else { return }
            self.queue.async { self.end(with: nil) }
        }
        // A window that is not drawn, such as a minimized one, may never send a frame. This also keeps `self` until then.
        queue.asyncAfter(deadline: .now() + 5) { self.end(with: nil) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let pixels = buffer.imageBuffer else { return }
        var picture: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &picture)
        end(with: picture)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        queue.async { self.end(with: nil) }
    }

    private func end(with picture: CGImage?) {
        guard let answer else { return }
        self.answer = nil
        stream?.stopCapture { _ in }
        stream = nil
        answer(picture)
    }
}
#endif
