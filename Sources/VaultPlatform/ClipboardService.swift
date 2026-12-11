import Foundation
#if canImport(UIKit)
import UIKit
import UniformTypeIdentifiers
#elseif canImport(AppKit)
import AppKit
#endif

/// Copies secrets to the general pasteboard and removes them after `clearAfter`, but only if the pasteboard
/// still holds what this service put there (the user's own later copies are never wiped).
///
/// iOS: the item is `localOnly` (no Universal Clipboard) with an `expirationDate`, so the system clears it even if
/// the app is suspended. macOS: the item carries the nspasteboard.org `ConcealedType` and `TransientType` markers,
/// which clipboard managers honour by hiding it and not recording it.
@MainActor
public final class ClipboardService {
    public var clearAfter: Duration
    private var ownedChangeCount: Int?
    private var clearTask: Task<Void, Never>?

    public init(clearAfter: Duration = .seconds(90)) {
        self.clearAfter = clearAfter
    }

    public func copy(_ string: String) {
        #if canImport(UIKit)
        let pasteboard = UIPasteboard.general
        pasteboard.setItems([[UTType.utf8PlainText.identifier: string]], options: [
            .localOnly: true,
            .expirationDate: Date().addingTimeInterval(clearAfter.timeInterval),
        ])
        ownedChangeCount = pasteboard.changeCount
        #elseif canImport(AppKit)
        let pasteboard = NSPasteboard.general
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, concealed, transient], owner: nil)
        pasteboard.setString(string, forType: .string)
        pasteboard.setData(Data(), forType: concealed)
        pasteboard.setData(Data(), forType: transient)
        ownedChangeCount = pasteboard.changeCount
        #endif

        clearTask?.cancel()
        clearTask = Task { [weak self, clearAfter] in
            guard (try? await Task.sleep(for: clearAfter)) != nil else { return }
            self?.clearIfUnchanged()
        }
    }

    /// Clears the pasteboard if its content is still the last string copied here.
    public func clearIfUnchanged() {
        clearTask?.cancel()
        clearTask = nil
        guard let owned = ownedChangeCount else { return }
        ownedChangeCount = nil
        #if canImport(UIKit)
        if UIPasteboard.general.changeCount == owned { UIPasteboard.general.items = [] }
        #elseif canImport(AppKit)
        if NSPasteboard.general.changeCount == owned { NSPasteboard.general.clearContents() }
        #endif
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
