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
/// the app is suspended. macOS: the item stays on this Mac (no Universal Clipboard) and carries the nspasteboard.org
/// `ConcealedType` and `TransientType` markers, which clipboard managers honour by hiding it and not recording it.
/// The timer ends with the process, so `VaultSession` also clears when the app quits.
@MainActor
public final class ClipboardService {
    public var clearAfter: Duration
    private var ownedChangeCount: Int?
    private var clearTask: Task<Void, Never>?

    #if canImport(UIKit)
    public init(clearAfter: Duration = .seconds(90)) {
        self.clearAfter = clearAfter
    }
    #elseif canImport(AppKit)
    private let pasteboard: NSPasteboard

    public init(clearAfter: Duration = .seconds(90), pasteboard: NSPasteboard = .general) {
        self.clearAfter = clearAfter
        self.pasteboard = pasteboard
    }
    #endif

    /// False if the pasteboard refused the string.
    @discardableResult
    public func copy(_ string: String) -> Bool {
        #if canImport(UIKit)
        let pasteboard = UIPasteboard.general
        pasteboard.setItems([[UTType.utf8PlainText.identifier: string]], options: [
            .localOnly: true,
            .expirationDate: Date().addingTimeInterval(clearAfter.timeInterval),
        ])
        ownedChangeCount = pasteboard.changeCount
        let written = true
        #elseif canImport(AppKit)
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let item = NSPasteboardItem()
        item.setString(string, forType: .string)
        item.setData(Data(), forType: concealed)
        item.setData(Data(), forType: transient)
        // Only this call keeps the secret on this Mac. `clearContents` or `declareTypes` after it would start new
        // contents without the limit; writing an item does not.
        ownedChangeCount = pasteboard.prepareForNewContents(with: .currentHostOnly)
        let written = pasteboard.writeObjects([item])
        #endif

        clearTask?.cancel()
        clearTask = Task { [weak self, clearAfter] in
            guard (try? await Task.sleep(for: clearAfter)) != nil else { return }
            self?.clearIfUnchanged()
        }
        return written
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
        if pasteboard.changeCount == owned { pasteboard.clearContents() }
        #endif
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
