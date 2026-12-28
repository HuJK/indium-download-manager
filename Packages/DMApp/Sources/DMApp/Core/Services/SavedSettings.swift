#if !canImport(Darwin)
import DMCore
import Foundation

/// Keeps what is in `UserDefaults` in a file of the app's own. Where Foundation would keep it is no good off Apple's systems
/// (swift-corelibs-foundation 6.4.4, CFKnownLocations.c): on Android a folder that is not there, on Windows one it makes up from the
/// account's name, which is often another's or nobody's. It would also be the same for every copy of the app. It writes only when it
/// is told to (`synchronize`), which nobody does.
@MainActor
final class SavedSettings {
    private let file: URL
    private var saved: NSDictionary = [:]

    init(_ file: URL) {
        self.file = file
        // What it found in its own place is not this copy's.
        for key in now.allKeys { if let key = key as? String { UserDefaults.standard.removeObject(forKey: key) } }
        guard let data = try? Data(contentsOf: file), let all = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return }
        for (key, value) in all { UserDefaults.standard.set(value, forKey: key) }
        saved = now
    }

    private var now: NSDictionary {
        UserDefaults.standard.dictionaryRepresentation().filter { !$0.key.hasPrefix("Apple") && !$0.key.hasPrefix("NS") } as NSDictionary
    }

    /// Cheap when nothing is new.
    func save() {
        let now = now
        guard now != saved, let data = try? PropertyListSerialization.data(fromPropertyList: now, format: .xml, options: 0) else { return }
        Records.shared.keep(data: data, in: file)
        saved = now
    }
}
#endif
