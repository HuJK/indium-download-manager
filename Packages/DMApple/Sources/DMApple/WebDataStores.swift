import Foundation
import WebKit

/// Removing a plugin's website data store; a plugin that never opened a page still has an id, so
/// only stores WebKit actually has are removed.
public enum WebDataStores {
    @MainActor
    public static func remove(_ id: UUID) async {
        // The class methods below answer on WebKit's main run loop, which only exists once some
        // WebKit object was made; a process that never showed a page crashes without this.
        _ = WKWebsiteDataStore.nonPersistent()
        let existing = await WKWebsiteDataStore.allDataStoreIdentifiers
        guard existing.contains(id) else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            WKWebsiteDataStore.remove(forIdentifier: id) { error in
                if let error { NSLog("[webdata] cannot remove \(id): \(error)") }
                done.resume()
            }
        }
    }
}
