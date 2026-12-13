import Foundation
import Observation
import VaultCore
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
@Observable
public final class ClipboardService {
    public var clearAfter: Duration
    /// Non-secret expiration timestamp for the currently owned pasteboard entry, if auto-clear is active.
    public private(set) var expiresAt: Date?

    @ObservationIgnored private var ownedChangeCount: Int?
    @ObservationIgnored private var clearTask: Task<Void, Never>?
    @ObservationIgnored private var copyGeneration: UInt64 = 0

    public init(clearAfter: Duration = .seconds(90)) {
        self.clearAfter = clearAfter
    }

    /// True while the general pasteboard still holds the last entry written by this service.
    public var hasOwnedContent: Bool {
        guard let ownedChangeCount, let current = currentPasteboardChangeCount else { return false }
        return current == ownedChangeCount
    }

    /// Strictly read-only countdown for views and `TimelineView`; never mutates service state.
    public func remainingSeconds(at now: Date = Date()) -> Int? {
        guard hasOwnedContent else { return nil }
        return ClipboardCountdown.remainingSeconds(until: expiresAt, at: now)
    }

    /// Reconciles ownership and expiration state outside `View.body` (e.g. on `.onAppear` or button actions).
    public func refreshOwnership(now: Date = Date()) {
        if !hasOwnedContent {
            copyGeneration &+= 1
            clearTask?.cancel()
            clearTask = nil
            ownedChangeCount = nil
            expiresAt = nil
        } else if let expiresAt, expiresAt <= now {
            self.expiresAt = nil
        }
    }

    public func copy(_ string: String) {
        copyGeneration &+= 1
        let generation = copyGeneration
        clearTask?.cancel()
        clearTask = nil

        let expiry = ClipboardCountdown.expirationDate(after: clearAfter, from: Date())

        #if canImport(UIKit)
        let pasteboard = UIPasteboard.general
        var options: [UIPasteboard.OptionsKey: Any] = [.localOnly: true]
        if let expiry {
            options[.expirationDate] = expiry
        }
        pasteboard.setItems([[UTType.utf8PlainText.identifier: string]], options: options)
        let expectedChangeCount = pasteboard.changeCount
        ownedChangeCount = expectedChangeCount
        #elseif canImport(AppKit)
        let pasteboard = NSPasteboard.general
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, concealed, transient], owner: nil)
        pasteboard.setString(string, forType: .string)
        pasteboard.setData(Data(), forType: concealed)
        pasteboard.setData(Data(), forType: transient)
        let expectedChangeCount = pasteboard.changeCount
        ownedChangeCount = expectedChangeCount
        #else
        let expectedChangeCount: Int? = nil
        ownedChangeCount = nil
        #endif

        expiresAt = expiry

        guard expiry != nil else { return }
        let delay = clearAfter
        clearTask = Task { [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            guard !Task.isCancelled,
                  let self,
                  self.copyGeneration == generation,
                  self.ownedChangeCount == expectedChangeCount
            else { return }
            self.clearIfUnchanged()
        }
    }

    /// Clears the pasteboard if its content is still the last string copied here.
    public func clearIfUnchanged() {
        copyGeneration &+= 1
        clearTask?.cancel()
        clearTask = nil
        expiresAt = nil
        guard let owned = ownedChangeCount else { return }
        ownedChangeCount = nil
        #if canImport(UIKit)
        if UIPasteboard.general.changeCount == owned { UIPasteboard.general.items = [] }
        #elseif canImport(AppKit)
        if NSPasteboard.general.changeCount == owned { NSPasteboard.general.clearContents() }
        #endif
    }

    private var currentPasteboardChangeCount: Int? {
        #if canImport(UIKit)
        UIPasteboard.general.changeCount
        #elseif canImport(AppKit)
        NSPasteboard.general.changeCount
        #else
        nil
        #endif
    }
}
